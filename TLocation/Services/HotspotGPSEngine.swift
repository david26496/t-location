//
//  HotspotGPSEngine.swift
//  TLocation
//

import Foundation
import CoreLocation

// MARK: - 傳輸封包定義（與 HotspotGPSSender 完全對齊並向下相容）

struct HotspotGPSPayload: Decodable, Equatable, Sendable {
    let type: String?
    let lat: Double
    let lon: Double
    let accuracy: Double?
    let speed: Double?
    let course: Double?
    let speedAccuracy: Double?
    let courseAccuracy: Double?
    let timestamp: TimeInterval?
    let ageMs: Int?
    let seq: UInt64?
    let sessionID: String?
    let stale: Bool?
    let powerMode: String?

    enum CodingKeys: String, CodingKey {
        case type
        case lat
        case lon
        case accuracy
        case speed
        case course
        case speedAccuracy = "speed_accuracy"
        case courseAccuracy = "course_accuracy"
        case timestamp
        case ageMs = "age_ms"
        case seq
        case sessionID = "session_id"
        case stale
        case powerMode = "power_mode"
    }
}

enum HotspotTransportMode: String, CaseIterable, Identifiable {
    case secureWS = "secure_ws"
    case legacyHTTP = "legacy_http"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .secureWS: return "安全自動探索（Bonjour + TLS-PSK WebSocket）"
        case .legacyHTTP: return "相容模式（HTTP Port 8766 輪詢）"
        }
    }
}

// MARK: - 三階段明確同步狀態機（消滅假同步）

enum HotspotSyncState: Equatable {
    case idle
    case connecting(detail: String)
    case waitingForFix(detail: String)
    case receivedPendingApply(accuracy: Double, ageSeconds: Double)
    case synced(accuracy: Double, speedKmh: Double, didCompensate: Bool, modeLabel: String)
    case latencyDegraded(accuracy: Double, speedKmh: Double, ageSeconds: Double)
    case signalDegraded(accuracy: Double, ageSeconds: Double)
    case interrupted(reason: String)
    case applyFailed(streak: Int, code: Int32)
    case stopped(reason: String)

    var isActivelyFollowing: Bool {
        switch self {
        case .idle, .stopped:
            return false
        default:
            return true
        }
    }

    var isSyncedOK: Bool {
        switch self {
        case .synced, .latencyDegraded, .signalDegraded:
            return true
        default:
            return false
        }
    }

    var statusText: String {
        switch self {
        case .idle:
            return ""
        case .connecting(let detail):
            return detail
        case .waitingForFix(let detail):
            return detail
        case .receivedPendingApply(let accuracy, let age):
            return String(format: "已收到 iPhone 定位 (±%.0fm · %.1fs)，等待寫入 iPad…", accuracy, age)
        case .synced(let accuracy, let speedKmh, let didCompensate, let modeLabel):
            let compTag = didCompensate ? " · \(modeLabel)" : ""
            if speedKmh >= 0 {
                return String(format: "已同步 iPad 定位 (±%.0fm · %.0f km/h%@)", accuracy, speedKmh, compTag)
            }
            return String(format: "已同步 iPad 定位 (±%.0fm%@)", accuracy, compTag)
        case .latencyDegraded(let accuracy, let speedKmh, let age):
            return String(format: "已同步 iPad 定位（延遲 %.1fs · ±%.0fm · %.0f km/h）", age, accuracy, max(0, speedKmh))
        case .signalDegraded(let accuracy, let age):
            return String(format: "定位品質下降（延遲 %.1fs · ±%.0fm），已停用外推", age, accuracy)
        case .interrupted(let reason):
            return "定位中斷：\(reason)"
        case .applyFailed(let streak, let code):
            return "iPad 寫入失敗 (code \(code) · 第 \(streak) 次)，重試中…"
        case .stopped(let reason):
            return "定位跟隨已停止：\(reason)"
        }
    }
}

// MARK: - 開發者延遲與品質診斷快照（不記錄任何真實經緯度）

struct HotspotDiagnosticsSnapshot: Equatable {
    var fixAgeMs: Int? = nil
    var transportRttMs: Int? = nil
    var applyDurationMs: Int? = nil
    var queueWaitMs: Int? = nil
    var effectiveUpdateHz: Double = 0
    var droppedOrExpiredCount: Int = 0
    var replacedInQueueCount: Int = 0
    var consecutiveApplyFailures: Int = 0
    var lastSuccessAt: Date? = nil
    var transportLabel: String = "未連線"
    var predictorLabel: String = "未使用"
    var latestPowerMode: String = "-"
    var lastSeq: UInt64 = 0
}

// MARK: - V1.3 自適應 CTRV 混合預測演算法

struct HotspotPredictionOutcome: Equatable {
    let coordinate: CLLocationCoordinate2D
    let didCompensate: Bool
    let lookaheadSeconds: TimeInterval
    let angularVelocityDegPerSec: Double
    let accelerationMps2: Double?
    let modeLabel: String

    static func == (lhs: HotspotPredictionOutcome, rhs: HotspotPredictionOutcome) -> Bool {
        lhs.coordinate.latitude == rhs.coordinate.latitude &&
        lhs.coordinate.longitude == rhs.coordinate.longitude &&
        lhs.didCompensate == rhs.didCompensate &&
        lhs.lookaheadSeconds == rhs.lookaheadSeconds &&
        lhs.angularVelocityDegPerSec == rhs.angularVelocityDegPerSec &&
        lhs.accelerationMps2 == rhs.accelerationMps2 &&
        lhs.modeLabel == rhs.modeLabel
    }
}

