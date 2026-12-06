import Foundation
import Network
import Security
import Synchronization
import notify

/// The network queue owns all lifecycle and receiving state. The HID queue snapshots the authenticated
/// outbound connection on press, so its release stays on the same connection.
final class GestureRelay: @unchecked Sendable {
    enum Status: Equatable, Sendable {
        case connecting, listening, connected, unavailable(String)

        var message: String {
            switch self {
            case .connecting: "Looking for paired Mac…"
            case .listening: "Waiting for paired Mac…"
            case .connected: "Paired Mac connected"
            case let .unavailable(reason): reason
            }
        }
    }

    struct Destination: Sendable {
        let connection: NWConnection?
        let supportsWheel: Bool

        func sendPanel(_ sample: PanelSample) { send(sample.data) }
        func sendWheel(_ sample: WheelSample) { if supportsWheel { send(sample.data) } }

        private func send(_ data: Data) {
            guard let connection else { return }
            connection.send(content: data, completion: .contentProcessed { error in
                if error != nil { connection.cancel() }
            })
        }
    }

    private let queue = DispatchQueue(label: "com.mattstallone.mxmasterinput.relay", qos: .userInteractive)
    private let pointerIsRemote: @Sendable () -> Bool
    private let outbound = Mutex<Destination?>(nil)
    private let scrollQueue = DispatchQueue(label: "com.mattstallone.mxmasterinput.remote-scroll", qos: .userInteractive)
    /// Allocated only when receiving remote scroll samples, so a sender Mac doesn't create an extra CGEventSource.
    private var wheel: ThumbWheelScrollController?
    private let receive: PanelRouter.Output
    private var pairing: GesturePairing?
    private var listener: NWListener?
    private var listenerStatus = Status.connecting
    private var connections = [NWConnection]()
    private var active: NWConnection?
    private var generation = 0
    private var retryDelay: TimeInterval = 2
    private var status: @Sendable (Status) -> Void = { _ in }

    init(pointerIsRemote: @escaping @Sendable () -> Bool = UniversalControl.pointerIsRemote,
         wheel: ThumbWheelScrollController? = nil, receive: @escaping PanelRouter.Output) {
        self.wheel = wheel
        self.pointerIsRemote = pointerIsRemote
        self.receive = receive
    }

    func configure(_ pairing: GesturePairing?, status: @escaping @Sendable (Status) -> Void) {
        queue.async {
            self.reset()
            self.status = status
            self.pairing = pairing
            guard let pairing else { return }
            if pairing.role == .sender {
                self.outbound.withLock { $0 = Destination(connection: nil, supportsWheel: false) }
            }
            self.start(pairing)
        }
    }

    func stopSynchronously() {
        queue.sync { reset() }
        scrollQueue.sync {}
    }

    /// nil selects local input. A remote pointer with an offline peer absorbs input until a new gesture.
    func remoteDestination() -> Destination? {
        guard let destination = outbound.withLock({ $0 }), pointerIsRemote() else { return nil }
        return destination
    }

    private func receiveWheel(_ sample: WheelSample) {
        if wheel == nil { wheel = ThumbWheelScrollController(queue: queue, postQueue: scrollQueue) }
        wheel?.consume(sample)
    }

    private func cancelReceivedInput() {
        receive(PanelSample(.cancel))
        wheel?.finish(cancelled: true)
    }

    private func reset() {
        generation += 1
        retryDelay = 2
        outbound.withLock { $0 = nil }
        if pairing?.role == .receiver, active != nil { cancelReceivedInput() }
        pairing = nil
        listener?.cancel()
        listener = nil
        listenerStatus = .connecting
        for connection in connections { connection.cancel() }
        connections.removeAll()
        active = nil
    }

