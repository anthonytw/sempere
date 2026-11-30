import Foundation
@preconcurrency import Network
import Sempere
import SempereAppCore

/// The nearby link of joining by approval (docs/design/nearby-join.md): Bonjour over peer-to-peer Wi-Fi (AWDL, as
/// AirDrop uses) and any shared network, with `includePeerToPeer`, so two devices on different Wi-Fi networks or behind
/// client isolation still find each other. Plain TCP: the link is untrusted transport, the reply is sealed to the
/// joining device's key, and every check is the one the sync target path makes. The service type is
/// `NearbyJoin.serviceType` (in `NSBonjourServices`), the instance name random, with no TXT record.
///
/// `.loopback` (tests) listens on 127.0.0.1 and finds its own listeners without Bonjour: the connections, sends and
/// receives are the same `NWConnection` code.
final class NWNearbyTransport: NearbyJoinTransport, @unchecked Sendable {
    enum Mode { case bonjour, loopback }

    let mode: Mode
    private let queue = DispatchQueue(label: "io.github.anthonytw.sempere.nearby")
    // Guarded by `lock`.
    private let lock = NSLock()
    private var endpoints: [String: NWEndpoint] = [:]
    private var loopbackBrowsers: [UUID: @Sendable ([NearbyPeer]) -> Void] = [:]

    private var _advertisingProblem: NearbyLinkProblem?
    private var _browsingProblem: NearbyLinkProblem?
    /// Why the last listener (browser) waited past its grace or failed; cleared when one comes up. Separate: a browser that is
    /// up must not clear a listener's problem.
    var advertisingProblem: NearbyLinkProblem? {
        lock.lock(); defer { lock.unlock() }
        return _advertisingProblem
    }
    var browsingProblem: NearbyLinkProblem? {
        lock.lock(); defer { lock.unlock() }
        return _browsingProblem
    }

    enum Side { case advertising, browsing }

    private func setProblem(_ p: NearbyLinkProblem?, _ side: Side) {
        lock.lock()
        if side == .advertising { _advertisingProblem = p } else { _browsingProblem = p }
        lock.unlock()
    }

    init(mode: Mode = .bonjour) { self.mode = mode }

    /// One event of the nearby log (`NearbyLog`, copied off the device from the join and Add Device screens).
    static func log(_ side: String, _ text: String) { NearbyLog.shared.record(side, text) }

    /// The interface types of a path ("wifi, other" for AWDL's peer-to-peer link), never an address.
    static func describe(_ path: NWPath?) -> String {
        guard let path else { return "no path" }
        let names = path.availableInterfaces.map { i -> String in
            switch i.type {
            case .wifi: return "wifi"
            case .wiredEthernet: return "wired"
            case .cellular: return "cell"
            case .loopback: return "lo"
            case .other: return "other"
            @unknown default: return "?"
            }
        }
        return "\(path.status) via [\(names.joined(separator: ","))]\(path.usesInterfaceType(.other) ? " p2p" : "")"
    }

    static func describe(_ state: NWListener.State) -> String {
        switch state {
        case .setup: return "setup"
        case .waiting(let e): return "waiting(\(e))"
        case .ready: return "ready"
        case .failed(let e): return "failed(\(e))"
        case .cancelled: return "cancelled"
        @unknown default: return "unknown"
        }
    }

    static func describe(_ state: NWBrowser.State) -> String {
        switch state {
        case .setup: return "setup"
        case .waiting(let e): return "waiting(\(e))"
        case .ready: return "ready"
        case .failed(let e): return "failed(\(e))"
        case .cancelled: return "cancelled"
        @unknown default: return "unknown"
        }
    }

    /// What a `.waiting` or `.failed` error means. A refused (or unanswered) Local Network permission reports
    /// `kDNSServiceErr_PolicyDenied` (-65570); a network that is down reports a POSIX network error. Anything else is
    /// settled by `classify(error:then:)`, which looks at the interfaces.
    static func problem(of error: NWError) -> NearbyLinkProblem? {
        switch error {
        case .dns(let code) where code == NearbyLinkProblem.policyDeniedCode:
            return .localNetworkDenied
        case .posix(let code) where [.ENETDOWN, .ENETUNREACH, .EHOSTDOWN, .EHOSTUNREACH].contains(code):
            return .wifiOff
        default:
            return nil
        }
    }

