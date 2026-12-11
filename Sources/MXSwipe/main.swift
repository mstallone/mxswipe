import AppKit
import MenuHub
import MenuHubSparkle
import OSLog
import ServiceManagement

let appName = "MXSwipe"

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    enum Status: Equatable {
        case off
        case needsAccessibility
        case connecting
        case connected(name: String, battery: Int?, asleep: Bool)
        /// `retrying` when the cause is one that fixes itself, like a sleeping mouse or a missing receiver.
        case failed(String, retrying: Bool)
    }

    enum Retry { case none, timer, onArrival }

    private static let logger = Logger(subsystem: "com.mattstallone.mxmasterinput", category: "App")
    private lazy var panel = PanelInput { [weak self] in
        DispatchQueue.main.async { self?.handleAccessLost() }
    }
    private lazy var relay = GestureRelay { [panel] in panel.consume($0, from: .remote) }
    private lazy var session = MXMasterSession(panelInput: panel, relay: relay)
    private var pairing: GesturePairing?
    private var runningPairing: GesturePairing?
    private var relayStatus = GestureRelay.Status.connecting

    private var hub: MenuHub?
    private var connection: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var retryDelay: Duration = .seconds(2)
    private var permissionWatch: Timer?
    private var arrivalWatch: HIDDevice.ArrivalWatcher?
    private var sigtermSource: DispatchSourceSignal?
    /// Set while a session is running, even when a failure is shown, so later events can still update
    /// the menu: a wake that succeeds after one that failed, or the receiver being unplugged.
    private var mouseName: String?

    private var status = Status.off {
        didSet {
            if status != oldValue { hub?.update() }
        }
    }

    private var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "autoEnable") }
        set { UserDefaults.standard.set(newValue, forKey: "autoEnable") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: ["autoEnable": true])
        do { pairing = try GesturePairing.load() }
        catch { NSApp.presentError(error) }
        hub = MenuHub(symbol: "computermouse", updater: SparkleUpdater()) { self.section }
        signal(SIGTERM, SIG_IGN)
        let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sigterm.setEventHandler { NSApp.terminate(nil) }
        sigterm.resume()
        sigtermSource = sigterm
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(systemDidWake),
                                                          name: NSWorkspace.didWakeNotification, object: nil)
        if isEnabled { connect() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        session.stopSynchronously()
        relay.stopSynchronously()
        panel.flush()
    }

    // MARK: Menu

    /// This app's part of the menu, read again whenever it may be shown.
    private var section: MenuSection {
        var items: [MenuItem] = []
        switch status {
        case .needsAccessibility:
            items += [.action("Open Accessibility Settings…") { self.openAccessibilitySettings() },
                      .alternate("Reset Accessibility Permission") { self.resetAccessibility() }]
        case .failed(_, retrying: false):
            items.append(.action("Try Again") { self.connect() })
        default:
            break
        }
        items += [
            .action(isEnabled ? "Turn Gestures Off" : "Turn Gestures On") { self.toggleEnabled() },
            universalControlMenu,
            .separator,
            .action("Open at Login", isOn: SMAppService.mainApp.status == .enabled) { self.toggleLogin() },
        ]
        let receiving = runningPairing?.role == .receiver && relayStatus == .connected
        return MenuSection(header: header, items: items, isActive: status.isActive || receiving)
    }

    /// The mouse, and its battery or what's keeping gestures from working.
    private var header: MenuHeader {
        switch status {
        case let .connected(name, battery, asleep):
            MenuHeader(title: name, detail: asleep ? .status("Asleep") : battery.map { .battery($0) })
        case .off: MenuHeader(title: "MX Master 4", detail: .status("Gestures Off"))
        case .connecting where runningPairing?.role == .receiver, .failed(_, true) where runningPairing?.role == .receiver:
            MenuHeader(title: "MX Master", detail: .message(relayStatus.message))
        case .connecting: MenuHeader(title: "MX Master 4", detail: .status("Connecting…"))
        case .needsAccessibility: MenuHeader(title: "MX Master 4", detail: .message("\(appName) needs Accessibility permission."))
        case let .failed(message, _): MenuHeader(title: "MX Master 4", detail: .message(message))
        }
    }

    // MARK: Universal Control

    private var universalControlMenu: MenuItem {
        let items: [MenuItem]
        if let pairing {
            var paired: [MenuItem] = [.info(runningPairing == nil ? "Gestures paused" : relayStatus.message)]
            if pairing.role == .receiver {
                paired.append(.action("Copy Pairing Code") { self.copyCode(pairing.code) })
            }
            paired.append(.action("Forget Paired Mac") { self.setPairing(nil) })
            items = paired
        } else {
            items = [
                .action("Receive Mouse Gestures…") { self.pairReceiver() },
                .action("Send Mouse Gestures…") { self.pairSender() },
            ]
        }
        return .submenu("Universal Control", items: items)
    }

    private func pairReceiver() {
        let alert = NSAlert()
        alert.messageText = "Receive mouse gestures on this Mac?"
        alert.informativeText = "Paste the pairing code on the Mac connected to the MX Master. Both Macs need MXSwipe running."
        alert.addButton(withTitle: "Copy Pairing Code")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let code = UUID()
        if setPairing(GesturePairing(role: .receiver, code: code)) { copyCode(code) }
    }

    private func copyCode(_ code: UUID) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(code.uuidString, forType: .string)
        // Keep clipboard managers from recording the TLS pre-shared key.
        pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
    }

    private func pairSender() {
        let alert = NSAlert()
        alert.messageText = "Pair the Mac that receives gestures"
        alert.informativeText = "Choose Copy Pairing Code on the receiving Mac, then paste the code here."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 350, height: 24))
        field.placeholderString = "Pairing code"
        if let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let code = UUID(uuidString: text) {
            field.stringValue = code.uuidString
        }
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Pair")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        while alert.runModal() == .alertFirstButtonReturn {
            if let code = UUID(uuidString: field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) {
                setPairing(GesturePairing(role: .sender, code: code))
                return
            }
            alert.informativeText = "Paste the complete pairing code from the receiving Mac."
        }
    }

    @discardableResult
    private func setPairing(_ newPairing: GesturePairing?) -> Bool {
        do { try GesturePairing.save(newPairing) }
        catch {
            NSApp.presentError(error)
            return false
        }
        pairing = newPairing
        runRelay(isEnabled && CGPreflightPostEventAccess() ? newPairing : nil)
        hub?.update()
        return true
    }

    private func runRelay(_ desired: GesturePairing?) {
        guard desired != runningPairing else { return }
        runningPairing = desired
        relayStatus = .connecting
        relay.configure(desired) { [weak self] message in
            DispatchQueue.main.async {
                guard let self, self.runningPairing == desired, self.relayStatus != message else { return }
                self.relayStatus = message
                self.hub?.update()
            }
        }
    }

    // MARK: Settings

    private func toggleEnabled() {
        isEnabled.toggle()
        Self.logger.notice("Gestures turned \(self.isEnabled ? "on" : "off", privacy: .public)")
        if isEnabled { connect() } else { disconnect() }
    }

    private func toggleLogin() {
        do { try SMAppService.mainApp.status == .enabled ? SMAppService.mainApp.unregister() : SMAppService.mainApp.register() }
        catch { NSApp.presentError(error) }
    }

    private func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    /// Clears a stale entry, which is what macOS keeps when the app's signature changes: the switch
    /// shows as on, but the app is not trusted.
    private func resetAccessibility() {
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else { return }
        let tccutil = Process()
        tccutil.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        tccutil.arguments = ["reset", "Accessibility", bundleID]
        if (try? tccutil.run()) != nil { tccutil.waitUntilExit() }
        CGRequestPostEventAccess()
    }

    @objc private func systemDidWake() {
        switch status {
        case .failed where arrivalWatch == nil: connect()
        case .connected: session.recoverAfterSystemWake()
        default: break
        }
    }

    private func handleAccessLost() {
        guard isEnabled, status != .needsAccessibility, !CGPreflightPostEventAccess() else { return }
        Self.logger.notice("Accessibility permission lost")
        connection?.cancel()
        retry?.cancel()
        arrivalWatch = nil
        mouseName = nil
        runRelay(nil)
        status = .needsAccessibility
        Task { await session.stop() }
        watchForAccessibility()
    }

    // MARK: Session

    private func connect() {
        connection?.cancel()
        retry?.cancel()
        permissionWatch?.invalidate()
        permissionWatch = nil
        arrivalWatch = nil
        mouseName = nil
        guard CGPreflightPostEventAccess() else {
            runRelay(nil)
            status = .needsAccessibility
            CGRequestPostEventAccess() // adds the app to the list, and prompts the first time
            watchForAccessibility()
            return
        }
        runRelay(pairing)
        status = .connecting
        connection = Task {
            do {
                let mouse = try await session.start { event in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self.handle(event) } }
                }
                guard !Task.isCancelled else {
                    // Turned off while connecting; the stop may have run before this start did.
                    if !isEnabled { await session.stop() }
                    return
                }
                retryDelay = .seconds(2)
                mouseName = mouse.name
                status = .connected(name: mouse.name, battery: mouse.batteryPercent, asleep: false)
            } catch {
                guard !Task.isCancelled else { return }
                Self.logger.error("Connect failed: \(String(describing: error), privacy: .public)")
                fail(error.localizedDescription, retry: Self.retryMode(for: error))
            }
        }
    }

    private func disconnect() {
        connection?.cancel()
        retry?.cancel()
        mouseName = nil
        retryDelay = .seconds(2)
        permissionWatch?.invalidate()
        permissionWatch = nil
        arrivalWatch = nil
        runRelay(nil)
        status = .off
        Task { await session.stop() }
    }

    private func handle(_ event: SessionEvent) {
        guard let name = mouseName else { return }
        switch event {
        case .battery, .asleep, .awake:
            status = status.applying(event, mouseName: name)
        case .recoveryFailed: fail("It woke but didn’t accept its configuration.", retry: .none)
        case .connectionLost:
            mouseName = nil
            fail(SessionError.noMouse.localizedDescription, retry: .timer)
        case .receiverRemoved:
            mouseName = nil
            fail(SessionError.noReceiver.localizedDescription, retry: .onArrival)
        }
    }

    /// Shows the failure, and for causes that resolve on their own, waits for a receiver to arrive or
    /// reconnects with a growing delay.
    private func fail(_ message: String, retry mode: Retry) {
        status = .failed(message, retrying: mode != .none)
        switch mode {
        case .none:
            return
        case .onArrival:
            retryDelay = .seconds(2)
            arrivalWatch = HIDDevice.ArrivalWatcher { [weak self] in
                // Brief settle window so newly enumerated USB/Bluetooth HID++ interfaces finish coming up.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    guard let self, self.arrivalWatch != nil else { return }
                    self.connect()
                }
            }
        case .timer:
            let delay = retryDelay
            retryDelay = min(retryDelay * 2, .seconds(10))
            retry = Task {
                try? await Task.sleep(for: delay)
                if !Task.isCancelled { connect() }
            }
        }
    }

    private static func retryMode(for error: Error) -> Retry {
        switch error as? SessionError {
        case .noReceiver: .onArrival
        case .noMouse: .timer
        default: .none
        }
    }

    /// Accessibility is granted in System Settings while the app runs; start as soon as it is.
    private func watchForAccessibility() {
        permissionWatch = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard CGPreflightPostEventAccess() else { return }
            timer.invalidate()
            MainActor.assumeIsolated { self?.connect() }
        }
    }
}

extension AppDelegate.Status {
    /// Connected, including while the mouse sleeps: it wakes ready, and fading at every idle pause would
    /// make the icon flicker.
    var isActive: Bool {
        if case .connected = self { true } else { false }
    }

    /// Updates status for non-terminal session events while keeping a failed recovery visible until
    /// `.awake` confirms configuration was reapplied.
    func applying(_ event: SessionEvent, mouseName: String) -> Self {
        switch event {
        case let .battery(percent):
            guard case .connected(_, _, asleep: false) = self else { return self }
            return .connected(name: mouseName, battery: percent, asleep: false)
        case .asleep:
            guard case .connected = self else { return self }
            return .connected(name: mouseName, battery: nil, asleep: true)
        case .awake:
            switch self {
            case let .connected(_, battery, _):
                return .connected(name: mouseName, battery: battery, asleep: false)
            case .failed:
                return .connected(name: mouseName, battery: nil, asleep: false)
            case .off, .connecting, .needsAccessibility:
                return self
            }
        case .recoveryFailed, .connectionLost, .receiverRemoved:
            return self
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
