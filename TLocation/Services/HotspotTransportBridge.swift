//
//  HotspotTransportBridge.swift
//  TLocation
//

import Foundation
import CoreLocation
import Network
import Security

/// 專職負責在背景 serial queue 上運作 Bonjour 自動探索與 TLS-PSK WebSocket 連線，
/// 徹底與 `@MainActor` UI 狀態隔離，消除 Swift Concurrency 執行緒安全警告。
private final class SecureWebSocketTransport: @unchecked Sendable {
    private let queue = DispatchQueue(label: "vn.truongkma.tlocation.hotspot-ws")
    private let onTransportState: @Sendable (String, String, Bool) -> Void
    private let onPayload: @Sendable (HotspotGPSPayload, TimeInterval?) -> Void
    private let onPongRTT: @Sendable (Int) -> Void

    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var pathMonitor: NWPathMonitor?
    private var heartbeatTimer: DispatchSourceTimer?
    private var reconnectWorkItem: DispatchWorkItem?
    private var lastActivityUptime: TimeInterval = 0
    private var activeCredential: HotspotPairingCredential?
    private var reconnectAttempt = 0
    private var isRunning = false
    private var lastObservedRTTSeconds: TimeInterval?

    init(
        onTransportState: @escaping @Sendable (String, String, Bool) -> Void,
        onPayload: @escaping @Sendable (HotspotGPSPayload, TimeInterval?) -> Void,
        onPongRTT: @escaping @Sendable (Int) -> Void
    ) {
        self.onTransportState = onTransportState
        self.onPayload = onPayload
        self.onPongRTT = onPongRTT
    }

    deinit {
        stop()
    }