    private func start(_ pairing: GesturePairing) {
        if pairing.role == .sender {
            status(.connecting)
            let endpoint = NWEndpoint.service(name: pairing.serviceName, type: GesturePairing.serviceType,
                                              domain: "local.", interface: nil)
            attach(NWConnection(to: endpoint, using: pairing.parameters()), receiving: false)
            return
        }
        do {
            let server = try NWListener(using: pairing.parameters())
            listener = server
            server.service = NWListener.Service(name: pairing.serviceName, type: GesturePairing.serviceType)
            server.newConnectionHandler = { [weak self, weak server] connection in
                guard let self, let server, listener === server, connections.count < 8 else {
                    connection.cancel()
                    return
                }
                attach(connection, receiving: true)
                // An unfinished TLS handshake occupies one of the listener's connection slots.
                queue.asyncAfter(deadline: .now() + 10) { [weak connection] in
                    if let connection, case .preparing = connection.state { connection.cancel() }
                }
            }
            server.stateUpdateHandler = { [weak self, weak server] state in
                guard let self, let server, listener === server else { return }
                switch state {
                case .ready: updateListenerStatus(.listening)
                case .waiting(let error): updateListenerStatus(.unavailable(error.localizedDescription))
                case .failed(let error):
                    listener = nil
                    server.cancel()
                    retry(after: error)
                default: break
                }
            }
            server.start(queue: queue)
        } catch { retry(after: error) }
    }

    private func updateListenerStatus(_ newStatus: Status) {
        listenerStatus = newStatus
        if active == nil { status(newStatus) }
    }

    private func retry(after error: Error?) {
        let nextStatus = error.map { Status.unavailable($0.localizedDescription) } ?? .connecting
        if pairing?.role == .receiver { updateListenerStatus(nextStatus) }
        else { status(nextStatus) }
        let generation = generation
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 5)
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == generation, let pairing else { return }
            start(pairing)
        }
    }

    private func attach(_ connection: NWConnection, receiving: Bool) {
        connections.append(connection)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, connections.contains(where: { $0 === connection }) else { return }
            switch state {
            case .ready:
                guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
                      sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls.securityProtocolMetadata) == GesturePairing.cipher
                else {
                    connection.cancel()
                    return
                }
                if let previous = active {
                    // Only a newly authenticated peer may replace a half-open connection on the receiver.
                    connections.removeAll { $0 === previous }
                    previous.cancel()
                    cancelReceivedInput()
                }
                active = connection
                retryDelay = 2
                if !receiving {
                    let supportsWheel = GesturePairing.supportsWheel(tls.securityProtocolMetadata)
                    outbound.withLock { $0 = Destination(connection: connection, supportsWheel: supportsWheel) }
                }
                status(.connected)
                read(connection, receiving: receiving)
            case .waiting(let error), .failed(let error):
                detach(connection, receiving: receiving, error: error)
            case .cancelled:
                detach(connection, receiving: receiving, error: nil)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func detach(_ connection: NWConnection, receiving: Bool, error: Error?) {
        connections.removeAll { $0 === connection }
        connection.cancel()
        if active === connection {
            active = nil
            if !receiving { outbound.withLock { $0 = Destination(connection: nil, supportsWheel: false) } }
            if receiving {
                cancelReceivedInput()
                status(listenerStatus)
            }
        }
        if !receiving { retry(after: error) }
    }

    private func read(_ connection: NWConnection, receiving: Bool) {
        // The sender also reads so an orderly shutdown at the other end is observed while idle.
        connection.receive(minimumIncompleteLength: PanelSample.size, maximumLength: PanelSample.size) {
            [weak self] data, _, complete, error in
            guard let self, active === connection else { return }
            if let data, !data.isEmpty {
                guard receiving else { connection.cancel(); return }
                if let sample = PanelSample(data: data) { receive(sample) }
                else if let sample = WheelSample(data: data) { receiveWheel(sample) }
                else {
                    connection.cancel()
                    return
                }
            }
            if complete || error != nil { connection.cancel() }
            else { read(connection, receiving: receiving) }
        }
    }
}

private enum UniversalControl {
    private static let inputState: Int32? = {
        let name = "user.uid.\(getuid()).com.apple.universalcontrol.inputstate"
        var token: Int32 = 0
        return notify_register_check(name, &token) == NOTIFY_STATUS_OK ? token : nil
    }()

    /// Pointer capture (bit 1) changes at the screen edge. Keyboard capture (bit 0) follows a click.
    static func pointerIsRemote() -> Bool {
        guard let inputState else { return false }
        var state: UInt64 = 0
        return notify_get_state(inputState, &state) == NOTIFY_STATUS_OK && state & 2 != 0
    }
}