    /// True when `path` has a Wi-Fi or wired interface (peer-to-peer links aside): without one the local network is off.
    static func hasLocalInterface(_ path: NWPath) -> Bool {
        path.availableInterfaces.contains { $0.type == .wifi || $0.type == .wiredEthernet }
    }

    /// Records the problem `error` stands for and calls `done` (on `queue`): for an unknown error, Wi-Fi off when no local
    /// interface is up, else `.other`.
    func classify(error: NWError?, side: Side, then done: @escaping @Sendable () -> Void) {
        if let error, let known = Self.problem(of: error) {
            setProblem(known, side)
            done()
            return
        }
        guard mode == .bonjour else { setProblem(.other, side); done(); return }
        let monitor = NWPathMonitor()
        let once = NWNearbyConnection.Once()
        let queue = self.queue
        monitor.pathUpdateHandler = { [weak self] path in
            once.run {
                monitor.cancel()
                self?.setProblem(Self.hasLocalInterface(path) ? .other : .wifiOff, side)
                done()
            }
        }
        monitor.start(queue: queue)
    }

    static func parameters(peerToPeer: Bool) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 10
        tcp.enableKeepalive = true
        // A vanished peer is noticed within about 30 seconds (15 idle, then 3 probes 5 seconds apart).
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let p = NWParameters(tls: nil, tcp: tcp)
        p.includePeerToPeer = peerToPeer
        return p
    }

    final class Activity: NearbyActivity, @unchecked Sendable {
        let onStop: @Sendable () -> Void
        init(_ onStop: @escaping @Sendable () -> Void) { self.onStop = onStop }
        func stop() { onStop() }
    }

    // MARK: - Advertising (home)

    /// How long a listener or browser may stay `.waiting` before it counts as failed: the first local network prompt
    /// makes it wait (with a policy-denied error) until the user answers, and a short wait must not read as a refusal.
    static let waitingGrace: DispatchTimeInterval = .seconds(5)

    /// The latest state's kind, for the waiting grace (set on the transport's queue only).
    final class Waiting: @unchecked Sendable {
        var since: Int = 0
        var waiting = false
    }

    func advertise(accept: @escaping @Sendable (any NearbyJoinConnection) -> Void, onReady: @escaping @Sendable () -> Void,
                   onFailure: @escaping @Sendable () -> Void) throws -> any NearbyActivity {
        let params = Self.parameters(peerToPeer: mode == .bonjour)
        if mode == .loopback { params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any) }
        let listener = try NWListener(using: params)
        if mode == .bonjour {
            let name = NearbyJoin.instanceName()
            listener.service = NWListener.Service(name: name, type: NearbyJoin.serviceType)
            Self.log("home", "advertise: starting \(NearbyJoin.serviceType) as ...\(NearbyLog.short(name)) (peer-to-peer on)")
            listener.serviceRegistrationUpdateHandler = { change in
                switch change {
                case .add(let endpoint): Self.log("home", "advertise: registered \(Self.endpointName(endpoint))")
                case .remove(let endpoint): Self.log("home", "advertise: unregistered \(Self.endpointName(endpoint))")
                @unknown default: break
                }
            }
        } else {
            Self.log("home", "advertise: starting on loopback")
        }
        let queue = self.queue
        listener.newConnectionHandler = { connection in
            Self.log("home", "advertise: connection arrived, \(Self.describe(connection.currentPath))")
            let c = NWNearbyConnection(connection, side: "home")
            c.startIncoming(on: queue)
            accept(c)
        }
        let id = UUID().uuidString
        let failed = NWNearbyConnection.Once()
        let waiting = Waiting()
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            waiting.waiting = false
            Self.log("home", "listener: \(Self.describe(state))\(listener?.port.map { " port \($0)" } ?? "")")
            switch state {
            case .ready:
                self?.setProblem(nil, .advertising)
                if self?.mode == .loopback, let port = listener?.port { self?.registerLoopback(id, port: port) }
                onReady()
            case .waiting(let error):
                // The local network prompt may still be up: a failure only if it keeps waiting.
                waiting.waiting = true
                waiting.since += 1
                let mark = waiting.since
                queue.asyncAfter(deadline: .now() + Self.waitingGrace) { [weak self, weak listener] in
                    guard waiting.waiting, waiting.since == mark, let self else { return }
                    let l = listener
                    Self.log("home", "listener: still waiting after \(Self.waitingGrace), counted as failed (\(error))")
                    self.classify(error: error, side: .advertising) { [self] in
                        Self.log("home", "listener: problem is \(String(describing: self.advertisingProblem))")
                        unregisterLoopback(id)
                        l?.cancel()
                        failed.run { onFailure() }
                    }
                }
            case .failed(let error):
                // The system suspended the app, or the local network is not allowed: the model says why and starts
                // it again later.
                guard let self else { return }
                let l = listener
                self.classify(error: error, side: .advertising) { [self] in
                    Self.log("home", "listener: problem is \(String(describing: self.advertisingProblem))")
                    unregisterLoopback(id)
                    l?.cancel()
                    failed.run { onFailure() }
                }
            case .cancelled:
                self?.unregisterLoopback(id)
            default:
                break
            }
        }
        listener.start(queue: queue)
        return Activity { [weak self] in
            listener.cancel()
            self?.unregisterLoopback(id)
        }
    }

    private func registerLoopback(_ id: String, port: NWEndpoint.Port) {
        lock.lock()
        endpoints[id] = .hostPort(host: .ipv4(.loopback), port: port)
        lock.unlock()
        loopbackChanged()
    }

    private func unregisterLoopback(_ id: String) {
        guard mode == .loopback else { return }
        lock.lock()
        let had = endpoints.removeValue(forKey: id) != nil
        lock.unlock()
        if had { loopbackChanged() }
    }

    private func loopbackChanged() {
        lock.lock()
        let peers = endpoints.keys.sorted().map(NearbyPeer.init(id:)), all = Array(loopbackBrowsers.values)
        lock.unlock()
        for b in all { b(peers) }
    }

    // MARK: - Browsing (the joining device)

    func browse(found: @escaping @Sendable ([NearbyPeer]) -> Void, onReady: @escaping @Sendable () -> Void,
                onFailure: @escaping @Sendable () -> Void) -> any NearbyActivity {
        if mode == .loopback {
            let id = UUID()
            lock.lock()
            loopbackBrowsers[id] = found
            let peers = endpoints.keys.sorted().map(NearbyPeer.init(id:))
            lock.unlock()
            onReady()
            found(peers)
            return Activity { [weak self] in
                self?.lock.lock()
                self?.loopbackBrowsers[id] = nil
                self?.lock.unlock()
            }
        }
        let browser = NWBrowser(for: .bonjour(type: NearbyJoin.serviceType, domain: nil),
                                using: Self.parameters(peerToPeer: true))
        Self.log("join", "browse: starting \(NearbyJoin.serviceType) (peer-to-peer on)")
        browser.browseResultsChangedHandler = { [weak self] results, changes in
            guard let self else { return }
            var seen: [String: NWEndpoint] = [:]
            for r in results {
                if case .service(let name, let type, let domain, _) = r.endpoint { seen["\(name)\u{1f}\(type)\u{1f}\(domain)"] = r.endpoint }
            }
            for change in changes {
                switch change {
                case .added(let r): Self.log("join", "browse: found \(Self.endpointName(r.endpoint)) on \(Self.interfaces(r))")
                case .removed(let r): Self.log("join", "browse: lost \(Self.endpointName(r.endpoint))")
                case .changed(_, let r, _): Self.log("join", "browse: changed \(Self.endpointName(r.endpoint)) on \(Self.interfaces(r))")
                case .identical: break
                @unknown default: break
                }
            }
            Self.log("join", "browse: \(seen.count) device(s) in range")
            self.lock.lock()
            self.endpoints = seen
            self.lock.unlock()
            found(seen.keys.sorted().map(NearbyPeer.init(id:)))
        }
        let failed = NWNearbyConnection.Once()
        let waiting = Waiting()
        let queue = self.queue
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            waiting.waiting = false
            Self.log("join", "browser: \(Self.describe(state))")
            switch state {
            case .ready:
                self?.setProblem(nil, .browsing)
                onReady()
            case .waiting(let error):
                // Waiting for the local network permission: the first prompt may still be up, so only a wait that
                // lasts past the grace is reported (not left to look for ever); the model then says the link is
                // unavailable and starts it again later.
                waiting.waiting = true
                waiting.since += 1
                let mark = waiting.since
                queue.asyncAfter(deadline: .now() + Self.waitingGrace) { [weak self, weak browser] in
                    guard waiting.waiting, waiting.since == mark, let self else { return }
                    let b = browser
                    Self.log("join", "browser: still waiting after \(Self.waitingGrace), counted as failed (\(error))")
                    self.classify(error: error, side: .browsing) {
                        Self.log("join", "browser: problem is \(String(describing: self.browsingProblem))")
                        b?.cancel()
                        failed.run { onFailure() }
                    }
                }
            case .failed(let error):
                let b = browser
                guard let me = self else { return }
                me.classify(error: error, side: .browsing) {
                    Self.log("join", "browser: problem is \(String(describing: me.browsingProblem))")
                    b?.cancel()
                    failed.run { onFailure() }
                }
            default:
                break
            }
        }
        browser.start(queue: queue)
        return Activity { browser.cancel() }
    }

    func open(_ peer: NearbyPeer) async throws -> any NearbyJoinConnection {
        guard let endpoint = endpoint(of: peer) else {
            Self.log("join", "connect: ...\(NearbyLog.short(peer.id)) is no longer in the browse results")
            throw NearbyTransportError.notFound
        }
        let started = ContinuousClock.now
        Self.log("join", "connect: opening ...\(NearbyLog.short(peer.id.components(separatedBy: "\u{1f}").first ?? peer.id))")
        let c = NWNearbyConnection(NWConnection(to: endpoint, using: Self.parameters(peerToPeer: mode == .bonjour)), side: "join")
        do {
            try await c.startOutgoing(on: queue)
        } catch {
            Self.log("join", "connect: failed after \(Self.ms(ContinuousClock.now - started)) ms: \(error)")
            throw error
        }
        Self.log("join", "connect: ready after \(Self.ms(ContinuousClock.now - started)) ms, \(Self.describe(c.connection.currentPath))")
        return c
    }

    static func ms(_ d: Duration) -> Int {
        let c = d.components
        return Int(c.seconds) * 1000 + Int(c.attoseconds / 1_000_000_000_000_000)
    }

    /// A service endpoint's instance name, cut to its last 8 characters.
    static func endpointName(_ endpoint: NWEndpoint) -> String {
        if case .service(let name, _, _, _) = endpoint { return "...\(NearbyLog.short(name))" }
        return "endpoint"
    }

    static func interfaces(_ result: NWBrowser.Result) -> String {
        result.interfaces.map { "\($0.type)" }.joined(separator: ",")
    }

    private func endpoint(of peer: NearbyPeer) -> NWEndpoint? {
        lock.lock()
        defer { lock.unlock() }
        return endpoints[peer.id]
    }
}

