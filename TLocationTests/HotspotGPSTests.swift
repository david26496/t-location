//
//  HotspotGPSTests.swift
//  TLocationTests
//

import CoreLocation
import Foundation
import Testing
@testable import TLocation

/// 涵蓋 V1.1 三大離線重現驗收情境、V1.2 配對編解碼，以及 V1.3 CTRV 混合預測閘門。
struct HotspotGPSTests {

    // MARK: - V1.1 驗收情境 1：60 秒過期舊座標仍回 HTTP 200，不得顯示已同步或送出座標

    @Test func expired60sCoordinatesStopApplyingAndShowInterrupted() {
        var fakeUptime: TimeInterval = 1_000.0
        var writeCount = 0
        var latestState: HotspotSyncState = .idle

        let engine = HotspotGPSEngine(
            stateQueue: DispatchQueue(label: "test.state"),
            uptimeProvider: { fakeUptime },
            writer: { _, completion in
                writeCount += 1
                completion(0)
            }
        )
        engine.onStateChange = { latestState = $0 }
        engine.beginFollow(transportLabel: "測試傳輸")

        // 先送入一筆 60 秒前的過期座標（車速 60 km/h，精度 ±4m）
        let expiredPayload = HotspotGPSPayload(
            type: "gps",
            lat: 25.033964,
            lon: 121.564468,
            accuracy: 4.0,
            speed: 16.67,
            course: 90.0,
            speedAccuracy: 0.5,
            courseAccuracy: 3.0,
            timestamp: 1_734_336_000.0,
            ageMs: 60_000,
            seq: 10,
            sessionID: "sess-1",
            stale: true,
            powerMode: "high_precision"
        )

        // 持續輪詢模擬
        for _ in 0..<5 {
            fakeUptime += 0.3
            engine.ingest(payload: expiredPayload, transportRttSeconds: 0.02)
        }

        // 寫入次數必須為 0，且狀態不可為已同步
        #expect(writeCount == 0)
        if case .interrupted = engine.currentState {
            // 符合預期
        } else {
            Issue.record("預期應為定位中斷，實際為 \(engine.currentState)")
        }
        #expect(!engine.currentState.isSyncedOK)
        _ = latestState
    }

    // MARK: - V1.1 驗收情境 2：寫入忙碌 (500ms) 期間收到新座標，必須觸發 Latest-wins 不卡 2.5 秒

    @Test func latestWinsAppliesNewestCoordinateImmediatelyAfterBusyWrite() {
        var fakeUptime: TimeInterval = 2_000.0
        var appliedCoords: [CLLocationCoordinate2D] = []
        var pendingCompletion: (@Sendable (Int32) -> Void)?

        let engine = HotspotGPSEngine(
            stateQueue: DispatchQueue(label: "test.state"),
            uptimeProvider: { fakeUptime },
            writer: { coord, completion in
                appliedCoords.append(coord)
                if pendingCompletion == nil && appliedCoords.count == 1 {
                    // 模擬第一筆 A 正在寫入且尚未完成
                    pendingCompletion = completion
                } else {
                    completion(0)
                }
            }
        )
        engine.leadCompensationEnabled = false
        engine.beginFollow(transportLabel: "測試傳輸")

        let coordA = HotspotGPSPayload(
            type: "gps", lat: 25.030000, lon: 121.560000, accuracy: 4.0,
            speed: 10.0, course: 0.0, speedAccuracy: 0.5, courseAccuracy: 4.0,
            timestamp: 100.0, ageMs: 50, seq: 1, sessionID: "sess-lw", stale: false, powerMode: nil
        )
        let coordB = HotspotGPSPayload(
            type: "gps", lat: 25.030200, lon: 121.560200, accuracy: 4.0,
            speed: 10.0, course: 0.0, speedAccuracy: 0.5, courseAccuracy: 4.0,
            timestamp: 100.3, ageMs: 50, seq: 2, sessionID: "sess-lw", stale: false, powerMode: nil
        )
        let coordC = HotspotGPSPayload(
            type: "gps", lat: 25.030500, lon: 121.560500, accuracy: 4.0,
            speed: 10.0, course: 0.0, speedAccuracy: 0.5, courseAccuracy: 4.0,
            timestamp: 100.6, ageMs: 50, seq: 3, sessionID: "sess-lw", stale: false, powerMode: nil
        )

        // 0 ms: 送入 A，卡在 writer 未完成
        engine.ingest(payload: coordA, transportRttSeconds: 0.01)
        #expect(appliedCoords.count == 1)

        // 300 ms: 送入 B，寫入忙碌，B 進入槽位
        fakeUptime += 0.3
        engine.ingest(payload: coordB, transportRttSeconds: 0.01)

        // 400 ms: 送入 C，B 被 C 覆蓋（Latest-wins）
        fakeUptime += 0.1
        engine.ingest(payload: coordC, transportRttSeconds: 0.01)
        #expect(appliedCoords.count == 1)

        // 500 ms: A 完成寫入 -> 應立即取出 C 寫入（跳過過時的 B，不需等 2.5 秒！）
        fakeUptime += 0.1
        pendingCompletion?(0)

        #expect(appliedCoords.count == 2)
        #expect(abs(appliedCoords[1].latitude - 25.030500) < 1e-6)
        #expect(engine.currentDiagnostics.replacedInQueueCount == 1)
    }