/// V1.3 定案規格：自適應直線 (CV) + 恆定轉率速度 (CTRV) 混合外推器。
final class HotspotMotionPredictor {
    struct Config {
        var mainAccuracyMaxMeters: Double = 65.0
        var predictionAccuracyMaxMeters: Double = 20.0
        var minPredictionSpeedMps: Double = 2.0
        var minCTRVSpeedMps: Double = 3.0
        var maxGeneralCourseAccuracyDeg: Double = 15.0
        var maxCTRVCourseAccuracyDeg: Double = 12.0
        var hardBrakeAccelMps2: Double = -2.0
        var straightOmegaThresholdDegPerSec: Double = 2.0
        var maxAngularVelocityDegPerSec: Double = 35.0
        var freshAgeSeconds: TimeInterval = 1.5
        var predictionCutoffAgeSeconds: TimeInterval = 3.0
        var minLookaheadCapSeconds: TimeInterval = 0.15
        var maxLookaheadCapSeconds: TimeInterval = 0.65
        var lookaheadSlopePerDegPerSec: TimeInterval = 0.015
    }

    private struct PreviousSample {
        let speed: Double
        let speedAccuracy: Double
        let course: Double
        let courseAccuracy: Double
        let monotonicTime: TimeInterval
    }

    let config: Config
    private var previousSample: PreviousSample?
    private var lastSessionID: String?

    init(config: Config = Config()) {
        self.config = config
    }

    func reset() {
        previousSample = nil
        lastSessionID = nil
    }

    /// 根據最新定位品質、車輛動態與實測延遲決定外推結果。
    ///
    /// - Parameters:
    ///   - base: 經過主精度與座標合法性驗證的基準座標。
    ///   - payload: 來源封包。
    ///   - ageSeconds: 該筆資料相對於目前的總年齡（秒）。
    ///   - measuredPipelineDelaySeconds: 實測管線延遲估計（秒），作為 `t_delay` 基準（取代寫死的 450 ms）。
    ///   - sampleMonotonicTime: 該筆樣本的單調基準時刻（用於前後樣本差分計算 `dt`）。
    ///   - enabled: 是否啟用超前補償。
    func predict(
        from base: CLLocationCoordinate2D,
        payload: HotspotGPSPayload,
        ageSeconds: TimeInterval,
        measuredPipelineDelaySeconds: TimeInterval,
        sampleMonotonicTime: TimeInterval,
        enabled: Bool
    ) -> HotspotPredictionOutcome {
        if let sid = payload.sessionID, sid != lastSessionID {
            previousSample = nil
            lastSessionID = sid
        }

        let acc = payload.accuracy ?? -1
        let speed = payload.speed ?? -1
        let course = payload.course ?? -1
        let speedAcc = payload.speedAccuracy ?? -1
        let courseAcc = payload.courseAccuracy ?? -1

        var computedAccel: Double?
        var computedOmegaDeg: Double = 0
        var hasValidOmega = false

        if let prev = previousSample {
            let dt = sampleMonotonicTime - prev.monotonicTime
            if dt >= 0.1 && dt <= 4.0 {
                // 僅在前後速度有效（且若有回報精度，需 >= 0）時計算加減速度
                let currentSpeedTrustworthy = speed >= 0 && (payload.speedAccuracy == nil || speedAcc >= 0)
                let prevSpeedTrustworthy = prev.speed >= 0 && (prev.speedAccuracy >= 0 || payload.speedAccuracy == nil)
                if currentSpeedTrustworthy && prevSpeedTrustworthy {
                    computedAccel = (speed - prev.speed) / dt
                }

                // 僅在前後航向皆有效且 courseAccuracy >= 0 且 <= 15° 時計算跨界最短角速度
                let currentCourseValid = (0...360).contains(course) && courseAcc >= 0 && courseAcc <= config.maxGeneralCourseAccuracyDeg
                let prevCourseValid = (0...360).contains(prev.course) && prev.courseAccuracy >= 0 && prev.courseAccuracy <= config.maxGeneralCourseAccuracyDeg
                if currentCourseValid && prevCourseValid {
                    let deltaDeg = Self.shortestSignedAngleDegrees(from: prev.course, to: course)
                    let rawOmega = deltaDeg / dt
                    computedOmegaDeg = min(max(rawOmega, -config.maxAngularVelocityDegPerSec), config.maxAngularVelocityDegPerSec)
                    hasValidOmega = true
                }
            }
        }

        // 先保存本筆狀態供下一筆動態差分，不論此次是否通過外推閘門
        if acc >= 0, acc <= config.mainAccuracyMaxMeters {
            previousSample = PreviousSample(
                speed: speed,
                speedAccuracy: speedAcc,
                course: course,
                courseAccuracy: courseAcc,
                monotonicTime: sampleMonotonicTime
            )
        }

        // 閘門 1：開關或過期（>= 3 秒停止外推）
        guard enabled else {
            return HotspotPredictionOutcome(
                coordinate: base, didCompensate: false, lookaheadSeconds: 0,
                angularVelocityDegPerSec: computedOmegaDeg, accelerationMps2: computedAccel, modeLabel: "已關閉"
            )
        }
        guard ageSeconds < config.predictionCutoffAgeSeconds else {
            return HotspotPredictionOutcome(
                coordinate: base, didCompensate: false, lookaheadSeconds: 0,
                angularVelocityDegPerSec: computedOmegaDeg, accelerationMps2: computedAccel, modeLabel: "資料過舊停推"
            )
        }

        // 閘門 2：精度、速度與航向（嚴格要求 courseAccuracy >= 0）
        guard acc >= 0, acc <= config.predictionAccuracyMaxMeters,
              speed >= config.minPredictionSpeedMps,
              (0...360).contains(course),
              courseAcc >= 0, courseAcc <= config.maxGeneralCourseAccuracyDeg else {
            return HotspotPredictionOutcome(
                coordinate: base, didCompensate: false, lookaheadSeconds: 0,
                angularVelocityDegPerSec: computedOmegaDeg, accelerationMps2: computedAccel, modeLabel: "低速/精度不足停推"
            )
        }

        // 閘門 3：急煞檢測（a < -2.0 m/s² 立即歸零）
        if let accel = computedAccel, accel < config.hardBrakeAccelMps2 {
            return HotspotPredictionOutcome(
                coordinate: base, didCompensate: false, lookaheadSeconds: 0,
                angularVelocityDegPerSec: computedOmegaDeg, accelerationMps2: accel, modeLabel: "急煞停推"
            )
        }

        // 計算動態預測時間上限：t_lead = min(t_delay * ageWeight, max(0.15, 0.65 - 0.015 * |ω|))
        let absOmega = hasValidOmega ? abs(computedOmegaDeg) : 0
        let dynamicCap = max(
            config.minLookaheadCapSeconds,
            config.maxLookaheadCapSeconds - config.lookaheadSlopePerDegPerSec * absOmega
        )
        let ageWeight: Double
        if ageSeconds <= config.freshAgeSeconds {
            ageWeight = 1.0
        } else {
            let span = max(0.001, config.predictionCutoffAgeSeconds - config.freshAgeSeconds)
            ageWeight = max(0.0, 1.0 - (ageSeconds - config.freshAgeSeconds) / span)
        }

        let effectiveDelay = max(0.0, measuredPipelineDelaySeconds) * ageWeight
        let lookahead = min(effectiveDelay, dynamicCap)
        guard lookahead > 0.01 else {
            return HotspotPredictionOutcome(
                coordinate: base, didCompensate: false, lookaheadSeconds: 0,
                angularVelocityDegPerSec: computedOmegaDeg, accelerationMps2: computedAccel, modeLabel: "低延遲直出"
            )
        }

        // 決定使用 CTRV 圓弧積分或退化直線 CV
        let canUseCTRV = hasValidOmega
            && speed >= config.minCTRVSpeedMps
            && courseAcc <= config.maxCTRVCourseAccuracyDeg
            && abs(computedOmegaDeg) >= config.straightOmegaThresholdDegPerSec

        let courseRad = course * .pi / 180.0
        let northMeters: Double
        let eastMeters: Double
        let modeLabel: String

        if canUseCTRV {
            let omegaRad = computedOmegaDeg * .pi / 180.0
            let nextCourseRad = courseRad + omegaRad * lookahead
            northMeters = (speed / omegaRad) * (sin(nextCourseRad) - sin(courseRad))
            eastMeters = (speed / omegaRad) * (cos(courseRad) - cos(nextCourseRad))
            modeLabel = "CTRV 彎道預測"
        } else {
            let distance = speed * lookahead
            northMeters = distance * cos(courseRad)
            eastMeters = distance * sin(courseRad)
            modeLabel = "CV 直線預測"
        }

        let projected = Self.offsetCoordinate(from: base, northMeters: northMeters, eastMeters: eastMeters)
        if CLLocationCoordinate2DIsValid(projected) {
            return HotspotPredictionOutcome(
                coordinate: projected,
                didCompensate: true,
                lookaheadSeconds: lookahead,
                angularVelocityDegPerSec: computedOmegaDeg,
                accelerationMps2: computedAccel,
                modeLabel: modeLabel
            )
        }

        return HotspotPredictionOutcome(
            coordinate: base, didCompensate: false, lookaheadSeconds: 0,
            angularVelocityDegPerSec: computedOmegaDeg, accelerationMps2: computedAccel, modeLabel: "無效座標保護"
        )
    }

