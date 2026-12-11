import Foundation
import Synchronization
import XCTest
@testable import MXSwipe

final class SessionTests: XCTestCase {
    func testStopRestoresThumbWheelUndivertedEvenIfAlreadyDivertedAtConnect() async throws {
        let fake = FakeMXMaster4Transport(initialThumbStatus: [1, 1])
        let session = MXMasterSession(hidppInterfaces: { [fake] })

        let mouse = try await session.start { _ in }
        XCTAssertEqual(mouse.name, "MX Master 4")
        XCTAssertEqual(mouse.batteryPercent, 85)

        fake.clearSentRequests()
        await session.stop()

        let thumbRestores = fake.sentPackets.filter { $0.featureIndex == FakeMXMaster4Transport.thumbWheelIndex && $0.function == 2 }
        XCTAssertEqual(thumbRestores.count, 1)
        XCTAssertEqual(Array(thumbRestores[0].parameters.prefix(2)), [0, 1])

        let panelRestores = fake.sentPackets.filter { $0.featureIndex == FakeMXMaster4Transport.controlsIndex && $0.function == 3 }
        XCTAssertEqual(panelRestores.count, 1)
        XCTAssertEqual(panelRestores[0].parameters[2], SensePanel.restoreDefault)
    }

    func testSleepDuringRecoveryCancelsPendingRecoveryWithoutFailing() async throws {
        let fake = FakeMXMaster4Transport()
        let events = Mutex<[String]>([])
        let woke = expectation(description: "mouse woke and recovered")
        let session = MXMasterSession(hidppInterfaces: { [fake] })

        _ = try await session.start { event in
            switch event {
            case .asleep: events.withLock { $0.append("asleep") }
            case .awake:
                events.withLock { $0.append("awake") }
                woke.fulfill()
            case .recoveryFailed: events.withLock { $0.append("recoveryFailed") }
            case .battery, .connectionLost, .receiverRemoved: break
            }
        }

        // Link wakes, then drops again before the 0.15 s recovery delay fires.
        fake.clearSentRequests()
        fake.dropReplies = true
        fake.deliverLinkNotification(established: true)
        fake.deliverLinkNotification(established: false)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(fake.sentPackets.isEmpty)
        XCTAssertEqual(events.withLock { $0 }, ["asleep"])

        // A real wake later must still recover cleanly.
        fake.dropReplies = false
        fake.deliverLinkNotification(established: true)
        await fulfillment(of: [woke], timeout: 2)
        XCTAssertEqual(events.withLock { $0 }, ["asleep", "awake"])

        await session.stop()
    }

    func testSystemWakeReappliesVolatileConfigUsingCachedIndices() async throws {
        let fake = FakeMXMaster4Transport()
        let woke = expectation(description: "system wake recovered")
        let session = MXMasterSession(hidppInterfaces: { [fake] })

        _ = try await session.start { event in
            if case .awake = event { woke.fulfill() }
        }

        fake.clearSentRequests()
        session.recoverAfterSystemWake()
        await fulfillment(of: [woke], timeout: 2)

        // Recovery must reuse cached feature indices rather than querying IRoot (feature 0).
        XCTAssertTrue(fake.sentPackets.filter { $0.featureIndex == 0 }.isEmpty)
        XCTAssertEqual(fake.sentPackets.filter { $0.featureIndex == FakeMXMaster4Transport.hapticIndex && $0.function == 2 }.count, 1)
        XCTAssertEqual(fake.sentPackets.filter { $0.featureIndex == FakeMXMaster4Transport.controlsIndex && $0.function == 3 }.count, 1)
        XCTAssertEqual(fake.sentPackets.filter { $0.featureIndex == FakeMXMaster4Transport.thumbWheelIndex && $0.function == 2 }.count, 1)

        await session.stop()
    }