/// One `NWConnection` as a `NearbyJoinConnection`.
final class NWNearbyConnection: NearbyJoinConnection, @unchecked Sendable {
    let connection: NWConnection
    /// The nearby log's side for this end: `home` or `join`.
    let side: String

    init(_ connection: NWConnection, side: String = "link") {
        self.connection = connection
        self.side = side
    }

    /// How long an outgoing connection may stay in `.waiting` before it counts as failed. A connection to a Bonjour
    /// service over peer-to-peer Wi-Fi passes through `.waiting` while the link (AWDL) comes up and the name resolves, and
    /// goes on to `.ready` by itself: failing at the first `.waiting` gave up on every such attempt.
    static let connectGrace: DispatchTimeInterval = .seconds(8)

    /// The other end's address without a port or an interface scope (an incoming connection's `endpoint` is the remote one).
    var remoteHost: String? {
        let remote = connection.currentPath?.remoteEndpoint ?? connection.endpoint
        guard case .hostPort(let host, _) = remote else { return nil }
        let text: String
        switch host {
        case .ipv4(let address): text = "\(address)"
        case .ipv6(let address): text = "\(address)"
        case .name(let name, _): text = name
        @unknown default: return nil
        }
        let bare = text.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? text
        return bare.isEmpty ? nil : bare
    }

