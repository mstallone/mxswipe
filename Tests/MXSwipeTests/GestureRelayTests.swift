import CoreGraphics
import Synchronization
import XCTest
@testable import MXSwipe

final class GestureRelayTests: XCTestCase {
    func testPeerDisconnectCancelsTheReceivedSwipe() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MXSWIPE_RUN_RELAY_PROBE"] == "1",
                          "The relay probe advertises a temporary Bonjour service.")
        let connected = DispatchSemaphore(value: 0)
        let moved = DispatchSemaphore(value: 0)
        let cancelled = DispatchSemaphore(value: 0)
        let received = Mutex<[PanelSample]>([])
        let wheelBegan = DispatchSemaphore(value: 0)
        let wheelCancelled = DispatchSemaphore(value: 0)
        let wheel = ThumbWheelScrollController(smoothingFrames: 1, pointerLocation: { CGPoint(x: 23, y: 45) },
                                              naturalScrolling: { false }) { event in
            if event.getIntegerValueField(.scrollWheelEventScrollPhase) == 1 {
                XCTAssertEqual(event.location, CGPoint(x: 23, y: 45))
                XCTAssertEqual(event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2), -20)
                wheelBegan.signal()
            }
            if event.getIntegerValueField(.scrollWheelEventScrollPhase) == 8 { wheelCancelled.signal() }
        }
        let receiver = GestureRelay(wheel: wheel) { sample in
            received.withLock { $0.append(sample) }
            if sample.kind == .motion { moved.signal() }
            if sample.kind == .cancel { cancelled.signal() }
        }
        let sender = GestureRelay(pointerIsRemote: { true }, receive: { _ in })
        defer {
            sender.stopSynchronously()
            receiver.stopSynchronously()
        }

        let code = UUID()
        receiver.configure(.init(role: .receiver, code: code)) { _ in }
        sender.configure(.init(role: .sender, code: code)) { if $0 == .connected { connected.signal() } }
        guard connected.wait(timeout: .now() + 15) == .success else { return XCTFail("Pairing timed out") }

        let destination = try XCTUnwrap(sender.remoteDestination())
        let press = PanelSample(.press, milliseconds: 10)
        let motion = PanelSample(.motion, dx: -40, milliseconds: 100)
        XCTAssertTrue(destination.supportsWheel)
        destination.sendWheel(.rotation(pixels: 20, state: .changed))
        XCTAssertEqual(wheelBegan.wait(timeout: .now() + 5), .success)
        destination.sendPanel(press)
        destination.sendPanel(motion)
        XCTAssertEqual(moved.wait(timeout: .now() + 5), .success)
        sender.stopSynchronously()
        XCTAssertEqual(cancelled.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(wheelCancelled.wait(timeout: .now() + 5), .success)
        let samples = received.withLock { $0 }
        XCTAssertEqual(samples.dropLast(), [press, motion])
        XCTAssertEqual(samples.last?.kind, .cancel)
    }

    func testWheelUsesOneDestinationPerReportAndCancelsAtTheBoundary() {
        let local = Mutex<[WheelSample]>([])
        let remote = Mutex<[WheelSample]>([])
        let router = ThumbWheelRouter { sample in local.withLock { $0.append(sample) } }
        let forward: ThumbWheelRouter.Output = { sample in remote.withLock { $0.append(sample) } }
        let turn = WheelSample.rotation(pixels: -7.5, state: .changed)
        router.consume(turn, remote: nil)
        router.consume(turn, remote: forward)
        router.consume(turn, remote: forward)
        router.finish(cancelled: false) // Missing release from the wheel.
        router.consume(turn, remote: nil)
        router.finish(cancelled: true)
        XCTAssertEqual(local.withLock { $0 }, [turn, .cancel, turn, .cancel])
        XCTAssertEqual(remote.withLock { $0 }, [turn, turn, .end, .cancel])
    }

    func testOfflineRemoteWheelNeverFallsBackLocallyOrReplaysOnReconnect() {
        let local = Mutex<[WheelSample]>([])
        let remote = Mutex<[WheelSample]>([])
        let router = ThumbWheelRouter { sample in local.withLock { $0.append(sample) } }
        let forward: ThumbWheelRouter.Output = { sample in remote.withLock { $0.append(sample) } }
        let turn = WheelSample.rotation(pixels: 5, state: .changed)
        router.consume(turn, remote: { _ in })
        router.consume(turn, remote: forward)
        router.consume(.end, remote: forward)
        router.consume(turn, remote: forward)
        XCTAssertTrue(local.withLock { $0 }.isEmpty)
        XCTAssertEqual(remote.withLock { $0 }, [turn])
    }

    func testWheelRecordsPreserveFractionalTravelAndRejectInvalidPixels() {
        for sample in [WheelSample.rotation(pixels: -0.75, state: .began), .end, .cancel] {
            XCTAssertEqual(sample.data.count, PanelSample.size)
            XCTAssertEqual(WheelSample(data: sample.data), sample)
            XCTAssertNil(PanelSample(data: sample.data))
        }
        XCTAssertNil(WheelSample(data: WheelSample.rotation(pixels: .nan, state: .changed).data))
        XCTAssertNil(WheelSample(data: WheelSample.rotation(pixels: .infinity, state: .changed).data))
        XCTAssertNil(WheelSample(data: PanelSample(.press).data))
    }

    func testOnlyTheOwnerOfAPressDrivesTheDock() {
        let phases = Mutex<[DockSwipeController.Swipe.Phase]>([])
        let taps = Mutex(0)
        let input = PanelInput(dock: DockSwipeController(
            post: { swipe in
                phases.withLock { $0.append(swipe.phase) }
                return true
            },
            postControlArrow: { _ in
                taps.withLock { $0 += 1 }
                return true
            }
        ))
        input.consume(PanelSample(.press, milliseconds: 50), from: .local)
        input.consume(PanelSample(.press, milliseconds: 8_000), from: .remote)
        input.consume(PanelSample(.motion, dx: 40, milliseconds: 8_100), from: .remote)
        input.consume(PanelSample(.cancel), from: .remote)
        input.consume(PanelSample(.motion, dx: -40, milliseconds: 150), from: .local)
        input.consume(PanelSample(.release, milliseconds: 160), from: .local)

        input.consume(PanelSample(.press, milliseconds: 9_000), from: .remote)
        input.consume(PanelSample(.release, milliseconds: 200), from: .local)
        input.consume(PanelSample(.motion, dx: 40, milliseconds: 9_100), from: .remote)
        input.consume(PanelSample(.cancel), from: .remote)
        input.consume(PanelSample(.press, milliseconds: 300), from: .local)
        input.consume(PanelSample(.release, milliseconds: 350), from: .local)
        input.flush()

        XCTAssertEqual(phases.withLock { $0 }, [.began, .ended, .began, .cancelled])
        XCTAssertEqual(taps.withLock { $0 }, 1)
    }

    func testRoutingStaysWithPressAcrossHandoffAndDisconnect() {
        let local = Mutex<[PanelSample.Kind]>([])
        let remote = Mutex<[PanelSample.Kind]>([])
        let remoteOutput: PanelRouter.Output = { sample in remote.withLock { $0.append(sample.kind) } }
        let router = PanelRouter { sample in local.withLock { $0.append(sample.kind) } }

        router.consume(PanelSample(.press))
        router.consume(PanelSample(.press), remote: remoteOutput)
        router.consume(PanelSample(.motion, dx: -80))
        router.consume(PanelSample(.release))

        router.consume(PanelSample(.press), remote: remoteOutput)
        router.consume(PanelSample(.press))
        router.consume(PanelSample(.cancel))
        router.consume(PanelSample(.press), remote: { _ in })
        router.consume(PanelSample(.press), remote: remoteOutput)
        router.consume(PanelSample(.release))
        router.consume(PanelSample(.release))

        XCTAssertEqual(local.withLock { $0 }, [.press, .motion, .release])
        XCTAssertEqual(remote.withLock { $0 }, [.press, .cancel])
    }

    func testHeldControlsAndRawMotionDecodeAtReportReceipt() throws {
        func sample(_ function: UInt8, _ bytes: [UInt8], softwareID: UInt8 = 0) -> PanelSample? {
            PanelSample(controlReport: HIDPPPacket(reportID: nil, deviceIndex: 1, featureIndex: 2,
                                                   function: function, softwareID: softwareID, parameters: bytes))
        }
        XCTAssertEqual(sample(0, [0, 1, 1, 0xA0])?.kind, .press)
        XCTAssertEqual(sample(0, [0, 0, 1, 0xA0])?.kind, .release)
        XCTAssertNil(sample(0, [1]))
        XCTAssertNil(sample(0, [1, 0xA0], softwareID: 10))
        XCTAssertNil(sample(1, [128, 0, 0]))
        XCTAssertNil(sample(1, [0, 0, 0, 0]))
        let motion = try XCTUnwrap(sample(1, [128, 0, 127, 255]))
        XCTAssertEqual(motion.kind, .motion)
        XCTAssertEqual(motion.dx, .min)
        XCTAssertEqual(motion.dy, .max)
    }

    func testFramesCarrySignedMotionAndOriginalTiming() {
        let sample = PanelSample(.motion, dx: .min, dy: .max, milliseconds: 0x0102030405060708)
        let bytes = Data([2, 128, 0, 127, 255, 1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(sample.data, bytes)
        XCTAssertEqual(PanelSample(data: bytes), sample)
        XCTAssertNil(PanelSample(data: bytes.dropLast()))
        XCTAssertNil(PanelSample(data: Data(repeating: 0, count: bytes.count)))
    }

    func testBufferedPressUsesTimeAtSource() {
        let recognizer = ContinuousGestureRecognizer(motionActivationDelay: 0.06, now: { 10 })
        recognizer.begin(at: 100)
        XCTAssertNil(recognizer.ingest(dx: -90, dy: 0, at: 100.01))
        XCTAssertEqual(recognizer.ingest(dx: -35, dy: 0, at: 100.08)?.delta, -35)
        XCTAssertTrue(recognizer.end(at: 100.10).didBeginSwipe)
        recognizer.begin(at: 200)
        XCTAssertFalse(recognizer.end(at: 201).isTap)
        recognizer.begin(at: 300)
        XCTAssertFalse(recognizer.end(at: 299).isTap)
    }
}