    // MARK: - V1.1 驗收情境 3：連續三次寫入失敗必須結束工作階段、停止跟隨並不得顯示已同步

    @Test func threeConsecutiveApplyFailuresStopFollowingAndPreventFalseSync() {
        var fakeUptime: TimeInterval = 3_000.0
        var concludedCount = 0

        let engine = HotspotGPSEngine(
            stateQueue: DispatchQueue(label: "test.state"),
            uptimeProvider: { fakeUptime },
            writer: { _, completion in
                completion(11) // 模擬底層寫入失敗
            }
        )
        engine.leadCompensationEnabled = false
        engine.onConcludedFailure = { _, _ in
            concludedCount += 1
        }
        engine.beginFollow(transportLabel: "測試傳輸")

        for i in 1...4 {
            fakeUptime += 0.5
            let p = HotspotGPSPayload(
                type: "gps",
                lat: 25.030000 + Double(i) * 0.0001,
                lon: 121.560000,
                accuracy: 4.0,
                speed: 5.0,
                course: 0.0,
                speedAccuracy: 0.5,
                courseAccuracy: 3.0,
                timestamp: 200.0 + Double(i),
                ageMs: 20,
                seq: UInt64(i),
                sessionID: "sess-fail",
                stale: false,
                powerMode: nil
            )
            engine.ingest(payload: p, transportRttSeconds: 0.01)
        }

        #expect(!engine.isFollowing)
        #expect(!engine.currentState.isSyncedOK)
        if case .stopped = engine.currentState {
            // 符合預期
        } else {
            Issue.record("連續三次失敗後預期應轉為 .stopped，實際為 \(engine.currentState)")
        }
    }

    // MARK: - V1.1 主定位精度上限（> 65m 拒用）

    @Test func rejectsCoarseAccuracyAbove65Meters() {
        var fakeUptime: TimeInterval = 4_000.0
        var writeCount = 0
        let engine = HotspotGPSEngine(
            stateQueue: DispatchQueue(label: "test.state"),
            uptimeProvider: { fakeUptime },
            writer: { _, completion in
                writeCount += 1
                completion(0)
            }
        )
        engine.beginFollow(transportLabel: "測試傳輸")

        let coarsePayload = HotspotGPSPayload(
            type: "gps", lat: 25.033964, lon: 121.564468, accuracy: 120.0,
            speed: 10.0, course: 90.0, speedAccuracy: 1.0, courseAccuracy: 5.0,
            timestamp: 10.0, ageMs: 50, seq: 1, sessionID: "sess-acc", stale: false, powerMode: nil
        )
        fakeUptime += 0.1
        engine.ingest(payload: coarsePayload)
        #expect(writeCount == 0)
        #expect(!engine.currentState.isSyncedOK)
    }

    // MARK: - V1.2 256-bit 配對碼編解碼驗證