    func testSystemWakeTreatsUnresponsiveMouseAsAsleepNotFailed() async throws {
        let fake = FakeMXMaster4Transport()
        let asleep = expectation(description: "unresponsive mouse marked asleep")
        let failed = Mutex(false)
        let session = MXMasterSession(hidppInterfaces: { [fake] })

        _ = try await session.start { event in
            switch event {
            case .asleep: asleep.fulfill()
            case .recoveryFailed: failed.withLock { $0 = true }
            default: break
            }
        }

        // Mouse dozed off while USB was suspended: system wake recovery fails once and marks it asleep.
        fake.dropReplies = true
        session.recoverAfterSystemWake()
        await fulfillment(of: [asleep], timeout: 5)
        XCTAssertFalse(failed.withLock { $0 })

        // Subsequent system wake while already asleep is a no-op and sends no HID++ traffic.
        fake.clearSentRequests()
        session.recoverAfterSystemWake()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(fake.sentPackets.isEmpty)

        await session.stop()
    }

    func testBatteryAndAsleepDoNotClearRecoveryFailure() {
        let failed = AppDelegate.Status.failed("It woke but didn’t accept its configuration.", retrying: false)
        XCTAssertEqual(failed.applying(.battery(84), mouseName: "MX Master 4"), failed)
        XCTAssertEqual(failed.applying(.asleep, mouseName: "MX Master 4"), failed)

        let recovered = failed.applying(.awake, mouseName: "MX Master 4")
        XCTAssertEqual(recovered, .connected(name: "MX Master 4", battery: nil, asleep: false))
        XCTAssertEqual(
            recovered.applying(.battery(84), mouseName: "MX Master 4"),
            .connected(name: "MX Master 4", battery: 84, asleep: false)
        )

        let asleep = AppDelegate.Status.connected(name: "MX Master 4", battery: nil, asleep: true)
        XCTAssertEqual(asleep.applying(.battery(84), mouseName: "MX Master 4"), asleep)
        XCTAssertEqual(
            asleep.applying(.awake, mouseName: "MX Master 4"),
            .connected(name: "MX Master 4", battery: nil, asleep: false)
        )

        XCTAssertEqual(AppDelegate.Status.off.applying(.awake, mouseName: "MX Master 4"), .off)
        XCTAssertEqual(AppDelegate.Status.connecting.applying(.awake, mouseName: "MX Master 4"), .connecting)
        XCTAssertEqual(
            AppDelegate.Status.needsAccessibility.applying(.awake, mouseName: "MX Master 4"),
            .needsAccessibility
        )
    }

    func testLateControlInfoReplyDoesNotClobberNextControl() async throws {
        let fake = FakeMXMaster4Transport(twoControls: true, lateControlIndex: 0)
        let session = MXMasterSession(hidppInterfaces: { [fake] })

        let mouse = try await session.start { _ in }
        XCTAssertTrue(mouse.panelDiverted)

        let controlQueries = fake.sentPackets.filter {
            $0.featureIndex == FakeMXMaster4Transport.controlsIndex && $0.function == 1
        }
        // Index 0 times out, is retried once, then index 1 answers with the Sense Panel.
        XCTAssertEqual(controlQueries.count, 3)
        XCTAssertNotEqual(controlQueries[0].softwareID, controlQueries[1].softwareID)
        XCTAssertNotEqual(controlQueries[1].softwareID, controlQueries[2].softwareID)

        // Feature requests rotate sequentially through softwareIDRange and wrap cleanly.
        let featureRequests = fake.sentPackets.filter { $0.reportID == HIDPPPacket.longReportID }
        XCTAssertGreaterThan(featureRequests.count, HIDPPPacket.softwareIDRange.count)
        let ids = Array(HIDPPPacket.softwareIDRange)
        for (index, packet) in featureRequests.enumerated() {
            XCTAssertEqual(packet.softwareID, ids[index % ids.count])
        }

        await session.stop()
    }

    func testLatePanelControlInfoReplyIsRetriedAndFound() async throws {
        let fake = FakeMXMaster4Transport(twoControls: true, lateControlIndex: 1)
        let session = MXMasterSession(hidppInterfaces: { [fake] })

        let mouse = try await session.start { _ in }
        XCTAssertTrue(mouse.panelDiverted)

        let panelQueries = fake.sentPackets.filter {
            $0.featureIndex == FakeMXMaster4Transport.controlsIndex && $0.function == 1 && $0.parameters.first == 1
        }
        XCTAssertEqual(panelQueries.count, 2)
        XCTAssertNotEqual(panelQueries[0].softwareID, panelQueries[1].softwareID)

        await session.stop()
    }

