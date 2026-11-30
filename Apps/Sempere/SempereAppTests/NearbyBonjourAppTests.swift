import Foundation
import Network
import Sempere
import SempereAppCore
import Testing
@testable import SempereApp

/// The nearby link over real Bonjour (`NWNearbyTransport(mode: .bonjour)`), the code a device runs, on this machine: one
/// transport advertises `NearbyJoin.serviceType` (a real `NWListener` registering with mDNSResponder), another browses for
/// it (a real `NWBrowser`), resolves and connects to the service endpoint (a real `NWConnection`), and the package's
/// sessions run a whole join over it (hello, proof, request, sealed reply). Only what needs two devices is missing: the
/// peer-to-peer Wi-Fi (AWDL) link and the Local Network prompt of a real iPhone or iPad (`scripts/nearby-test.sh` says what
/// this proves and what it cannot).
///
/// Opt-in (`SEMPERE_NEARBY_BONJOUR=1`, which `scripts/nearby-test.sh` sets): it needs mDNS and the local network, which the
/// PR gate's hosted runners do not promise. On a failure the test prints the nearby log, which says where the link stopped.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)), .enabled(if: ProcessInfo.processInfo.environment["SEMPERE_NEARBY_BONJOUR"] == "1"))
struct NearbyBonjourAppTests {
    struct Stopped: Error, CustomStringConvertible {
        let description: String
    }

    /// The log, as the failure's message.
    static func fail(_ why: String) -> Stopped {
        Stopped(description: why + "\n" + NearbyLog.shared.export())
    }

    @Test func aWholeJoinRunsOverBonjour() async throws {
        NearbyLog.shared.clear()
        let home = NWNearbyTransport(mode: .bonjour), joiner = NWNearbyTransport(mode: .bonjour)
        let incoming = AsyncStream<any NearbyJoinConnection>.makeStream()
        let ready = AsyncStream<Void>.makeStream()
        let ad = try home.advertise(accept: { incoming.continuation.yield($0) }, onReady: { ready.continuation.yield() },
                                    onFailure: { incoming.continuation.finish(); ready.continuation.finish() })
        let peers = AsyncStream<[NearbyPeer]>.makeStream()
        let browsing = joiner.browse(found: { peers.continuation.yield($0) }, onFailure: { peers.continuation.finish() })
        let stop: @Sendable () -> Void = {
            browsing.stop(); ad.stop()
            incoming.continuation.finish(); peers.continuation.finish(); ready.continuation.finish()
        }
        defer { stop() }
        // Every wait below is bounded: past the limit the streams end.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(45))
            stop()
        }
        defer { watchdog.cancel() }

        var listening = false
        for await _ in ready.stream { listening = true; break }
        guard listening else { throw Self.fail("the listener did not come up (advertising problem: \(String(describing: home.advertisingProblem)))") }

        var peer: NearbyPeer?
        for await list in peers.stream {
            if let p = list.first { peer = p; break }
        }
        guard let peer else { throw Self.fail("the browser saw no advertisement within 45 s (browsing problem: \(String(describing: joiner.browsingProblem)))") }

        let (keys, raw, vaultId) = try NearbyTransportAppTests.request()
        let record = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let nonce = NearbyJoin.randomBytes(32)
        let quick = NearbyJoin.Timeouts(handshake: .seconds(10), session: .seconds(20), request: .seconds(15))

        // Home: accepts the connection and runs the approver.
        let approver = Task.detached { () -> NearbyApprover.Ending in
            var connection: (any NearbyJoinConnection)?
            for await c in incoming.stream { connection = c; break }
            guard let connection else { throw Stopped(description: "no connection arrived at home") }
            return try await NearbyApprover.run(on: connection, vaultId: vaultId, timeouts: quick, received: { request, _, sessionNonce in
                let reply = NearbyJoinReply(nonce: sessionNonce, commitment: request.commitment, manifest: Data("{}".utf8),
                                            recordName: "2-0123456789abcdef.epoch.age", record: record)
                return (try? reply.seal(to: request.key)).map { .reply($0) } ?? .refuse(.malformed)
            }, outcome: { .refuse(.closed) })
        }
        let outcome: NearbyJoiner.Outcome
        do {
            let connection = try await joiner.open(peer)
            outcome = try await NearbyJoiner.run(on: connection, request: raw, nonce: nonce, identity: keys.nativeIdentity, timeouts: quick)
        } catch {
            throw Self.fail("the join failed: \(error)")
        }
        #expect(try await approver.value == .replied)
        guard case .reply(let reply) = outcome else { throw Self.fail("not an approval: \(outcome)") }
        #expect(reply.nonce == nonce)
        #expect(reply.record == record)
        // The log tells both sides' story (what the owner would copy off a device).
        let log = NearbyLog.shared.export()
        for part in ["advertise: registered", "browse: found", "connect: ready"] {
            #expect(log.contains(part), "the nearby log lacks \"\(part)\":\n\(log)")
        }
        print(log)
    }
}