    @Test func pairingURLRoundTrips256BitCredential() {
        let psk = Data((0..<32).map { UInt8($0 * 7 & 0xFF) })
        let base64URL = psk.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let urlString = "tlocation://pair?v=1&id=ab12cd34&psk=\(base64URL)&name=My%20iPhone"

        let parsed = HotspotPairingCredential.parse(pairingURLString: urlString)
        #expect(parsed != nil)
        #expect(parsed?.keyID == "ab12cd34")
        #expect(parsed?.pskData == psk)
        #expect(parsed?.deviceName == "My iPhone")

        // 過短的金鑰必須被拒絕
        let shortKey = Data(repeating: 0x11, count: 8).base64EncodedString()
        #expect(HotspotPairingCredential.parse(pairingURLString: "tlocation://pair?v=1&id=bad&psk=\(shortKey)") == nil)
    }

    // MARK: - V1.3 自適應 CTRV：負數 courseAccuracy、359°->1° 跨界、急煞歸零

    @Test func ctrvRespectsNegativeCourseAccuracyWrapAroundAndHardBrake() {
        let predictor = HotspotMotionPredictor()
        let base = CLLocationCoordinate2D(latitude: 25.0, longitude: 121.5)

        // 1. courseAccuracy < 0 必須停推
        let invalidCoursePayload = HotspotGPSPayload(
            type: "gps", lat: 25.0, lon: 121.5, accuracy: 5.0,
            speed: 15.0, course: 10.0, speedAccuracy: 0.5, courseAccuracy: -1.0,
            timestamp: 1.0, ageMs: 50, seq: 1, sessionID: "s", stale: false, powerMode: nil
        )
        let r1 = predictor.predict(
            from: base, payload: invalidCoursePayload, ageSeconds: 0.05,
            measuredPipelineDelaySeconds: 0.4, sampleMonotonicTime: 10.0, enabled: true
        )
        #expect(!r1.didCompensate)

        // 2. 跨界角速度驗證：359° -> 1° 在 1 秒內變化應為 +2°/s，而非 -358°/s
        #expect(abs(HotspotMotionPredictor.shortestSignedAngleDegrees(from: 359.0, to: 1.0) - 2.0) < 1e-6)
        #expect(abs(HotspotMotionPredictor.shortestSignedAngleDegrees(from: 1.0, to: 359.0) + 2.0) < 1e-6)

        // 3. 持續彎道 CTRV 圓弧與動態上限（20°/s -> 上限 0.35s）
        let pTurn1 = HotspotGPSPayload(
            type: "gps", lat: 25.0, lon: 121.5, accuracy: 5.0,
            speed: 15.0, course: 350.0, speedAccuracy: 0.5, courseAccuracy: 5.0,
            timestamp: 2.0, ageMs: 50, seq: 2, sessionID: "s2", stale: false, powerMode: nil
        )
        _ = predictor.predict(
            from: base, payload: pTurn1, ageSeconds: 0.05,
            measuredPipelineDelaySeconds: 0.60, sampleMonotonicTime: 20.0, enabled: true
        )

        let pTurn2 = HotspotGPSPayload(
            type: "gps", lat: 25.0001, lon: 121.5, accuracy: 5.0,
            speed: 15.0, course: 10.0, speedAccuracy: 0.5, courseAccuracy: 5.0,
            timestamp: 3.0, ageMs: 50, seq: 3, sessionID: "s2", stale: false, powerMode: nil
        )
        let rTurn = predictor.predict(
            from: base, payload: pTurn2, ageSeconds: 0.05,
            measuredPipelineDelaySeconds: 0.60, sampleMonotonicTime: 21.0, enabled: true
        )
        #expect(rTurn.didCompensate)
        #expect(abs(rTurn.angularVelocityDegPerSec - 20.0) < 1e-6)
        #expect(abs(rTurn.lookaheadSeconds - 0.35) < 1e-6)

        // 4. 急煞（15 m/s -> 11 m/s over 1s = -4 m/s² < -2.0 m/s²）必須立刻停止預測
        let pBrake = HotspotGPSPayload(
            type: "gps", lat: 25.0002, lon: 121.5, accuracy: 5.0,
            speed: 11.0, course: 15.0, speedAccuracy: 0.5, courseAccuracy: 5.0,
            timestamp: 4.0, ageMs: 50, seq: 4, sessionID: "s2", stale: false, powerMode: nil
        )
        let rBrake = predictor.predict(
            from: base, payload: pBrake, ageSeconds: 0.05,
            measuredPipelineDelaySeconds: 0.60, sampleMonotonicTime: 22.0, enabled: true
        )
        #expect(!rBrake.didCompensate)
    }