    func testUnopenableInterfaceDoesNotMaskNoMouseWhenAnotherOpens() async throws {
        let unopenable = FakeMXMaster4Transport(productID: 0xB034, transport: "Bluetooth Low Energy", failOpen: true)
        let sleepingReceiver = FakeMXMaster4Transport(respondToEmptyBoltSlotsWithError: true)
        sleepingReceiver.dropReplies = true

        let session = MXMasterSession(hidppInterfaces: { [unopenable, sleepingReceiver] })
        do {
            _ = try await session.start { _ in }
            XCTFail("expected connect to fail while mouse is asleep")
        } catch let error as SessionError {
            guard case .noMouse = error else { return XCTFail("expected .noMouse, got \(error)") }
        }

        // Empty slots 2..6 returned 0x8F errors matched against rotated software IDs.
        XCTAssertEqual(sleepingReceiver.sentPackets.map(\.deviceIndex), [1, 2, 3, 4, 5, 6])

        let allBlocked = MXMasterSession(hidppInterfaces: { [unopenable] })
        do {
            _ = try await allBlocked.start { _ in }
            XCTFail("expected connect to fail when no interface can open")
        } catch let error as SessionError {
            guard case .unableToOpen = error else { return XCTFail("expected .unableToOpen, got \(error)") }
        }
    }

    func testDirectMouseSystemWakeRecoversOnRetryInsteadOfMarkingAsleep() async throws {
        let fake = FakeMXMaster4Transport(productID: 0xB034, transport: "Bluetooth Low Energy")
        let woke = expectation(description: "direct mouse recovered on retry")
        let sawAsleep = Mutex(false)
        let session = MXMasterSession(hidppInterfaces: { [fake] })

        _ = try await session.start { event in
            switch event {
            case .awake: woke.fulfill()
            case .asleep: sawAsleep.withLock { $0 = true }
            default: break
            }
        }

        // Deterministically drop the first wake attempt's haptic request so recovery must succeed on retry.
        fake.clearSentRequests()
        fake.dropNextHapticRequests = 1
        session.recoverAfterSystemWake()

        await fulfillment(of: [woke], timeout: 5)
        XCTAssertFalse(sawAsleep.withLock { $0 })
        XCTAssertEqual(
            fake.sentPackets.filter { $0.featureIndex == FakeMXMaster4Transport.hapticIndex && $0.function == 2 }.count,
            2
        )

        await session.stop()
    }

    func testDirectMouseSystemWakeFailureStopsAndEmitsConnectionLost() async throws {
        let fake = FakeMXMaster4Transport(productID: 0xB034, transport: "Bluetooth Low Energy")
        let lost = expectation(description: "direct mouse emitted connectionLost")
        let events = Mutex<[String]>([])
        let session = MXMasterSession(hidppInterfaces: { [fake] })

        _ = try await session.start { event in
            switch event {
            case .asleep: events.withLock { $0.append("asleep") }
            case .awake: events.withLock { $0.append("awake") }
            case .recoveryFailed: events.withLock { $0.append("recoveryFailed") }
            case .connectionLost:
                events.withLock { $0.append("connectionLost") }
                lost.fulfill()
            case .battery, .receiverRemoved: break
            }
        }

        fake.clearSentRequests()
        fake.dropReplies = true
        session.recoverAfterSystemWake()
        await fulfillment(of: [lost], timeout: 10)

        XCTAssertEqual(events.withLock { $0 }, ["connectionLost"])
        XCTAssertTrue(fake.isClosed)
        // Three wake attempts on the unresponsive mouse; no redundant restore timeouts in stopOnQueue.
        XCTAssertEqual(fake.sentPackets.count, 3)
    }
}

