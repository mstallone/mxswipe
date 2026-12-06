import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Synchronization
import SystemEvents

/// Hands panel gestures to the Dock swipe on its queue. Reports that arrive while a post is running are
/// summed, so a slow post delays the desktop by one event rather than by a growing queue of stale ones.
///
/// `send` is confined to the panel input queue.
final class PanelGestureOutput: @unchecked Sendable {
    /// Motion owned by one drain. Taking it closes it, so a drain left behind by a later event can't
    /// reach motion that came after that event.
    private final class Batch: Sendable {
        private struct State {
            var total: Int
            var latest: Int
            var isOpen = true
        }

        private let state: Mutex<State>

        init(_ delta: Int) {
            state = Mutex(State(total: delta, latest: delta))
        }

        func add(_ delta: Int) -> Bool {
            state.withLock {
                guard $0.isOpen else { return false }
                $0.total += delta
                $0.latest = delta
                return true
            }
        }

        func take() -> (total: Int, latest: Int) {
            state.withLock {
                let motion = $0.isOpen ? ($0.total, $0.latest) : (0, 0)
                $0.isOpen = false
                return motion
            }
        }
    }

    private let queue: DispatchQueue
    private let dockSwipe: DockSwipeController
    private var batch: Batch?

    init(queue: DispatchQueue, dockSwipe: DockSwipeController) {
        self.queue = queue
        self.dockSwipe = dockSwipe
    }

    func send(_ event: PanelGestureEvent) {
        let dockSwipe = dockSwipe
        if case let .changed(delta) = event {
            if batch?.add(delta) == true { return }
            let batch = Batch(delta)
            self.batch = batch
            queue.async {
                let motion = batch.take()
                dockSwipe.move(by: motion.total, latest: motion.latest)
            }
        } else {
            let motion = batch?.take() ?? (total: 0, latest: 0)
            batch = nil
            queue.async {
                dockSwipe.move(by: motion.total, latest: motion.latest)
                dockSwipe.handle(event)
            }
        }
    }
}

/// Drives the Dock's Space and Mission Control transitions from panel gestures, the way a trackpad does:
/// the desktop follows the finger, then commits or springs back on release. When the private DockSwipe
/// event is unavailable, a released swipe becomes the equivalent Control-arrow shortcut instead.
///
/// Confined to the panel's output queue.
final class DockSwipeController: @unchecked Sendable {
    struct Swipe: Equatable {
        enum Phase: Int { case began = 1, changed = 2, ended = 4, cancelled = 8 }

        let axis: GestureAxis
        let progress: Double
        let phase: Phase
        /// Set on ended and cancelled; the Dock uses it to finish the animation at the finger's speed.
        var exitSpeed = 0.0
        /// Frozen when the swipe begins, so changing the setting mid-swipe can't reverse it.
        var naturalScrolling = true
    }

    /// Progress per raw panel unit; 1.0 is one complete transition, about 420 units of travel.
    static let progressPerUnit = 1.2 / 500

    private let post: (Swipe) -> Bool
    private let postControlArrow: (Int) -> Bool
    private let naturalScrolling: () -> Bool
    private let spaceKeeper: FullScreenSpaceKeeper?
    private let onAccessLost: (@Sendable () -> Void)?

    private var axis: GestureAxis?
    private var progress = 0.0
    /// The most recent progress change. Its sign tells a release while reversing from a release while
    /// still moving forward, and it sets the exit speed.
    private var lastDelta = 0.0
    private var naturalScrollingAtBegin = true
    private var usesKeyboardFallback = false

    init(
        post: @escaping (Swipe) -> Bool = DockSwipeController.post,
        postControlArrow: @escaping (Int) -> Bool = { MXPostControlArrow(CGKeyCode($0)) },
        naturalScrolling: @escaping () -> Bool = isNaturalScrollingEnabled,
        spaceKeeper: FullScreenSpaceKeeper? = nil,
        onAccessLost: (@Sendable () -> Void)? = nil
    ) {
        self.post = post
        self.postControlArrow = postControlArrow
        self.naturalScrolling = naturalScrolling
        self.spaceKeeper = spaceKeeper
        self.onAccessLost = onAccessLost
    }