    // MARK: - V1.1 回歸測試 1：斷線超過 6 秒且完全收不到資料並送入重連時，不得維持 .synced

    @Test func disconnectWithSilentFeedOver6SecondsLeavesSyncedState() {
        var fakeUptime: TimeInterval = 5_000.0
        let engine = HotspotGPSEngine(
            stateQueue: DispatchQueue(label: "test.state.disconnect"),
            uptimeProvider: { fakeUptime },
            writer: { _, completion in completion(0) }
        )
        engine.leadCompensationEnabled = false
        engine.beginFollow(transportLabel: "測試傳輸")

        let fix = HotspotGPSPayload(
            type: "gps", lat: 25.033964, lon: 121.564468, accuracy: 4.0,
            speed: 10.0, course: 90.0, speedAccuracy: 0.5, courseAccuracy: 3.0,
            timestamp: 100.0, ageMs: 50, seq: 1, sessionID: "sess-dc", stale: false, powerMode: nil
        )
        engine.ingest(payload: fix, transportRttSeconds: 0.01)
        #expect(engine.currentState.isSyncedOK)

        // 完全收不到新資料超過 6 秒並送入重連狀態
        fakeUptime += 6.2
        engine.updateTransportState(
            connectingDetail: "熱點連線中斷，重新連線中…",
            transportLabel: "重連待機中",
            isConnectionLost: true
        )
        #expect(!engine.currentState.isSyncedOK)
        if case .interrupted = engine.currentState {
            // 符合預期
        } else {
            Issue.record("斷線超過 6 秒預期為 .interrupted，實際為 \(engine.currentState)")
        }

        // 若未呼叫 updateTransportState，單純看門狗 / evaluateFreshnessNow 也必須離開 .synced
        fakeUptime = 6_000.0
        engine.beginFollow(transportLabel: "測試傳輸")
        engine.ingest(payload: fix, transportRttSeconds: 0.01)
        #expect(engine.currentState.isSyncedOK)
        fakeUptime += 6.0
        _ = engine.evaluateFreshnessNow()
        #expect(!engine.currentState.isSyncedOK)
    }

    // MARK: - V1.1 回歸測試 2：已套用 A，B 寫入中，C 在待處理槽，最新回到 A 不得被略過而套用舊點 C