    /// 計算兩個角度之間的最短有向差值（範圍 [-180, +180]，正確處理 359° -> 1° 跨界）。
    static func shortestSignedAngleDegrees(from previous: Double, to current: Double) -> Double {
        let diffRad = (current - previous) * .pi / 180.0
        return atan2(sin(diffRad), cos(diffRad)) * 180.0 / .pi
    }

    /// WGS84 橢球局部曲率近似偏移，提升中高緯度投影精度。
    static func offsetCoordinate(
        from base: CLLocationCoordinate2D,
        northMeters: Double,
        eastMeters: Double
    ) -> CLLocationCoordinate2D {
        let a = 6_378_137.0
        let e2 = 0.00669437999014
        let latRad = base.latitude * .pi / 180.0
        let sinLat = sin(latRad)
        let cosLat = cos(latRad)
        let denom = sqrt(1.0 - e2 * sinLat * sinLat)
        let meridianRadius = a * (1.0 - e2) / (denom * denom * denom)
        let primeVerticalRadius = a / denom

        let dLatRad = northMeters / meridianRadius
        let horizontalRadius = primeVerticalRadius * cosLat
        let dLonRad = abs(horizontalRadius) > 1e-3 ? (eastMeters / horizontalRadius) : 0.0

        return CLLocationCoordinate2D(
            latitude: base.latitude + dLatRad * 180.0 / .pi,
            longitude: base.longitude + dLonRad * 180.0 / .pi
        )
    }
}

// MARK: - V1.1 核心引擎（驗證 + 過期生命週期 + Latest-wins 佇列 + 狀態機）

