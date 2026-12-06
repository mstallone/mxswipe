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
            case .battery, .receiverRemoved: break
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
}

private final class FakeMXMaster4Transport: HIDTransport, @unchecked Sendable {
    static let deviceIndex: UInt8 = 1
    static let deviceNameIndex: UInt8 = 2
    static let batteryIndex: UInt8 = 3
    static let controlsIndex: UInt8 = 4
    static let hapticIndex: UInt8 = 5
    static let thumbWheelIndex: UInt8 = 6

    let productID = Receiver.boltProductID
    let usagePage = 0xFF00
    let usage = 1
    let transport = "USB"

    private let hidQueue = DispatchQueue(label: "FakeMXMaster4Transport")
    private let state = Mutex<(
        onReport: (@Sendable (UnsafeBufferPointer<UInt8>) -> Void)?,
        sent: [HIDPPPacket],
        thumbStatus: [UInt8],
        receiverFlags: [UInt8],
        dropReplies: Bool
    )>((nil, [], [0, 0], [0, 0, 0], false))

    init(initialThumbStatus: [UInt8] = [0, 0]) {
        state.withLock { $0.thumbStatus = initialThumbStatus }
    }

    var dropReplies: Bool {
        get { state.withLock { $0.dropReplies } }
        set { state.withLock { $0.dropReplies = newValue } }
    }

    var sentPackets: [HIDPPPacket] { state.withLock { $0.sent } }

    func clearSentRequests() { state.withLock { $0.sent.removeAll() } }

    func open(onReport: @escaping @Sendable (UnsafeBufferPointer<UInt8>) -> Void,
              onRemoval: @escaping @Sendable () -> Void) throws {
        state.withLock { $0.onReport = onReport }
    }

    func close() {
        state.withLock { $0.onReport = nil }
    }

    func deliverLinkNotification(established: Bool) {
        let info: UInt8 = established ? 0x21 : 0x61
        deliver([HIDPPPacket.shortReportID, Self.deviceIndex, 0x41, 0x04, info, 0x00, 0x00])
    }

    func send(_ report: Data) throws {
        guard let packet = HIDPPPacket.parse(report) else { return }
        let (drop, reply) = state.withLock { s -> (Bool, [UInt8]?) in
            s.sent.append(packet)
            guard !s.dropReplies else { return (true, nil) }
            return (false, makeReply(for: packet, state: &s))
        }
        if !drop, let reply { deliver(reply) }
    }

    private func deliver(_ bytes: [UInt8]) {
        hidQueue.async { [self] in
            guard let onReport = state.withLock({ $0.onReport }) else { return }
            bytes.withUnsafeBufferPointer(onReport)
        }
    }

    private func makeReply(
        for packet: HIDPPPacket,
        state s: inout (
            onReport: (@Sendable (UnsafeBufferPointer<UInt8>) -> Void)?,
            sent: [HIDPPPacket],
            thumbStatus: [UInt8],
            receiverFlags: [UInt8],
            dropReplies: Bool
        )
    ) -> [UInt8]? {
        if packet.deviceIndex == Receiver.index {
            let address = packet.function << 4 | packet.softwareID
            if packet.featureIndex == Receiver.writeShortRegister {
                s.receiverFlags = Array(packet.parameters.prefix(3))
            }
            return [HIDPPPacket.shortReportID, Receiver.index, packet.featureIndex, address] + s.receiverFlags
        }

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
            params = [1]
        case (Self.controlsIndex, 1):
            params = SensePanel.controlID.bigEndianBytes + [0, 0, 0x20, 0, 0, 0, 0]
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