    @Test func latestWinsDoesNotDropReturnToPreviouslyAppliedCoordinate() {
        var fakeUptime: TimeInterval = 7_000.0
        var appliedCoords: [CLLocationCoordinate2D] = []
        var inflightCompletions: [@Sendable (Int32) -> Void] = []

        let engine = HotspotGPSEngine(
            stateQueue: DispatchQueue(label: "test.state.returnA"),
            uptimeProvider: { fakeUptime },
            writer: { coord, completion in
                appliedCoords.append(coord)
                if appliedCoords.count == 1 {
                    completion(0) // A 立即套用成功
                } else {
                    inflightCompletions.append(completion) // B 之後暫存回呼模擬忙碌
                }
            }
        )
        engine.leadCompensationEnabled = false
        engine.beginFollow(transportLabel: "測試傳輸")

        let coordA = HotspotGPSPayload(
            type: "gps", lat: 25.030000, lon: 121.560000, accuracy: 4.0,
            speed: 0.0, course: -1.0, speedAccuracy: 0.5, courseAccuracy: -1.0,
            timestamp: 1.0, ageMs: 20, seq: 1, sessionID: "sess-retA", stale: false, powerMode: nil
        )
        let coordB = HotspotGPSPayload(
            type: "gps", lat: 25.031000, lon: 121.561000, accuracy: 4.0,
            speed: 5.0, course: 45.0, speedAccuracy: 0.5, courseAccuracy: 4.0,
            timestamp: 1.3, ageMs: 20, seq: 2, sessionID: "sess-retA", stale: false, powerMode: nil
        )
        let coordC = HotspotGPSPayload(
            type: "gps", lat: 25.032000, lon: 121.562000, accuracy: 4.0,
            speed: 5.0, course: 45.0, speedAccuracy: 0.5, courseAccuracy: 4.0,
            timestamp: 1.6, ageMs: 20, seq: 3, sessionID: "sess-retA", stale: false, powerMode: nil
        )
        let coordABack = HotspotGPSPayload(
            type: "gps", lat: 25.030000, lon: 121.560000, accuracy: 4.0,
            speed: 0.0, course: -1.0, speedAccuracy: 0.5, courseAccuracy: -1.0,
            timestamp: 1.9, ageMs: 20, seq: 4, sessionID: "sess-retA", stale: false, powerMode: nil
        )

        engine.ingest(payload: coordA)       // A 套用成功
        fakeUptime += 0.3
        engine.ingest(payload: coordB)       // B 開始寫入（忙碌中）
        fakeUptime += 0.3
        engine.ingest(payload: coordC)       // C 進入待處理槽
        fakeUptime += 0.3
        engine.ingest(payload: coordABack)   // 最新點又回到 A！必須覆蓋待處理槽的 C

        #expect(appliedCoords.count == 2)
        #expect(inflightCompletions.count == 1)

        // B 寫入完成 -> 下一筆真正送出與套用的必須是最新的 A，而非過時的 C
        fakeUptime += 0.1
        inflightCompletions[0](0)
        #expect(appliedCoords.count == 3)
        #expect(abs(appliedCoords[2].latitude - 25.030000) < 1e-6)
        #expect(abs(appliedCoords[2].longitude - 121.560000) < 1e-6)
        inflightCompletions[1](0)
    }

    // MARK: - V1.1 回歸測試 3：停止後立即重啟，舊工作階段遲到回呼不可清掉新工作階段待處理資料

    @Test func lateCallbackFromStoppedSessionCannotClearRestartedPendingCoordinate() {
        var fakeUptime: TimeInterval = 8_000.0
        var appliedCoords: [CLLocationCoordinate2D] = []
        var completions: [@Sendable (Int32) -> Void] = []

        let engine = HotspotGPSEngine(
            stateQueue: DispatchQueue(label: "test.state.restart"),
            uptimeProvider: { fakeUptime },
            writer: { coord, completion in
                appliedCoords.append(coord)
                completions.append(completion)
            }
        )
        engine.leadCompensationEnabled = false

        // 第一個工作階段：送入舊點 1，卡在 writer（completions[0] 未返回）
        engine.beginFollow(transportLabel: "Session 1")
        let old1 = HotspotGPSPayload(
            type: "gps", lat: 25.010000, lon: 121.510000, accuracy: 4.0,
            speed: 5.0, course: 0.0, speedAccuracy: 0.5, courseAccuracy: 3.0,
            timestamp: 1.0, ageMs: 20, seq: 1, sessionID: "s-old", stale: false, powerMode: nil
        )
        engine.ingest(payload: old1)
        #expect(completions.count == 1)

        // 停止後立即重啟新工作階段
        engine.stopFollow()
        fakeUptime += 0.1
        engine.beginFollow(transportLabel: "Session 2")

        // 新工作階段送入兩筆資料（new1 寫入中，new2 進入待處理槽）
        let new1 = HotspotGPSPayload(
            type: "gps", lat: 25.020000, lon: 121.520000, accuracy: 4.0,
            speed: 5.0, course: 0.0, speedAccuracy: 0.5, courseAccuracy: 3.0,
            timestamp: 2.0, ageMs: 20, seq: 1, sessionID: "s-new", stale: false, powerMode: nil
        )
        let new2 = HotspotGPSPayload(
            type: "gps", lat: 25.025000, lon: 121.525000, accuracy: 4.0,
            speed: 5.0, course: 0.0, speedAccuracy: 0.5, courseAccuracy: 3.0,
            timestamp: 2.3, ageMs: 20, seq: 2, sessionID: "s-new", stale: false, powerMode: nil
        )
        engine.ingest(payload: new1)
        fakeUptime += 0.2
        engine.ingest(payload: new2)
        #expect(completions.count == 2) // 0: old1, 1: new1

        // 此時舊工作階段的回呼遲到返回！不得影響新工作階段的 new2
        completions[0](0)
        #expect(completions.count == 2)

        // 當新工作階段的 new1 返回後，new2 必須順利從待處理槽被取出並套用
        fakeUptime += 0.2
        completions[1](0)
        #expect(appliedCoords.count == 3)
        #expect(abs(appliedCoords[2].latitude - 25.025000) < 1e-6)
        completions[2](0)
        #expect(engine.currentState.isSyncedOK)
    }