    func handle(_ event: PanelGestureEvent) {
        switch event {
        case let .began(axis, delta):
            cancel()
            if axis == .vertical { spaceKeeper?.prepare() }
            self.axis = axis
            progress = Self.progress(for: delta, axis: axis)
            lastDelta = progress
            naturalScrollingAtBegin = naturalScrolling()
            usesKeyboardFallback = !post(swipe(.began))
            if usesKeyboardFallback, let onAccessLost, !CGPreflightPostEventAccess() {
                reset()
                onAccessLost()
            }

        case let .changed(delta):
            move(by: delta, latest: delta)

        case .ended:
            guard let axis else { return }
            if usesKeyboardFallback {
                _ = postControlArrow(fallbackKey(for: axis))
            } else {
                // Releasing at the origin, or while moving back toward it, springs back.
                let reversing = progress != 0 && (progress < 0) != (lastDelta < 0)
                _ = post(swipe(progress == 0 || reversing ? .cancelled : .ended))
            }
            reset()

        case .cancelled:
            cancel()
        }
    }

    /// Applies motion summed from reports ending in `latest`, which alone sets the direction and exit
    /// speed: the sum says how far the panel moved, not how fast or which way it was last going.
    func move(by delta: Int, latest: Int) {
        guard let axis, latest != 0 else { return }
        lastDelta = Self.progress(for: latest, axis: axis)
        guard delta != 0 else { return }
        progress += Self.progress(for: delta, axis: axis)
        if !usesKeyboardFallback { _ = post(swipe(.changed)) }
    }

    /// A tap on the panel: Mission Control, immediately.
    func tap() {
        spaceKeeper?.prepare()
        let posted = postControlArrow(kVK_UpArrow)
        spaceKeeper?.settle()
        if !posted, let onAccessLost, !CGPreflightPostEventAccess() { onAccessLost() }
    }

    /// Closes an unfinished swipe so the Dock doesn't stay mid-transition.
    func cancel() {
        guard axis != nil else { return }
        if !usesKeyboardFallback { _ = post(swipe(.cancelled)) }
        reset()
    }

    private func swipe(_ phase: Swipe.Phase) -> Swipe {
        let ending = phase == .ended || phase == .cancelled
        return Swipe(axis: axis!, progress: progress, phase: phase,
                     exitSpeed: ending ? lastDelta * 100 : 0, naturalScrolling: naturalScrollingAtBegin)
    }

    private func reset() {
        axis = nil
        progress = 0
        lastDelta = 0
        usesKeyboardFallback = false
        spaceKeeper?.settle()
    }

    /// Horizontal motion is reversed so the desktop tracks the finger: moving left reveals the next
    /// Space. Raw XY already reports upward motion as negative, which the Dock reads as Mission Control.
    private static func progress(for rawDelta: Int, axis: GestureAxis) -> Double {
        Double(axis == .horizontal ? -rawDelta : rawDelta) * progressPerUnit
    }

    /// Control-Right shows the next Space, Control-Left the previous, Control-Up toggles Mission Control.
    private func fallbackKey(for axis: GestureAxis) -> Int {
        guard axis == .horizontal else { return kVK_UpArrow }
        let towardNext = progress != 0 ? progress > 0 : lastDelta > 0
        return towardNext ? kVK_RightArrow : kVK_LeftArrow
    }
}

// MARK: Posting