/// 完全獨立於 SwiftUI View 的純邏輯熱點定位引擎，供 UI 與離線單元測試共用。
final class HotspotGPSEngine {
    struct Constants {
        static let mainAccuracyMaxMeters = 65.0
        static let freshAgeSeconds = 1.5
        static let predictionCutoffAgeSeconds = 3.0
        static let expiredInterruptSeconds = 5.0
        static let periodicRefreshSeconds = 2.0
        static let consecutiveFailureLimit = 3
        static let minCoordinateDeltaDeg = 1e-7
    }

    struct PendingWriteCandidate {
        let targetCoordinate: CLLocationCoordinate2D
        let payload: HotspotGPSPayload
        let prediction: HotspotPredictionOutcome
        let baseAgeSeconds: TimeInterval
        let receivedAtUptime: TimeInterval
        let hasNewFix: Bool
        let syncEpoch: UInt64
    }

    typealias UptimeProvider = () -> TimeInterval
    typealias ApplyWriter = @Sendable (CLLocationCoordinate2D, @escaping @Sendable (Int32) -> Void) -> Void

    private let lock = NSLock()
    private let uptime: UptimeProvider
    private let writer: ApplyWriter
    private let predictor = HotspotMotionPredictor()
    private let stateQueue: DispatchQueue

    // 可被 View 觀察的回呼（固定派發於 stateQueue，真實 App 為 main queue）
    var onStateChange: ((HotspotSyncState) -> Void)?
    var onCoordinateApplied: ((CLLocationCoordinate2D) -> Void)?
    var onDiagnosticsChange: ((HotspotDiagnosticsSnapshot) -> Void)?
    var onConcludedFailure: ((Int32, Int) -> Void)?

    // 設定開關
    var leadCompensationEnabled: Bool {
        get { lock.withLock { _leadCompensationEnabled } }
        set { lock.withLock { _leadCompensationEnabled = newValue } }
    }
    private var _leadCompensationEnabled = true

    // 狀態與歷史追蹤（受 lock 保護）
    private var isActive = false
    private var currentSessionID: String?
    private var lastAcceptedSeq: UInt64?
    private var lastSeenFixKey: String?
    private var lastFixFirstSeenUptime: TimeInterval?

    // 斷線／無新資料 Watchdog 追蹤（受 lock 保護）
    private var lastValidFixReceivedUptime: TimeInterval?
    private var lastValidFixBaseAgeSeconds: TimeInterval = 0
    private var lastValidFixAccuracy: Double = 0
    private var syncEpoch: UInt64 = 0
    private var freshnessTimer: DispatchSourceTimer?

    // Latest-wins 寫入槽位控制（僅寫入成功才更新 lastAppliedCoordinate；以 writeID + generation 隔離跨代回呼）
    private var activeWriteID: UUID?
    private var pendingCandidate: PendingWriteCandidate?
    private var lastAppliedCoordinate: CLLocationCoordinate2D?
    private var lastAppliedUptime: TimeInterval = -10_000
    private var consecutiveFailures = 0
    private var runGeneration: UInt64 = 0

    // 診斷量測資料
    private var diagnostics = HotspotDiagnosticsSnapshot()
    private var recentApplyUptimes: [TimeInterval] = []
    private var smoothedTransportHalfRttSeconds: TimeInterval = 0.05
    private var smoothedApplyDurationSeconds: TimeInterval = 0.12

    init(
        stateQueue: DispatchQueue = .main,
        uptimeProvider: @escaping UptimeProvider = { ProcessInfo.processInfo.systemUptime },
        writer: @escaping ApplyWriter
    ) {
        self.stateQueue = stateQueue
        self.uptime = uptimeProvider
        self.writer = writer
    }

    deinit {
        lock.lock()
        freshnessTimer?.cancel()
        freshnessTimer = nil
        lock.unlock()
    }

    var currentState: HotspotSyncState {
        lock.withLock { _currentState }
    }
    private var _currentState: HotspotSyncState = .idle

    var isFollowing: Bool {
        lock.withLock { isActive }
    }

    var currentDiagnostics: HotspotDiagnosticsSnapshot {
        lock.withLock { diagnostics }
    }

    func beginFollow(transportLabel: String) {
        let initialState: HotspotSyncState
        let diagSnapshot: HotspotDiagnosticsSnapshot
        lock.lock()
        runGeneration &+= 1
        isActive = true
        currentSessionID = nil
        lastAcceptedSeq = nil
        lastSeenFixKey = nil
        lastFixFirstSeenUptime = nil
        lastValidFixReceivedUptime = nil
        lastValidFixBaseAgeSeconds = 0
        lastValidFixAccuracy = 0
        syncEpoch &+= 1
        activeWriteID = nil
        pendingCandidate = nil
        lastAppliedCoordinate = nil
        lastAppliedUptime = -10_000
        consecutiveFailures = 0
        predictor.reset()
        recentApplyUptimes.removeAll()
        diagnostics = HotspotDiagnosticsSnapshot()
        diagnostics.transportLabel = transportLabel
        initialState = .connecting(detail: "連線 iPhone GPS 中…")
        _currentState = initialState
        diagSnapshot = diagnostics
        startFreshnessTimerLocked()
        lock.unlock()

        emitState(initialState)
        emitDiagnostics(diagSnapshot)
    }

    func stopFollow(reason: String? = nil) {
        let nextState: HotspotSyncState
        lock.lock()
        runGeneration &+= 1
        isActive = false
        activeWriteID = nil
        pendingCandidate = nil
        lastValidFixReceivedUptime = nil
        syncEpoch &+= 1
        freshnessTimer?.cancel()
        freshnessTimer = nil
        predictor.reset()
        if let reason {
            nextState = .stopped(reason: reason)
        } else {
            nextState = .idle
        }
        _currentState = nextState
        lock.unlock()

        emitState(nextState)
    }