    // MARK: - V1.1 回歸測試 4：同工作階段斷線 1 秒進入 .connecting 後，舊寫入回呼成功不得跳回 .synced

    @Test func lateWriteCompletionAfterDisconnectDoesNotRevertConnectingToSynced() {
        var fakeUptime: TimeInterval = 9_000.0
        var completionSlot: (@Sendable (Int32) -> Void)?
        let engine = HotspotGPSEngine(
            stateQueue: DispatchQueue(label: "test.state.lateAfterDisconnect"),
            uptimeProvider: { fakeUptime },
            writer: { _, completion in completionSlot = completion }
        )
        engine.leadCompensationEnabled = false
        engine.beginFollow(transportLabel: "測試傳輸")

        let fix = HotspotGPSPayload(
            type: "gps", lat: 25.033964, lon: 121.564468, accuracy: 4.0,
            speed: 10.0, course: 90.0, speedAccuracy: 0.5, courseAccuracy: 3.0,
            timestamp: 10.0, ageMs: 20, seq: 1, sessionID: "sess-late-dc", stale: false, powerMode: nil
        )
        engine.ingest(payload: fix, transportRttSeconds: 0.01)
        #expect(completionSlot != nil)

        // 1 秒後連線中斷並送入重連狀態
        fakeUptime += 1.0
        engine.updateTransportState(
            connectingDetail: "連線中斷，重連中…",
            transportLabel: "重連待機中",
            isConnectionLost: true
        )
        if case .connecting = engine.currentState {
            // 符合預期
        } else {
            Issue.record("斷線 1 秒後應為 .connecting，實際為 \(engine.currentState)")
        }

        // 斷線前的舊寫入於 1.1 秒才回報成功 -> 應保留診斷紀錄，但絕不可覆蓋回 .synced
        fakeUptime += 0.1
        completionSlot?(0)
        #expect(engine.currentDiagnostics.lastSuccessAt != nil)
        #expect(!engine.currentState.isSyncedOK)
        if case .connecting = engine.currentState {
            // 符合預期
        } else {
            Issue.record("舊寫入完成後仍應保持 .connecting，實際為 \(engine.currentState)")
        }
    }

    // MARK: - V1.1 回歸測試 5：靜默超 6 秒進入 .interrupted 後，舊寫入回呼成功不得退回 .signalDegraded

    @Test func lateWriteCompletionAfter6sSilenceDoesNotRegressInterruptedToSignalDegraded() {
        var fakeUptime: TimeInterval = 10_000.0
        var completionSlot: (@Sendable (Int32) -> Void)?
        let engine = HotspotGPSEngine(
            stateQueue: DispatchQueue(label: "test.state.lateAfterSilence"),
            uptimeProvider: { fakeUptime },
            writer: { _, completion in completionSlot = completion }
        )
        engine.leadCompensationEnabled = false
        engine.beginFollow(transportLabel: "測試傳輸")

        let fix = HotspotGPSPayload(
            type: "gps", lat: 25.033964, lon: 121.564468, accuracy: 4.0,
            speed: 10.0, course: 90.0, speedAccuracy: 0.5, courseAccuracy: 3.0,
            timestamp: 20.0, ageMs: 20, seq: 1, sessionID: "sess-late-sil", stale: false, powerMode: nil
        )
        engine.ingest(payload: fix, transportRttSeconds: 0.01)
        #expect(completionSlot != nil)

        // 靜默超過 6 秒，看門狗將狀態切為 .interrupted
        fakeUptime += 6.2
        _ = engine.evaluateFreshnessNow()
        if case .interrupted = engine.currentState {
            // 符合預期
        } else {
            Issue.record("靜默超過 6 秒後應為 .interrupted，實際為 \(engine.currentState)")
        }

        // 此時滯留超過 6 秒的寫入才完成 -> 診斷可記錄完成，但狀態絕不可退回 .signalDegraded
        fakeUptime += 0.1
        completionSlot?(0)
        #expect(engine.currentDiagnostics.lastSuccessAt != nil)
        #expect(!engine.currentState.isSyncedOK)
        if case .interrupted = engine.currentState {
            // 符合預期
        } else {
            Issue.record("舊寫入完成後仍應維持 .interrupted，實際為 \(engine.currentState)")
        }
    }