    func start(credential: HotspotPairingCredential) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopLocked()
            self.isRunning = true
            self.activeCredential = credential
            self.reconnectAttempt = 0
            self.lastObservedRTTSeconds = nil
            self.startPathMonitorLocked()
            self.startBonjourDiscoveryLocked(credential: credential)
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    private func stopLocked() {
        isRunning = false
        activeCredential = nil
        lastObservedRTTSeconds = nil
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func startPathMonitorLocked() {
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, self.isRunning, let cred = self.activeCredential else { return }
            if path.status == .satisfied, self.connection == nil {
                self.reconnectAttempt = 0
                self.reconnectWorkItem?.cancel()
                self.reconnectWorkItem = nil
                if self.browser == nil {
                    self.startBonjourDiscoveryLocked(credential: cred)
                }
            }
        }
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    private func startBonjourDiscoveryLocked(credential: HotspotPairingCredential) {
        browser?.cancel()
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil

        onTransportState(
            "正在搜尋已配對的 iPhone (\(credential.deviceName))…",
            "Bonjour 搜尋中",
            false
        )

        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_tlocation._tcp", domain: nil), using: .tcp)
        browser.stateUpdateHandler = { [weak self] state in
            guard let self, self.isRunning else { return }
            if case .failed = state {
                self.scheduleReconnectLocked(reason: "Bonjour 探索失敗，準備重連…")
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.isRunning else { return }
            guard self.connection == nil, !results.isEmpty else { return }

            if let matched = results.first(where: { result in
                if case .bonjour(let txt) = result.metadata {
                    return txt["kid"] == credential.keyID
                }
                return false
            }) {
                self.browser?.cancel()
                self.browser = nil
                self.connectWebSocketLocked(to: matched.endpoint, credential: credential)
            } else {
                self.onTransportState(
                    "偵測到 iPhone 廣播，但配對金鑰不符（請重掃 QR Code）",
                    "金鑰識別碼不符",
                    false
                )
            }
        }

        browser.start(queue: queue)
        self.browser = browser
    }

    private func connectWebSocketLocked(to endpoint: NWEndpoint, credential: HotspotPairingCredential) {
        onTransportState("正在建立 TLS-PSK 加密 WebSocket 連線…", "TLS-PSK 握手中", false)

        let tlsOptions = NWProtocolTLS.Options()
        let sec = tlsOptions.securityProtocolOptions
        let pskDispatch = credential.pskData.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData
        let identityData = Data("tlocation-\(credential.keyID)".utf8)
        let idDispatch = identityData.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData

        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv12)
        if let c128 = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256)) {
            sec_protocol_options_append_tls_ciphersuite(sec, c128)
        }
        if let c256 = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_256_GCM_SHA384)) {
            sec_protocol_options_append_tls_ciphersuite(sec, c256)
        }
        sec_protocol_options_add_pre_shared_key(sec, pskDispatch, idDispatch)

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)

        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        // Bonjour .service 端點必須顯式附上 Host 標頭，否則 Client WebSocket Framer 會中止升級
        wsOptions.setAdditionalHeaders([("Host", "tlocation.local")])
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        let conn = NWConnection(to: endpoint, using: params)
        connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self, self.isRunning, self.connection === conn else {
                conn.cancel()
                return
            }
            switch state {
            case .ready:
                self.reconnectAttempt = 0
                self.lastActivityUptime = ProcessInfo.processInfo.systemUptime
                self.onTransportState(
                    "已建立加密連線，等待 iPhone 定位資料…",
                    "TLS-PSK WebSocket (已連線)",
                    false
                )
                self.startHeartbeatTimerLocked(conn: conn)
                self.receiveLoopLocked(conn: conn)
            case .waiting(let err):
                self.scheduleReconnectLocked(reason: "熱點連線等待恢復：\(err.localizedDescription)")
            case .failed(let err):
                self.scheduleReconnectLocked(reason: "加密連線中斷：\(err.localizedDescription)")
            case .cancelled:
                break
            default:
                break
            }
        }

        conn.start(queue: queue)
    }

    private func receiveLoopLocked(conn: NWConnection) {
        conn.receiveMessage { [weak self] data, context, _, error in
            guard let self, self.isRunning, self.connection === conn else { return }
            if let error {
                self.scheduleReconnectLocked(reason: "接收中斷：\(error.localizedDescription)")
                return
            }

            self.lastActivityUptime = ProcessInfo.processInfo.systemUptime

            if let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata,
               metadata.opcode == .close {
                self.scheduleReconnectLocked(reason: "iPhone 端關閉了連線")
                return
            }

            if let data, !data.isEmpty {
                self.handleJSONDataLocked(data)
            }

            self.receiveLoopLocked(conn: conn)
        }
    }

    private func handleJSONDataLocked(_ data: Data) {
        if let rawDict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let type = rawDict["type"] as? String,
           type == "pong" {
            if let clientTS = rawDict["client_ts"] as? Double {
                let rtt = max(0, ProcessInfo.processInfo.systemUptime - clientTS)
                lastObservedRTTSeconds = rtt
                onPongRTT(Int((rtt * 1000.0).rounded()))
            }
            return
        }

        if let payload = try? JSONDecoder().decode(HotspotGPSPayload.self, from: data) {
            onPayload(payload, lastObservedRTTSeconds)
        }
    }

    private func startHeartbeatTimerLocked(conn: NWConnection) {
        heartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2.5, repeating: 2.5)
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning, self.connection === conn else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if now - self.lastActivityUptime > 8.0 {
                self.scheduleReconnectLocked(reason: "心跳逾時，重新連線中…")
                return
            }
            let pingObj: [String: Any] = ["type": "ping", "client_ts": now]
            if let pingData = try? JSONSerialization.data(withJSONObject: pingObj) {
                let meta = NWProtocolWebSocket.Metadata(opcode: .text)
                let ctx = NWConnection.ContentContext(identifier: "ping", metadata: [meta])
                conn.send(content: pingData, contentContext: ctx, isComplete: true, completion: .contentProcessed { [weak self] err in
                    if let err {
                        self?.scheduleReconnectLocked(reason: "心跳傳送失敗：\(err.localizedDescription)")
                    }
                })
            }
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func scheduleReconnectLocked(reason: String) {
        guard isRunning, let credential = activeCredential else { return }
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil

        guard reconnectWorkItem == nil else { return }
        reconnectAttempt += 1
        let delay = min(4.0, 0.5 * pow(2.0, Double(max(0, reconnectAttempt - 1))))

        onTransportState(reason, "重連待機中", true)

        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning else { return }
            self.reconnectWorkItem = nil
            self.startBonjourDiscoveryLocked(credential: credential)
        }
        reconnectWorkItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }
}

/// 負責協調傳輸層（WebSocket/TLS-PSK 與相容 HTTP 8766）並將狀態發布給 SwiftUI View。
@MainActor
final class HotspotTransportBridge: ObservableObject {
    @Published private(set) var syncState: HotspotSyncState = .idle
    @Published private(set) var isFollowing = false
    @Published private(set) var statusText = ""
    @Published private(set) var diagnostics = HotspotDiagnosticsSnapshot()
    @Published private(set) var isPaired: Bool = HotspotPairingStore.load() != nil

    var leadCompensationEnabled: Bool {
        get { engine.leadCompensationEnabled }
        set { engine.leadCompensationEnabled = newValue }
    }

    let engine: HotspotGPSEngine

    private var secureTransport: SecureWebSocketTransport?
    private var httpPollTask: Task<Void, Never>?
    private var httpSession: URLSession?
    private var pairingObserver: NSObjectProtocol?

