import Foundation

/// A panel event with the sender's monotonic time at HID report receipt.
struct PanelSample: Equatable, Sendable {
    enum Kind: UInt8, Sendable { case press = 1, motion, release, cancel }

    let kind: Kind
    let dx: Int16
    let dy: Int16
    let milliseconds: UInt64

    init(_ kind: Kind, dx: Int16 = 0, dy: Int16 = 0,
         milliseconds: UInt64 = DispatchTime.now().uptimeNanoseconds / 1_000_000) {
        self.kind = kind
        self.dx = dx
        self.dy = dy
        self.milliseconds = milliseconds
    }

    /// The session checks the device and feature before delivering a control report.
    init?(controlReport packet: HIDPPPacket) {
        guard packet.softwareID == 0 else { return nil }
        let bytes = packet.parameters
        switch packet.function {
        case 0:
            // Held control IDs are 16-bit and zero-terminated.
            guard bytes.count >= 2 else { return nil }
            for offset in stride(from: 0, to: bytes.count - 1, by: 2) {
                let control = unsigned16(bytes[offset], bytes[offset + 1])
                if control == 0 { break }
                if control == SensePanel.controlID {
                    self.init(.press)
                    return
                }
            }
            self.init(.release)
        case 1:
            guard bytes.count >= 4 else { return nil }
            let dx = Int16(bitPattern: unsigned16(bytes[0], bytes[1]))
            let dy = Int16(bitPattern: unsigned16(bytes[2], bytes[3]))
            guard dx != 0 || dy != 0 else { return nil }
            self.init(.motion, dx: dx, dy: dy)
        default: return nil
        }
    }

    // Version 1 sends fixed-size records in network byte order over a reliable byte stream.
    static let size = 13

    var data: Data {
        var data = Data([kind.rawValue])
        withUnsafeBytes(of: dx.bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: dy.bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: milliseconds.bigEndian) { data.append(contentsOf: $0) }
        return data
    }

    init?(data: Data) {
        guard data.count == Self.size, let kind = Kind(rawValue: data[data.startIndex]) else { return nil }
        self = data.withUnsafeBytes { bytes in
            PanelSample(kind, dx: Int16(bigEndian: bytes.loadUnaligned(fromByteOffset: 1, as: Int16.self)),
                        dy: Int16(bigEndian: bytes.loadUnaligned(fromByteOffset: 3, as: Int16.self)),
                        milliseconds: UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: 5, as: UInt64.self)))
        }
    }
}

/// The destination Mac's Dock handles one press at a time. Recognition can read the Dock's
/// Accessibility tree, so it runs separately from HID, the relay, and event posting.
final class PanelInput: @unchecked Sendable {
    enum Source: Sendable { case local, remote }

    private let inputQueue = DispatchQueue(label: "com.mattstallone.mxmasterinput.panel", qos: .userInteractive)
    private let outputQueue = DispatchQueue(label: "com.mattstallone.mxmasterinput.output", qos: .userInteractive)
    private let recognizer = ContinuousGestureRecognizer(
        motionActivationDelay: 0.06, allowsDownwardGesture: DockSwipeController.isMissionControlOpen
    )
    private let dock: DockSwipeController
    private let output: PanelGestureOutput
    private var owner: Source?

    convenience init(onAccessLost: (@Sendable () -> Void)? = nil) {
        let spaces = DispatchQueue(label: "com.mattstallone.mxmasterinput.spaces", qos: .userInitiated)
        self.init(dock: DockSwipeController(spaceKeeper: FullScreenSpaceKeeper(queue: spaces),
                                            onAccessLost: onAccessLost))
    }

    init(dock: DockSwipeController) {
        self.dock = dock
        output = PanelGestureOutput(queue: outputQueue, dockSwipe: dock)
    }

    func consume(_ sample: PanelSample, from source: Source) {
        inputQueue.async { self.handle(sample, from: source) }
    }

    private func handle(_ sample: PanelSample, from source: Source) {
        if sample.kind == .press {
            guard owner == nil else { return }
            owner = source
        }
        guard owner == source else { return }

        let time = TimeInterval(sample.milliseconds) / 1000
        switch sample.kind {
        case .press:
            recognizer.begin(at: time)
        case .motion:
            guard let update = recognizer.ingest(dx: Int(sample.dx), dy: Int(sample.dy), at: time) else { return }
            output.send(update.phase == .began ? .began(axis: update.axis, delta: update.delta) : .changed(delta: update.delta))
        case .release:
            owner = nil
            let end = recognizer.end(at: time)
            if end.didBeginSwipe { output.send(.ended) }
            if end.isTap { outputQueue.async { [dock] in dock.tap() } }
        case .cancel:
            owner = nil
            if recognizer.cancel() { output.send(.cancelled) }
        }
    }

    func flush() {
        inputQueue.sync {}
        outputQueue.sync {}
    }
}

/// A press belongs to the destination and connection captured with its first held-controls report.
final class PanelRouter {
    typealias Output = @Sendable (PanelSample) -> Void

    private let local: Output
    private var output: Output?

    init(local: @escaping Output) { self.local = local }

    func consume(_ sample: PanelSample, remote: Output? = nil) {
        if sample.kind == .press {
            guard output == nil else { return }
            output = remote ?? local
        }
        output?(sample)
        if sample.kind == .release || sample.kind == .cancel { output = nil }
    }
}