private final class FakeMXMaster4Transport: HIDTransport, @unchecked Sendable {
    static let deviceIndex: UInt8 = 1
    static let deviceNameIndex: UInt8 = 2
    static let batteryIndex: UInt8 = 3
    static let controlsIndex: UInt8 = 4
    static let hapticIndex: UInt8 = 5
    static let thumbWheelIndex: UInt8 = 6

    let productID: Int
    let usagePage = 0xFF00
    let usage = 1
    let transport: String
    private let failOpen: Bool
    private let twoControls: Bool
    private let lateControlIndex: UInt8?
    private let respondToEmptyBoltSlotsWithError: Bool
    private var isReceiver: Bool { productID == Receiver.boltProductID }
    private var mouseIndex: UInt8 { isReceiver ? Self.deviceIndex : 0xFF }

    private let hidQueue = DispatchQueue(label: "FakeMXMaster4Transport")
    private let state = Mutex<(
        onReport: (@Sendable (UnsafeBufferPointer<UInt8>) -> Void)?,
        sent: [HIDPPPacket],
        thumbStatus: [UInt8],
        receiverFlags: [UInt8],
        dropReplies: Bool,
        dropNextHapticRequests: Int,
        heldReply: [UInt8]?,
        didDelayControl: Bool,
        closed: Bool
    )>((nil, [], [0, 0], [0, 0, 0], false, 0, nil, false, false))

    init(
        productID: Int = Receiver.boltProductID,
        transport: String = "USB",
        initialThumbStatus: [UInt8] = [0, 0],
        failOpen: Bool = false,
        twoControls: Bool = false,
        lateControlIndex: UInt8? = nil,
        respondToEmptyBoltSlotsWithError: Bool = false
    ) {
        self.productID = productID
        self.transport = transport
        self.failOpen = failOpen
        self.twoControls = twoControls || lateControlIndex != nil
        self.lateControlIndex = lateControlIndex
        self.respondToEmptyBoltSlotsWithError = respondToEmptyBoltSlotsWithError
        state.withLock { $0.thumbStatus = initialThumbStatus }
    }

    var dropReplies: Bool {
        get { state.withLock { $0.dropReplies } }
        set { state.withLock { $0.dropReplies = newValue } }
    }

    var dropNextHapticRequests: Int {
        get { state.withLock { $0.dropNextHapticRequests } }
        set { state.withLock { $0.dropNextHapticRequests = newValue } }
    }

    var sentPackets: [HIDPPPacket] { state.withLock { $0.sent } }
    var isClosed: Bool { state.withLock { $0.closed } }

    func clearSentRequests() { state.withLock { $0.sent.removeAll() } }

    func open(onReport: @escaping @Sendable (UnsafeBufferPointer<UInt8>) -> Void,
              onRemoval: @escaping @Sendable () -> Void) throws {
        if failOpen { throw HIDError(operation: "IOHIDDeviceOpen", result: Int32(bitPattern: 0xE00002C5)) }
        state.withLock {
            $0.onReport = onReport
            $0.closed = false
        }
    }

    func close() {
        state.withLock {
            $0.onReport = nil
            $0.closed = true
        }
    }

    func deliverLinkNotification(established: Bool) {
        let info: UInt8 = established ? 0x21 : 0x61
        deliver([HIDPPPacket.shortReportID, mouseIndex, 0x41, 0x04, info, 0x00, 0x00])
    }

    func send(_ report: Data) throws {
        guard let packet = HIDPPPacket.parse(report) else { return }
        let replies = state.withLock { s -> [[UInt8]] in
            s.sent.append(packet)
            if isReceiver, respondToEmptyBoltSlotsWithError,
               packet.deviceIndex != Receiver.index, packet.deviceIndex != mouseIndex {
                return [[HIDPPPacket.shortReportID, packet.deviceIndex, 0x8F, packet.featureIndex,
                         packet.function << 4 | packet.softwareID, 0x09, 0x00]]
            }
            guard !s.dropReplies else { return [] }
            if packet.featureIndex == Self.hapticIndex, packet.function == 2, s.dropNextHapticRequests > 0 {
                s.dropNextHapticRequests -= 1
                return []
            }
            guard let reply = makeReply(for: packet, state: &s) else { return [] }
            if let lateControlIndex, packet.featureIndex == Self.controlsIndex, packet.function == 1 {
                if !s.didDelayControl, packet.parameters.first == lateControlIndex {
                    s.didDelayControl = true
                    s.heldReply = reply
                    return []
                }
                if let held = s.heldReply {
                    s.heldReply = nil
                    return [held, reply]
                }
            }
            return [reply]
        }
        for (i, reply) in replies.enumerated() {
            deliver(reply, after: Double(i) * 0.03)
        }
    }

