import CoreGraphics
import Foundation
import Synchronization

/// A rotation or touch report from the HID++ thumb wheel feature (0x2150), once it is diverted.
struct ThumbWheelReport: Equatable {
    enum State: UInt8, Sendable { case inactive = 0, began = 1, changed = 2, ended = 3 }

    let delta: Int
    let state: State

    init?(packet: HIDPPPacket, deviceIndex: UInt8, featureIndex: UInt8) {
        guard packet.deviceIndex == deviceIndex, packet.featureIndex == featureIndex,
              packet.softwareID == 0, packet.function == 0, packet.parameters.count >= 6,
              let state = State(rawValue: packet.parameters[4]) else { return nil }
        delta = signed16(packet.parameters[0], packet.parameters[1])
        self.state = state
    }
}

/// Signed pixel travel before the destination applies its natural scrolling preference.
enum WheelSample: Equatable, Sendable {
    case rotation(pixels: Double, state: ThumbWheelReport.State)
    case cancel

    static let end = Self.rotation(pixels: 0, state: .ended)

    /// Wheel records share the fixed record length with the panel and use a distinct tag range.
    var data: Data {
        var bytes = Data(repeating: 0, count: PanelSample.size)
        switch self {
        case .cancel: bytes[0] = 0x14
        case let .rotation(pixels, state):
            bytes[0] = 0x10 + state.rawValue
            withUnsafeBytes(of: pixels.bitPattern.bigEndian) { bytes.replaceSubrange(1..<9, with: $0) }
        }
        return bytes
    }

    init?(data: Data) {
        guard data.count == PanelSample.size, let tag = data.first, tag >= 0x10 else { return nil }
        if tag == 0x14 { self = .cancel; return }
        guard let state = ThumbWheelReport.State(rawValue: tag - 0x10) else { return nil }
        let bits = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1, as: UInt64.self) }
        let pixels = Double(bitPattern: UInt64(bigEndian: bits))
        // A signed 16-bit report at 1,200 pixels/revolution and a minimum resolution of one.
        guard abs(pixels) <= 32768 * 1200 else { return nil }
        self = .rotation(pixels: pixels, state: state)
    }
}

/// Keep a scroll's phases on one connection. Crossing to the other screen cancels any pending
/// smoothing on the old destination before the next rotation starts on the new one.
final class ThumbWheelRouter {
    typealias Output = @Sendable (WheelSample) -> Void
    private let local: Output
    private var output: Output?
    private var isRemote = false
    private(set) var isActive = false

    init(local: @escaping Output) { self.local = local }

    func consume(_ sample: WheelSample, remote: Output?) {
        guard case let .rotation(pixels, state) = sample else { finish(cancelled: true); return }
        if output != nil && isRemote != (remote != nil) { finish(cancelled: true) }
        if state == .began {
            // Preserve the controller's flush at an explicit begin, including a zero-delta touch.
            output?(WheelSample.rotation(pixels: 0, state: .began))
            isActive = false
        }
        if !isActive && pixels != 0 {
            isActive = true
            isRemote = remote != nil
            output = remote ?? local
        }
        if isActive { output?(sample) }
        if state == .inactive || state == .ended { isActive = false }
    }

    func finish(cancelled: Bool) {
        if cancelled || isActive { output?(cancelled ? .cancel : .end) }
        isActive = false
        // An ended scroll can still be draining frames. Keep its destination for a handoff cancellation.
        if cancelled { output = nil }
    }
}

/// Turns thumb wheel rotation into the phased, pixel-precise horizontal scroll gesture a trackpad
/// produces, so apps can scroll content or swipe between pages as they would with two fingers.
///
/// Each wheel step is spread over a few 120 Hz frames. Confined to the session queue, which also runs
/// its frame timer.
final class ThumbWheelScrollController: @unchecked Sendable {
    enum Phase: Int64 { case none = 0, began = 1, changed = 2, ended = 4, cancelled = 8 }
    enum MomentumPhase: Int64 { case none = 0, begin = 1, `continue` = 2, end = 3 }

    /// Set from the device's reported resolution and direction when the wheel is configured.
    var pixelsPerUnit = 10.0
    var deviceDirection = 1.0
    private(set) var isActive = false

    private let queue: DispatchQueue?
    private let postQueue: DispatchQueue?
    private let smoothingFrames: Int
    private let post: (CGEvent) -> Void
    private let naturalScrolling: () -> Bool
    private let pointerLocation: (() -> CGPoint)?
    private let eventSource = makeEventSource()
    private var timer: DispatchSourceTimer?
    private let postsInFlight = Atomic<Int>(0)
    private var pendingFrames: [Double] = []
    private var pixelRemainder = 0.0
    private var ending = false
    private var beganPosted = false
    private var direction = 1.0