    /// 供背景看門狗或離線測試手動推進時鐘後，立即重新評估最後有效定位是否已過期。
    @discardableResult
    func evaluateFreshnessNow() -> HotspotSyncState {
        let now = uptime()
        var emittedState: HotspotSyncState?
        var diagSnapshot: HotspotDiagnosticsSnapshot?
        let resultingState: HotspotSyncState

        lock.lock()
        guard isActive else {
            resultingState = _currentState
            lock.unlock()
            return resultingState
        }
        (emittedState, diagSnapshot) = evaluateFreshnessLocked(now: now, isConnectionLost: false, connectingDetail: nil)
        resultingState = _currentState
        lock.unlock()

        if let diagSnapshot { emitDiagnostics(diagSnapshot) }
        if let emittedState { emitState(emittedState) }
        return resultingState
    }

    func updateTransportState(
        connectingDetail: String,
        transportLabel: String,
        isConnectionLost: Bool = false
    ) {
        let now = uptime()
        var emittedState: HotspotSyncState?
        var diagSnapshot: HotspotDiagnosticsSnapshot?
        lock.lock()
        guard isActive else {
            lock.unlock()
            return
        }
        if isConnectionLost {
            syncEpoch &+= 1
        }
        diagnostics.transportLabel = transportLabel
        (emittedState, diagSnapshot) = evaluateFreshnessLocked(
            now: now,
            isConnectionLost: isConnectionLost,
            connectingDetail: connectingDetail
        )
        if diagSnapshot == nil {
            diagSnapshot = diagnostics
        }
        lock.unlock()

        if let diagSnapshot { emitDiagnostics(diagSnapshot) }
        if let emittedState { emitState(emittedState) }
    }