    private func deliver(_ bytes: [UInt8], after delay: Double = 0) {
        let work: @Sendable () -> Void = { [self] in
            guard let onReport = state.withLock({ $0.onReport }) else { return }
            bytes.withUnsafeBufferPointer(onReport)
        }
        if delay > 0 {
            hidQueue.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            hidQueue.async(execute: work)
        }
    }

    private func makeReply(
        for packet: HIDPPPacket,
        state s: inout (
            onReport: (@Sendable (UnsafeBufferPointer<UInt8>) -> Void)?,
            sent: [HIDPPPacket],
            thumbStatus: [UInt8],
            receiverFlags: [UInt8],
            dropReplies: Bool,
            dropNextHapticRequests: Int,
            heldReply: [UInt8]?,
            didDelayControl: Bool,
            closed: Bool
        )
    ) -> [UInt8]? {
        if isReceiver, packet.deviceIndex == Receiver.index {
            let address = packet.function << 4 | packet.softwareID
            if packet.featureIndex == Receiver.writeShortRegister {
                s.receiverFlags = Array(packet.parameters.prefix(3))
            }
            return [HIDPPPacket.shortReportID, Receiver.index, packet.featureIndex, address] + s.receiverFlags
        }
        guard packet.deviceIndex == mouseIndex else { return nil }

        let nameBytes = Array("MX Master 4".utf8)
        let params: [UInt8]
        switch (packet.featureIndex, packet.function) {
        case (0, 0):
            let id = unsigned16(packet.parameters[0], packet.parameters[1])
            let index: UInt8 = switch id {
            case FeatureID.deviceName: Self.deviceNameIndex
            case FeatureID.unifiedBattery: Self.batteryIndex
            case FeatureID.reprogrammableControls: Self.controlsIndex
            case FeatureID.haptic: Self.hapticIndex
            case FeatureID.thumbWheel: Self.thumbWheelIndex
            default: 0
            }
            params = [index]
        case (Self.deviceNameIndex, 0):
            params = [UInt8(nameBytes.count)]
        case (Self.deviceNameIndex, 1):
            let offset = Int(packet.parameters[0])
            params = Array(nameBytes.dropFirst(offset).prefix(16))
        case (Self.controlsIndex, 0):
            params = [twoControls ? 2 : 1]
        case (Self.controlsIndex, 1):
            let isPanel = !twoControls || packet.parameters[0] == 1
            let cid: UInt16 = isPanel ? SensePanel.controlID : 0x0052
            params = cid.bigEndianBytes + [0, 0, 0x20, 0, 0, 0, 0]
        case (Self.controlsIndex, 3), (Self.hapticIndex, 2):
            params = packet.parameters
        case (Self.batteryIndex, 0):
            params = [0x00, 0x02]
        case (Self.batteryIndex, 1):
            params = [85, 0x02, 0x00, 0x01]
        case (Self.thumbWheelIndex, 0):
            params = [0, 0, 0, 120, 1, 0, 0, 0]
        case (Self.thumbWheelIndex, 1):
            params = s.thumbStatus
        case (Self.thumbWheelIndex, 2):
            s.thumbStatus = Array(packet.parameters.prefix(2))
            params = s.thumbStatus
        default:
            return nil
        }

        var bytes = [UInt8](repeating: 0, count: HIDPPPacket.longReportLength)
        bytes[0] = HIDPPPacket.longReportID
        bytes[1] = packet.deviceIndex
        bytes[2] = packet.featureIndex
        bytes[3] = packet.function << 4 | packet.softwareID
        for (i, b) in params.prefix(16).enumerated() { bytes[i + 4] = b }
        return bytes
    }
}