    /// An incoming connection: started, and canceled if it fails (a pending receive then ends).
    func startIncoming(on queue: DispatchQueue) {
        let side = self.side
        connection.stateUpdateHandler = { [connection] state in
            NWNearbyTransport.log(side, "incoming: \(state)")
            if case .failed = state { connection.cancel() }
        }
        connection.start(queue: queue)
    }

    /// An outgoing connection, once ready. One that waits for a path (no route to the peer) fails at once: the join
    /// screen tries again, rather than holding a connection that may never be.
    func startOutgoing(on queue: DispatchQueue) async throws {
        let once = Once()
        let side = self.side
        let graceStarted = WaitCounter()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            connection.stateUpdateHandler = { [connection] state in
                NWNearbyTransport.log(side, "outgoing: \(state), \(NWNearbyTransport.describe(connection.currentPath))")
                switch state {
                case .ready:
                    once.run { cont.resume() }
                case .failed(let error):
                    connection.cancel()
                    once.run { cont.resume(throwing: error) }
                case .waiting(let error):
                    // Not yet failed: the link may still come up (see `connectGrace`). The grace runs from the FIRST
                    // `.waiting` only: later state changes (waiting, preparing, waiting again) must not restart it, or a
                    // flapping path would hold the attempt open forever. A connection that is ready by then is left alone
                    // (`once` has run).
                    guard graceStarted.bump() == 1 else { break }
                    queue.asyncAfter(deadline: .now() + Self.connectGrace) { [connection] in
                        once.run {
                            NWNearbyTransport.log(side, "outgoing: still waiting after \(Self.connectGrace), giving up (\(error))")
                            connection.cancel()
                            cont.resume(throwing: error)
                        }
                    }
                case .cancelled:
                    once.run { cont.resume(throwing: NearbyJoinError.closed) }
                default:
                    break
                }
            }
            connection.viabilityUpdateHandler = { viable in NWNearbyTransport.log(side, "outgoing: viable=\(viable)") }
            connection.betterPathUpdateHandler = { better in NWNearbyTransport.log(side, "outgoing: betterPath=\(better)") }
            connection.start(queue: queue)
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    func receive(maximum: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, any Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: max(1, maximum)) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    cont.resume(returning: data)
                } else if let error {
                    cont.resume(throwing: error)
                } else {
                    // The end of the stream (isComplete), or nothing at all: the session reads it as the end.
                    _ = isComplete
                    cont.resume(returning: Data())
                }
            }
        }
    }

    func cancel() { connection.cancel() }

    /// At once, dropping what is unsent (a session torn down, or a peer that stopped reading).
    func abort() { connection.forceCancel() }

    /// Counts state changes, so a delayed check can tell whether the state it was set for still holds.
    final class WaitCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func bump() -> Int { lock.lock(); defer { lock.unlock() }; n += 1; return n }
        var current: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    /// Runs its body once (state handlers may report more than one final state).
    final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false

        func run(_ body: () -> Void) {
            lock.lock()
            let first = !done
            done = true
            lock.unlock()
            if first { body() }
        }
    }
}