extension DockSwipeController {
    /// Posts a swipe to the Dock. Returns false when this macOS has no validated event layout for it.
    static func post(_ swipe: Swipe) -> Bool {
        // The event layouts are private and change between major releases; each needs revalidating.
        if #available(macOS 28, *) { return false }
        // `CGPreflightPostEventAccess` performs a ~2 ms TCC IPC; check once when a swipe begins,
        // since `usesKeyboardFallback` gates all later phases.
        if swipe.phase == .began, !CGPreflightPostEventAccess() { return false }
        if #available(macOS 27, *) {
            guard let event = MXCreateHIDDockSwipeEvent(swipe.progress, swipe.axis.rawValue, swipe.phase.rawValue,
                                                        swipe.exitSpeed, swipe.naturalScrolling) else { return false }
            event.post(tap: .cgSessionEventTap)
            return true
        }
        guard let (dock, gesture) = legacyEvents(for: swipe) else { return false }
        dock.post(tap: .cgSessionEventTap)
        gesture.post(tap: .cgSessionEventTap)
        return true
    }

    /// The macOS 26 DockSwipe: a pair of CGEvents with private fields. Verified against the active Space
    /// on 25F84; the field layout was informed by Mac Mouse Fix's published reverse engineering.
    static func legacyEvents(for swipe: Swipe) -> (dock: CGEvent, gesture: CGEvent)? {
        guard let dock = CGEvent(source: nil), let gesture = CGEvent(source: nil) else { return nil }
        func set(_ event: CGEvent, _ field: UInt32, _ value: Double) {
            event.setDoubleValueField(CGEventField(rawValue: field)!, value: value)
        }
        let phase = Double(swipe.phase.rawValue)
        let axis = Double(swipe.axis.rawValue)
        // The axis enum's bits read back through a Float field: 1.4e-45 for horizontal, 2.8e-45 for vertical.
        let encodedAxis = Double(Float(bitPattern: UInt32(swipe.axis.rawValue)))

        set(gesture, 55, 29) // NSEventTypeGesture
        set(gesture, 41, 33231)
        set(dock, 55, 30) // NSEventTypeMagnify
        set(dock, 110, 23) // kIOHIDEventTypeDockSwipe
        set(dock, 41, 33231)
        set(dock, 132, phase)
        set(dock, 134, phase)
        set(dock, 124, swipe.progress)
        dock.setIntegerValueField(CGEventField(rawValue: 135)!, value: Int64(Float(swipe.progress).bitPattern))
        set(dock, 119, encodedAxis)
        set(dock, 139, encodedAxis)
        set(dock, 123, axis)
        set(dock, 165, axis)
        dock.setIntegerValueField(CGEventField(rawValue: 136)!, value: 1)
        if swipe.phase == .ended || swipe.phase == .cancelled {
            set(dock, 129, swipe.exitSpeed)
            set(dock, 130, swipe.exitSpeed)
        }
        return (dock, gesture)
    }

    /// Whether the Dock is showing Mission Control, from its Accessibility tree.
    static func isMissionControlOpen() -> Bool {
        missionControlState() ?? false
    }

    private struct CachedDock: @unchecked Sendable {
        var pid: pid_t = 0
        var element: AXUIElement?
    }

    private static let cachedDock = Mutex(CachedDock())

    /// As `isMissionControlOpen`, or nil when the Dock can't be read.
    static func missionControlState() -> Bool? {
        func readChildren(_ element: AXUIElement) -> [AXUIElement]? {
            var children: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children) == .success else { return nil }
            return children as? [AXUIElement]
        }

        let current = cachedDock.withLock { $0 }
        let elements: [AXUIElement]
        if let element = current.element, let found = readChildren(element) {
            elements = found
        } else {
            guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
                cachedDock.withLock { $0 = CachedDock() }
                return nil
            }
            let pid = dock.processIdentifier
            guard pid != current.pid else { return nil }
            let element = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(element, 0.25)
            cachedDock.withLock { $0 = CachedDock(pid: pid, element: element) }
            guard let found = readChildren(element) else { return nil }
            elements = found
        }
        return elements.contains { element in
            AXUIElementSetMessagingTimeout(element, 0.25)
            var identifier: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &identifier) == .success
                && identifier as? String == "mc"
        }
    }
}

/// The system's scroll-direction setting. Unset means natural scrolling, the macOS default.
func isNaturalScrollingEnabled() -> Bool {
    UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool ?? true
}