    private func startFreshnessTimerLocked() {
        freshnessTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            self?.evaluateFreshnessNow()
        }
        timer.resume()
        freshnessTimer = timer
    }

    /// 在持鎖狀態下根據最後一次收到有效定位的時間，即時判斷資料是否老化、品質下降或已中斷。
    private func evaluateFreshnessLocked(
        now: TimeInterval,
        isConnectionLost: Bool,
        connectingDetail: String?
    ) -> (HotspotSyncState?, HotspotDiagnosticsSnapshot?) {
        guard let lastReceived = lastValidFixReceivedUptime else {
            if let connectingDetail, !_currentState.isSyncedOK {
                return (updateStateLocked(.connecting(detail: connectingDetail)), nil)
            }
            return (nil, nil)
        }

        let estimatedAge = lastValidFixBaseAgeSeconds + max(0, now - lastReceived)
        diagnostics.fixAgeMs = Int((estimatedAge * 1000.0).rounded())

        if estimatedAge > Constants.expiredInterruptSeconds {
            // 超過 5 秒沒有任何新有效定位（含完全斷線收不到資料），遞增 syncEpoch 讓之前殘留的寫入無法再背書為已同步
            if case .interrupted = _currentState {} else {
                syncEpoch &+= 1
            }
            pendingCandidate = nil
            let reason: String
            if isConnectionLost, let connectingDetail, !connectingDetail.isEmpty {
                reason = "\(connectingDetail)（已逾 \(String(format: "%.1f", estimatedAge)) 秒無新定位）"
            } else {
                reason = String(format: "已超過 %.1f 秒未收到 iPhone 新定位", estimatedAge)
            }
            return (updateStateLocked(.interrupted(reason: reason)), diagnostics)
        }

        if isConnectionLost, let connectingDetail {
            // 雖尚未超過 5 秒中斷門檻，但傳輸連線明確已斷線／進入重連退避，不得繼續維持 .synced 假象
            return (updateStateLocked(.connecting(detail: connectingDetail)), diagnostics)
        }

        if estimatedAge > Constants.predictionCutoffAgeSeconds, _currentState.isSyncedOK {
            return (updateStateLocked(.signalDegraded(accuracy: lastValidFixAccuracy, ageSeconds: estimatedAge)), diagnostics)
        }

        return (nil, nil)
    }

    /// 接收一筆來自 iPhone 的封包與當次傳輸量測 RTT（秒，選填）。
    func ingest(payload: HotspotGPSPayload, transportRttSeconds: TimeInterval? = nil) {
        let now = uptime()

        var dispatchCandidate: PendingWriteCandidate?
        var dispatchGen: UInt64 = 0
        var dispatchWriteID = UUID()
        var stateToEmit: HotspotSyncState?
        var diagToEmit: HotspotDiagnosticsSnapshot?

        lock.lock()
        guard isActive else {
            lock.unlock()
            return
        }

        if let rtt = transportRttSeconds, rtt >= 0 {
            let rttMs = Int((rtt * 1000.0).rounded())
            diagnostics.transportRttMs = rttMs
            // 以指數移動平均記錄單程近似傳輸耗時（上限 1.0 秒防極端值污染）
            let clampedHalfRtt = min(rtt * 0.5, 1.0)
            smoothedTransportHalfRttSeconds = 0.7 * smoothedTransportHalfRttSeconds + 0.3 * clampedHalfRtt
        }
        if let powerMode = payload.powerMode {
            diagnostics.latestPowerMode = powerMode
        }

        // 1. Session 變動與 seq 順序驗證
        if let sid = payload.sessionID {
            if sid != currentSessionID {
                currentSessionID = sid
                lastAcceptedSeq = nil
                lastSeenFixKey = nil
                lastFixFirstSeenUptime = nil
                predictor.reset()
            } else if let incomingSeq = payload.seq, let prevSeq = lastAcceptedSeq, incomingSeq < prevSeq {
                diagnostics.droppedOrExpiredCount += 1
                diagToEmit = diagnostics
                lock.unlock()
                if let diagToEmit { emitDiagnostics(diagToEmit) }
                return
            }
        }

        // 2. 基礎有效性檢查（尚未定位或無效座標）
        let rawCoord = CLLocationCoordinate2D(latitude: payload.lat, longitude: payload.lon)
        guard let acc = payload.accuracy, acc >= 0,
              !(payload.lat == 0 && payload.lon == 0),
              CLLocationCoordinate2DIsValid(rawCoord) else {
            let next = HotspotSyncState.waitingForFix(detail: "已連上 iPhone，等待衛星定位…")
            stateToEmit = updateStateLocked(next)
            diagToEmit = diagnostics
            lock.unlock()
            if let diagToEmit { emitDiagnostics(diagToEmit) }
            if let stateToEmit { emitState(stateToEmit) }
            return
        }

        // 3. 主定位精度門檻（0 ~ 65 m）
        guard acc <= Constants.mainAccuracyMaxMeters else {
            diagnostics.droppedOrExpiredCount += 1
            let next = HotspotSyncState.waitingForFix(
                detail: String(format: "GPS 精度過差 (±%.0fm > %.0fm)，暫停寫入", acc, Constants.mainAccuracyMaxMeters)
            )
            stateToEmit = updateStateLocked(next)
            diagToEmit = diagnostics
            lock.unlock()
            if let diagToEmit { emitDiagnostics(diagToEmit) }
            if let stateToEmit { emitState(stateToEmit) }
            return
        }

        // 4. 判定是否為新衛星取樣 & 計算正確資料年齡（嚴禁重複疊加！）
        let fixKey = "\(payload.sessionID ?? "_")|\(payload.seq.map(String.init) ?? String(format: "%.7f,%.7f,%.3f", payload.lat, payload.lon, payload.timestamp ?? 0))"
        let isNewFix = (fixKey != lastSeenFixKey)
        if isNewFix {
            lastSeenFixKey = fixKey
            lastFixFirstSeenUptime = now
        }
        if let seq = payload.seq {
            lastAcceptedSeq = seq
            diagnostics.lastSeq = seq
        }

        let ageSeconds: TimeInterval
        if let ageMs = payload.ageMs {
            // 發送端已提供截至回傳當下的單調年齡，每次重讀直接採用最新值，絕不重複累加
            ageSeconds = Double(max(0, ageMs)) / 1000.0
        } else if let firstSeen = lastFixFirstSeenUptime {
            ageSeconds = max(0, now - firstSeen)
        } else {
            ageSeconds = 0
        }
        diagnostics.fixAgeMs = Int((ageSeconds * 1000.0).rounded())

        // 5. 超過 5 秒定位中斷門檻（或發送端標記過期且超過門檻）：停止預測、停止寫入，絕不假同步
        if ageSeconds > Constants.expiredInterruptSeconds || (payload.stale == true && ageSeconds >= Constants.predictionCutoffAgeSeconds) {
            diagnostics.droppedOrExpiredCount += 1
            syncEpoch &+= 1
            pendingCandidate = nil
            let reason = String(format: "超過 %.1f 秒無新定位", ageSeconds)
            stateToEmit = updateStateLocked(.interrupted(reason: reason))
            diagToEmit = diagnostics
            lock.unlock()
            if let diagToEmit { emitDiagnostics(diagToEmit) }
            if let stateToEmit { emitState(stateToEmit) }
            return
        }

        // 記錄最後有效樣本的抵達單調時鐘，供 Watchdog 與寫入完成回呼比對現況
        lastValidFixReceivedUptime = now
        lastValidFixBaseAgeSeconds = ageSeconds
        lastValidFixAccuracy = acc

        // 6. V1.3 自適應 CTRV 預測（內部於 >= 3 秒、急煞、低速、負精度時自動停推）
        let estimatedPipelineDelay = smoothedTransportHalfRttSeconds + smoothedApplyDurationSeconds
        let prediction = predictor.predict(
            from: rawCoord,
            payload: payload,
            ageSeconds: ageSeconds,
            measuredPipelineDelaySeconds: estimatedPipelineDelay,
            sampleMonotonicTime: now,
            enabled: _leadCompensationEnabled
        )
        diagnostics.predictorLabel = prediction.modeLabel

        let candidate = PendingWriteCandidate(
            targetCoordinate: prediction.coordinate,
            payload: payload,
            prediction: prediction,
            baseAgeSeconds: ageSeconds,
            receivedAtUptime: now,
            hasNewFix: isNewFix,
            syncEpoch: syncEpoch
        )

        // 7. 判斷是否需要送寫（只要正在寫入中或待處理槽仍有舊候選點，絕對不可略過回到原點的最新位置，避免寫入完後倒退套用舊點）
        let needsSend: Bool
        if activeWriteID != nil || pendingCandidate != nil {
            needsSend = true
        } else if let lastApplied = lastAppliedCoordinate {
            let moved = abs(lastApplied.latitude - candidate.targetCoordinate.latitude) > Constants.minCoordinateDeltaDeg ||
                        abs(lastApplied.longitude - candidate.targetCoordinate.longitude) > Constants.minCoordinateDeltaDeg
            let periodicElapsed = (now - lastAppliedUptime) >= Constants.periodicRefreshSeconds
            needsSend = moved || periodicElapsed
        } else {
            needsSend = true
        }

        guard needsSend else {
            // 無需再次呼叫 FFI，依目前實際套用過的狀態刷新年齡等級
            if _currentState.isSyncedOK {
                let refreshedState = buildSyncedState(candidate: candidate, ageSeconds: ageSeconds)
                stateToEmit = updateStateLocked(refreshedState)
            }
            diagToEmit = diagnostics
            lock.unlock()
            if let diagToEmit { emitDiagnostics(diagToEmit) }
            if let stateToEmit { emitState(stateToEmit) }
            return
        }

        // 8. Latest-wins 槽位排程：忙碌時取代待處理槽，空閒時立刻寫入
        if activeWriteID != nil {
            if pendingCandidate != nil {
                diagnostics.replacedInQueueCount += 1
            }
            pendingCandidate = candidate
            if !_currentState.isSyncedOK {
                stateToEmit = updateStateLocked(.receivedPendingApply(accuracy: acc, ageSeconds: ageSeconds))
            }
            diagToEmit = diagnostics
            lock.unlock()
            if let diagToEmit { emitDiagnostics(diagToEmit) }
            if let stateToEmit { emitState(stateToEmit) }
            return
        }

        dispatchWriteID = UUID()
        activeWriteID = dispatchWriteID
        dispatchCandidate = candidate
        dispatchGen = runGeneration
        if !_currentState.isSyncedOK {
            stateToEmit = updateStateLocked(.receivedPendingApply(accuracy: acc, ageSeconds: ageSeconds))
        }
        diagToEmit = diagnostics
        lock.unlock()

        if let diagToEmit { emitDiagnostics(diagToEmit) }
        if let stateToEmit { emitState(stateToEmit) }
        if let dispatchCandidate {
            performWrite(dispatchCandidate, generation: dispatchGen, writeID: dispatchWriteID)
        }
    }

    private func performWrite(_ candidate: PendingWriteCandidate, generation: UInt64, writeID: UUID) {
        let beforeSendUptime = uptime()
        let queueWaitSeconds = max(0, beforeSendUptime - candidate.receivedAtUptime)
        let effectiveAgeAtWrite = candidate.baseAgeSeconds + queueWaitSeconds

        // 寫入前最後過期防線：若在槽位中等待導致資料總年齡超過 5 秒，立刻放棄寫入！
        if effectiveAgeAtWrite > Constants.expiredInterruptSeconds {
            var nextCandidate: PendingWriteCandidate?
            var nextGen: UInt64 = 0
            var nextWriteID = UUID()
            var emittedState: HotspotSyncState?
            var emittedDiag: HotspotDiagnosticsSnapshot?

            lock.lock()
            guard isActive, generation == runGeneration, activeWriteID == writeID else {
                lock.unlock()
                return
            }
            diagnostics.queueWaitMs = Int((queueWaitSeconds * 1000.0).rounded())
            diagnostics.droppedOrExpiredCount += 1
            if let queued = pendingCandidate {
                pendingCandidate = nil
                nextCandidate = queued
                nextGen = runGeneration
                nextWriteID = UUID()
                activeWriteID = nextWriteID
            } else {
                activeWriteID = nil
                emittedState = updateStateLocked(.interrupted(reason: String(format: "待處理定位逾時 (%.1fs)", effectiveAgeAtWrite)))
            }
            emittedDiag = diagnostics
            lock.unlock()

            if let emittedDiag { emitDiagnostics(emittedDiag) }
            if let emittedState { emitState(emittedState) }
            if let nextCandidate {
                performWrite(nextCandidate, generation: nextGen, writeID: nextWriteID)
            }
            return
        }

        writer(candidate.targetCoordinate) { [weak self] code in
            guard let self else { return }
            self.handleWriteCompleted(
                code: code,
                candidate: candidate,
                generation: generation,
                writeID: writeID,
                sendStartedUptime: beforeSendUptime,
                queueWaitSeconds: queueWaitSeconds
            )
        }
    }

    private func handleWriteCompleted(
        code: Int32,
        candidate: PendingWriteCandidate,
        generation: UInt64,
        writeID: UUID,
        sendStartedUptime: TimeInterval,
        queueWaitSeconds: TimeInterval
    ) {
        let finishedUptime = uptime()
        let applyDuration = max(0, finishedUptime - sendStartedUptime)

        var nextCandidate: PendingWriteCandidate?
        var nextGen: UInt64 = 0
        var nextWriteID = UUID()
        var emittedState: HotspotSyncState?
        var emittedDiag: HotspotDiagnosticsSnapshot?
        var appliedCoordToEmit: CLLocationCoordinate2D?
        var concludedFailure: (code: Int32, streak: Int)?

        lock.lock()
        // 嚴格驗證 generation 與 writeID：舊工作階段遲到的回呼絕不能清掉新工作階段的待處理槽與 activeWriteID
        guard isActive, generation == runGeneration, activeWriteID == writeID else {
            lock.unlock()
            return
        }

        diagnostics.queueWaitMs = Int((queueWaitSeconds * 1000.0).rounded())
        diagnostics.applyDurationMs = Int((applyDuration * 1000.0).rounded())

        if code == 0 {
            consecutiveFailures = 0
            diagnostics.consecutiveApplyFailures = 0
            // 只在寫入成功後才更新 lastAppliedCoordinate 與已同步狀態
            lastAppliedCoordinate = candidate.targetCoordinate
            lastAppliedUptime = finishedUptime
            diagnostics.lastSuccessAt = Date()
            smoothedApplyDurationSeconds = 0.7 * smoothedApplyDurationSeconds + 0.3 * min(applyDuration, 1.0)

            recentApplyUptimes.append(finishedUptime)
            recentApplyUptimes.removeAll { finishedUptime - $0 > 5.0 }
            if recentApplyUptimes.count >= 2,
               let oldest = recentApplyUptimes.first,
               finishedUptime - oldest > 0.05 {
                diagnostics.effectiveUpdateHz = Double(recentApplyUptimes.count - 1) / (finishedUptime - oldest)
            } else {
                diagnostics.effectiveUpdateHz = 1.0
            }

            let candidateOwnAge = candidate.baseAgeSeconds + max(0, finishedUptime - candidate.receivedAtUptime)
            let currentSystemAge = lastValidFixReceivedUptime.map {
                lastValidFixBaseAgeSeconds + max(0, finishedUptime - $0)
            } ?? candidateOwnAge
            // 不借用更新點較小的年齡，避免舊寫入回調靠更新候選點的年齡偽裝為低延遲
            let effectiveAge = max(candidateOwnAge, currentSystemAge)

            // 即使舊寫入完成，狀態仍必須反映當前的連線與資料世代：
            // 1. 超過 5 秒必須維持/轉為 .interrupted，不得退回 .signalDegraded
            // 2. 若這筆寫入屬於斷線或中斷前的舊世代 (candidate.syncEpoch != syncEpoch)，
            //    就算期間已重連收到新定位仍在排隊，舊回呼也不可提前把畫面切回 .synced，
            //    必須維持目前的 .connecting / .receivedPendingApply 直到新定位自己的寫入成功為止。
            if effectiveAge > Constants.expiredInterruptSeconds {
                let reason = String(format: "已超過 %.1f 秒未收到 iPhone 新定位", effectiveAge)
                emittedState = updateStateLocked(.interrupted(reason: reason))
            } else if candidate.syncEpoch != syncEpoch {
                emittedState = nil
            } else {
                emittedState = updateStateLocked(buildSyncedState(candidate: candidate, ageSeconds: effectiveAge))
            }
            appliedCoordToEmit = candidate.targetCoordinate

            if let queued = pendingCandidate {
                pendingCandidate = nil
                nextCandidate = queued
                nextGen = runGeneration
                nextWriteID = UUID()
                activeWriteID = nextWriteID
            } else {
                activeWriteID = nil
            }
        } else {
            consecutiveFailures += 1
            diagnostics.consecutiveApplyFailures = consecutiveFailures

            if consecutiveFailures >= Constants.consecutiveFailureLimit {
                // 連續失敗達上限：立刻結束跟隨、清除佇列與狀態，絕不保留 isFollowing = true 或假同步！
                let streak = consecutiveFailures
                runGeneration &+= 1
                isActive = false
                activeWriteID = nil
                pendingCandidate = nil
                lastValidFixReceivedUptime = nil
                freshnessTimer?.cancel()
                freshnessTimer = nil
                predictor.reset()
                emittedState = updateStateLocked(.stopped(reason: "連續 \(streak) 次寫入失敗 (code \(code))"))
                concludedFailure = (code, streak)
            } else {
                emittedState = updateStateLocked(.applyFailed(streak: consecutiveFailures, code: code))
                if let queued = pendingCandidate {
                    pendingCandidate = nil
                    nextCandidate = queued
                    nextGen = runGeneration
                    nextWriteID = UUID()
                    activeWriteID = nextWriteID
                } else {
                    activeWriteID = nil
                }
            }
        }

        emittedDiag = diagnostics
        lock.unlock()

        if let appliedCoordToEmit {
            stateQueue.async { [weak self] in
                self?.onCoordinateApplied?(appliedCoordToEmit)
            }
        }
        if let emittedDiag { emitDiagnostics(emittedDiag) }
        if let emittedState { emitState(emittedState) }
        if let concludedFailure {
            stateQueue.async { [weak self] in
                self?.onConcludedFailure?(concludedFailure.code, concludedFailure.streak)
            }
            return
        }
        if let nextCandidate {
            performWrite(nextCandidate, generation: nextGen, writeID: nextWriteID)
        }
    }

    private func buildSyncedState(candidate: PendingWriteCandidate, ageSeconds: TimeInterval) -> HotspotSyncState {
        let acc = candidate.payload.accuracy ?? 0
        let speedKmh = (candidate.payload.speed ?? -1) >= 0 ? (candidate.payload.speed ?? 0) * 3.6 : -1

        if ageSeconds > Constants.expiredInterruptSeconds {
            return .interrupted(reason: String(format: "已超過 %.1f 秒未收到 iPhone 新定位", ageSeconds))
        } else if ageSeconds > Constants.predictionCutoffAgeSeconds {
            return .signalDegraded(accuracy: acc, ageSeconds: ageSeconds)
        } else if ageSeconds > Constants.freshAgeSeconds {
            return .latencyDegraded(accuracy: acc, speedKmh: speedKmh, ageSeconds: ageSeconds)
        } else {
            return .synced(
                accuracy: acc,
                speedKmh: speedKmh,
                didCompensate: candidate.prediction.didCompensate,
                modeLabel: candidate.prediction.modeLabel
            )
        }
    }

    private func updateStateLocked(_ next: HotspotSyncState) -> HotspotSyncState? {
        guard next != _currentState else { return nil }
        _currentState = next
        return next
    }

    private func emitState(_ state: HotspotSyncState) {
        stateQueue.async { [weak self] in
            self?.onStateChange?(state)
        }
    }

    private func emitDiagnostics(_ snapshot: HotspotDiagnosticsSnapshot) {
        stateQueue.async { [weak self] in
            self?.onDiagnosticsChange?(snapshot)
        }
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