    init(writer: @escaping HotspotGPSEngine.ApplyWriter) {
        let engine = HotspotGPSEngine(stateQueue: .main, writer: writer)
        self.engine = engine

        engine.onStateChange = { [weak self] newState in
            guard let self else { return }
            self.syncState = newState
            self.isFollowing = newState.isActivelyFollowing
            if self.statusText != newState.statusText {
                self.statusText = newState.statusText
            }
        }
        engine.onDiagnosticsChange = { [weak self] snapshot in
            self?.diagnostics = snapshot
        }

        self.secureTransport = SecureWebSocketTransport(
            onTransportState: { detail, label, isLost in
                engine.updateTransportState(connectingDetail: detail, transportLabel: label, isConnectionLost: isLost)
            },
            onPayload: { payload, rtt in
                engine.ingest(payload: payload, transportRttSeconds: rtt)
            },
            onPongRTT: { [weak self] rttMs in
                Task { @MainActor [weak self] in
                    self?.diagnostics.transportRttMs = rttMs
                }
            }
        )

        pairingObserver = NotificationCenter.default.addObserver(
            forName: .hotspotPairingDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isPaired = (HotspotPairingStore.load() != nil)
            }
        }
    }

    deinit {
        if let pairingObserver {
            NotificationCenter.default.removeObserver(pairingObserver)
        }
        secureTransport?.stop()
        httpPollTask?.cancel()
        httpSession?.invalidateAndCancel()
    }

    func refreshPairingStatus() {
        isPaired = (HotspotPairingStore.load() != nil)
    }

    func start(
        mode: HotspotTransportMode,
        legacyHost: String = "172.20.10.1",
        legacyPort: Int = 8766,
        onCoordinateApplied: @escaping (CLLocationCoordinate2D) -> Void,
        onConcludedFailure: @escaping (Int32, Int) -> Void
    ) {
        stop(notifyEngine: false)

        engine.onCoordinateApplied = onCoordinateApplied
        engine.onConcludedFailure = { [weak self] code, streak in
            guard let self else { return }
            self.teardownTransports()
            self.isFollowing = false
            onConcludedFailure(code, streak)
        }

        switch mode {
        case .secureWS:
            guard let credential = HotspotPairingStore.load() else {
                isPaired = false
                isFollowing = false
                statusText = "尚未與 iPhone 配對加密金鑰，請先掃描 QR Code"
                syncState = .stopped(reason: "尚未配對 iPhone 金鑰")
                return
            }
            isPaired = true
            isFollowing = true
            engine.beginFollow(transportLabel: "TLS-PSK WebSocket")
            secureTransport?.start(credential: credential)

        case .legacyHTTP:
            isFollowing = true
            engine.beginFollow(transportLabel: "相容 HTTP \(legacyHost):\(legacyPort)")
            startLegacyHTTPTransport(host: legacyHost, port: legacyPort)
        }
    }

    func stop(reason: String? = nil) {
        stop(notifyEngine: true, reason: reason)
    }

    private func stop(notifyEngine: Bool, reason: String? = nil) {
        teardownTransports()
        if notifyEngine {
            engine.stopFollow(reason: reason)
        }
        if reason == nil {
            isFollowing = false
            syncState = .idle
            statusText = ""
        }
    }

    private func teardownTransports() {
        secureTransport?.stop()
        httpPollTask?.cancel()
        httpPollTask = nil
        httpSession?.invalidateAndCancel()
        httpSession = nil
    }

    private func startLegacyHTTPTransport(host: String, port: Int) {
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = port
        components.path = "/gps"
        guard let url = components.url else {
            stop(reason: "無效的熱點 HTTP 位址")
            return
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = 2.0
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        self.httpSession = session

        httpPollTask = Task { [weak self] in
            var errorStreak = 0
            while !Task.isCancelled {
                guard let self, self.engine.isFollowing else { break }
                let requestStart = ProcessInfo.processInfo.systemUptime
                do {
                    let (data, response) = try await session.data(from: url)
                    let rtt = max(0, ProcessInfo.processInfo.systemUptime - requestStart)
                    if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                        let payload = try JSONDecoder().decode(HotspotGPSPayload.self, from: data)
                        errorStreak = 0
                        self.engine.ingest(payload: payload, transportRttSeconds: rtt)
                    } else {
                        errorStreak += 1
                        self.engine.updateTransportState(
                            connectingDetail: "iPhone HTTP 回應異常，重試中…",
                            transportLabel: "HTTP \(host):\(port) 異常",
                            isConnectionLost: true
                        )
                    }
                } catch is CancellationError {
                    break
                } catch {
                    errorStreak += 1
                    self.engine.updateTransportState(
                        connectingDetail: "無法連上 iPhone（請確認熱點與相容模式已開）",
                        transportLabel: "HTTP \(host):\(port) 離線",
                        isConnectionLost: true
                    )
                }

                let sleepSeconds: TimeInterval
                if errorStreak == 0 {
                    sleepSeconds = 0.3
                } else {
                    sleepSeconds = min(2.0, 0.3 * pow(2.0, Double(min(errorStreak - 1, 4))))
                }
                try? await Task.sleep(nanoseconds: UInt64(sleepSeconds * 1_000_000_000))
            }
        }
    }
}