    // MARK: - V1.1 回歸測試 6：重連後新定位已收到但在排隊，斷線前舊寫入先完成不得提前跳成 .synced

    @Test func latePreDisconnectWriteDoesNotMarkSyncedWhileReconnectedFixIsQueued() {
        var fakeUptime: TimeInterval = 11_000.0
        var appliedCoords: [CLLocationCoordinate2D] = []
        var completions: [@Sendable (Int32) -> Void] = []

        let engine = HotspotGPSEngine(
            stateQueue: DispatchQueue(label: "test.state.reconnectQueue"),
            uptimeProvider: { fakeUptime },
            writer: { coord, completion in
                appliedCoords.append(coord)
                completions.append(completion)
            }
        )
        engine.leadCompensationEnabled = false
        engine.beginFollow(transportLabel: "測試傳輸")

        // 斷線前送入舊定位 A（w0 尚未完成）
        let oldA = HotspotGPSPayload(
            type: "gps", lat: 25.030000, lon: 121.560000, accuracy: 4.0,
            speed: 10.0, course: 90.0, speedAccuracy: 0.5, courseAccuracy: 3.0,
            timestamp: 1.0, ageMs: 20, seq: 1, sessionID: "sess-rc", stale: false, powerMode: nil
        )
        engine.ingest(payload: oldA, transportRttSeconds: 0.01)
        #expect(completions.count == 1)

        // 斷線 1 秒 -> 進入 .connecting
        fakeUptime += 1.0
        engine.updateTransportState(
            connectingDetail: "連線中斷，重連中…",
            transportLabel: "重連待機中",
            isConnectionLost: true
        )

        // 重連後收到新定位 B，但因為 A 還在寫入中，B 進入待處理槽，畫面切為 .receivedPendingApply
        fakeUptime += 0.5
        let newB = HotspotGPSPayload(
            type: "gps", lat: 25.032000, lon: 121.562000, accuracy: 4.0,
            speed: 10.0, course: 90.0, speedAccuracy: 0.5, courseAccuracy: 3.0,
            timestamp: 2.5, ageMs: 20, seq: 2, sessionID: "sess-rc", stale: false, powerMode: nil
        )
        engine.ingest(payload: newB, transportRttSeconds: 0.01)
        if case .receivedPendingApply = engine.currentState {
            // 符合預期
        } else {
            Issue.record("重連收到 B 但仍在排隊時應為 .receivedPendingApply，實際為 \(engine.currentState)")
        }

        // 斷線前的舊寫入 A 完成 -> 必須記錄 A 的診斷並立即派發 B，但畫面必須留在 .receivedPendingApply，不可提前跳成 .synced！
        fakeUptime += 0.1
        completions[0](0)
        #expect(engine.currentDiagnostics.lastSuccessAt != nil)
        #expect(completions.count == 2)
        #expect(!engine.currentState.isSyncedOK)
        if case .receivedPendingApply = engine.currentState {
            // 符合預期
        } else {
            Issue.record("舊寫入 A 完成而 B 尚未完成前應維持 .receivedPendingApply，實際為 \(engine.currentState)")
        }

        // 直到新定位 B 自己的寫入回呼成功後，才進入 .synced 且最後套用為 B
        fakeUptime += 0.1
        completions[1](0)
        #expect(engine.currentState.isSyncedOK)
        #expect(appliedCoords.count == 2)
        #expect(abs(appliedCoords[1].latitude - 25.032000) < 1e-6)
    }
}