    /// Without a queue there is no frame timer; tests drive frames with `advanceFrame()`. Events are
    /// posted on `postQueue` when there is one, so a stalled post can't hold up `queue`.
    init(
        queue: DispatchQueue? = nil,
        postQueue: DispatchQueue? = nil,
        smoothingFrames: Int = 4,
        pointerLocation: (() -> CGPoint)? = nil,
        naturalScrolling: @escaping () -> Bool = isNaturalScrollingEnabled,
        post: @escaping (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) }
    ) {
        precondition(smoothingFrames > 0)
        self.queue = queue
        self.postQueue = postQueue
        self.smoothingFrames = smoothingFrames
        self.pointerLocation = pointerLocation
        self.naturalScrolling = naturalScrolling
        self.post = post
    }

    func calibrated(_ report: ThumbWheelReport) -> WheelSample {
        .rotation(pixels: Double(report.delta) * pixelsPerUnit * deviceDirection, state: report.state)
    }

    func consume(_ report: ThumbWheelReport) { consume(calibrated(report)) }

    func consume(_ sample: WheelSample) {
        guard case let .rotation(pixels, state) = sample else { finish(cancelled: true); return }
        if state == .began, isActive {
            flushPendingFrames()
            finish()
        }
        if pixels != 0 {
            ending = false
            if !isActive {
                isActive = true
                // Positive horizontal CG deltas move the viewport left. Freeze the destination's
                // scroll preference for the rest of the calibrated gesture.
                direction = naturalScrolling() ? 1 : -1
            }
            let delta = pixels * direction
            // A reversal takes effect now rather than after the buffered motion drains.
            if pendingFrames.reduce(0, +) * delta < 0 { flushPendingFrames() }
            let exactPixels = delta + pixelRemainder
            let pixels = exactPixels.rounded()
            pixelRemainder = exactPixels - pixels
            while pendingFrames.count < smoothingFrames { pendingFrames.append(0) }
            // Whole-pixel slices that sum to the total, so slow turns aren't rounded away frame by frame.
            for index in 0 ..< smoothingFrames {
                pendingFrames[index] += (pixels * Double(index + 1) / Double(smoothingFrames)).rounded()
                    - (pixels * Double(index) / Double(smoothingFrames)).rounded()
            }
            // Move at once when no frame is due; otherwise a slow turn waits a frame on every step.
            if !beganPosted || (queue != nil && timer == nil && !isPosting) { advanceFrame() }
            startTimerIfNeeded()
        }
        if state == .ended || state == .inactive { finish() }
    }

    /// Ends the gesture once buffered frames have drained, or immediately when cancelling.
    func finish(cancelled: Bool = false) {
        guard isActive else { return }
        if !cancelled, !pendingFrames.isEmpty {
            ending = true
            return
        }
        if beganPosted {
            send(delta: 0, phase: cancelled ? .cancelled : .ended)
            // Close the momentum phase with zero travel, matching trackpad gestures so AppKit and
            // Chromium scroll state machines don't stay open waiting for momentum after a release.
            if !cancelled {
                send(delta: 0, phase: .none, momentum: .begin)
                send(delta: 0, phase: .none, momentum: .end)
            }
        }
        timer?.cancel()
        timer = nil
        pendingFrames.removeAll(keepingCapacity: true)
        isActive = false
        beganPosted = false
        ending = false
        pixelRemainder = 0
    }

    func advanceFrame() {
        if !pendingFrames.isEmpty {
            let delta = pendingFrames.removeFirst()
            if delta != 0 {
                send(delta: delta, phase: beganPosted ? .changed : .began)
                beganPosted = true
            }
        }
        if pendingFrames.isEmpty {
            timer?.cancel()
            timer = nil
            if ending { finish() }
        }
    }

    /// Skips the frame while a post is still running. Its pixels stay in the fixed-size pending frames,
    /// so a stalled post slows the scroll instead of building a queue of stale events.
    private func frameTimerFired() {
        if !isPosting { advanceFrame() }
    }

    private var isPosting: Bool { postsInFlight.load(ordering: .relaxed) > 0 }

    /// Posts as one event, so reversing during a stall adds one event rather than a frame's worth each.
    private func flushPendingFrames() {
        guard !pendingFrames.isEmpty else { return }
        pendingFrames = [pendingFrames.reduce(0, +)]
        advanceFrame()
    }

    private func startTimerIfNeeded() {
        guard timer == nil, !pendingFrames.isEmpty, let queue else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1.0 / 120, repeating: 1.0 / 120, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.frameTimerFired() }
        self.timer = timer
        timer.resume()
    }

    private func send(delta: Double, phase: Phase, momentum: MomentumPhase = .none) {
        guard let event = Self.makeEvent(delta: delta, phase: phase, momentum: momentum, source: eventSource) else { return }
        guard let postQueue else { return stampAndPost(event) }
        nonisolated(unsafe) let unsentEvent = event
        postsInFlight.add(1, ordering: .relaxed)
        postQueue.async { [self] in
            stampAndPost(unsentEvent)
            postsInFlight.subtract(1, ordering: .relaxed)
        }
    }

    private func stampAndPost(_ event: CGEvent) {
        // Sample the pointer and modifiers from one system event, so the scroll lands where the
        // pointer is now without querying WindowServer twice per 120 Hz frame.
        let current = CGEvent(source: nil)
        event.location = pointerLocation?() ?? current?.location ?? .zero
        event.flags = current?.flags ?? []
        post(event)
    }

    /// A private source whose events don't suppress the user's own mouse and keyboard input.
    static func makeEventSource() -> CGEventSource? {
        guard let source = CGEventSource(stateID: .privateState) else { return nil }
        source.localEventsSuppressionInterval = 0
        let allowed: CGEventFilterMask = [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents]
        source.setLocalEventsFilterDuringSuppressionState(allowed, state: .eventSuppressionStateSuppressionInterval)
        source.setLocalEventsFilterDuringSuppressionState(allowed, state: .eventSuppressionStateRemoteMouseDrag)
        return source
    }

    /// Deltas are held to what the event's integer field can carry, however many frames were buffered.
    private static let wheelLimit = Double(Int32.max)

    static func makeEvent(
        delta: Double,
        phase: Phase,
        momentum: MomentumPhase = .none,
        source: CGEventSource? = nil
    ) -> CGEvent? {
        guard let source = source ?? makeEventSource(),
              let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                  wheel1: 0, wheel2: Int32(max(-wheelLimit, min(wheelLimit, delta.rounded()))), wheel3: 0) else { return nil }
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        // The line delta keeps the initializer's fixed-point value; precise consumers read this one.
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: delta)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase.rawValue)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum.rawValue)
        return event
    }
}
