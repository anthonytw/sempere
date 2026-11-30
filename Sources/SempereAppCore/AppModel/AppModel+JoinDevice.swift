import Age
import Foundation
import Sempere
import SempereRender

// Joining and taking over (key-hierarchy design §6.2, §6.3; phase KH5). Joining by approval: this
// device makes its keys (the signing pair in the Secure Enclave), writes a join request into its copy, and shows
// six words and a QR code of its commitment; its runs carry the request to the targets and take home's approval
// (`joinIdentity`); the screen then shows the six reply words this device computes, and the user compares all six with
// home's and taps They Match (or types home's words, or scans its code); they check the vault against the root the reply
// names (`Vault.confirmJoin`). On home, Add Device lists each request with its six words and approves the one the user
// taps (`approveDevice(request:)`), or one found by the six words typed (or the QR code scanned), and shows the reply
// (docs/design/1.2-join-confirm.md). The takeover (a lost or stolen home, or a kit join) is signed with the recovery
// key, from the kit or the passphrase copy, with the devices the user keeps (`Vault.takeoverPlan`, `takeover`).

/// Where a join of the open (locked) vault stands on this device.
public enum JoinStage: Equatable, Sendable {
    /// The request is out: home types these words (or scans the code). The approval arrives with a sync.
    case waiting(words: [String], qr: String)
    /// Home approved: the screen shows the six reply words this device computes from the listed `vault.json`
    /// (docs/design/1.2-join-confirm.md §3.2), and the user compares all six with home's and taps "They Match", or
    /// types home's words or scans its code instead.
    case confirming(words: [String])

    /// Whether home approved and this device is to confirm.
    public var isConfirming: Bool {
        if case .confirming = self { return true }
        return false
    }
}

/// Home's reply after approving a device (design §6.2 step 3): six words, and a QR code of the vault, root and
/// frontier.
public struct JoinReply: Equatable, Sendable {
    public var deviceName: String
    public var words: [String]
    public var qr: String

    init(deviceName: String, words: [String], qr: String) {
        self.deviceName = deviceName
        self.words = words
        self.qr = qr
    }
}

/// "They Match" is not enabled until its words have been on screen for `delay` (docs/design/1.2-join-confirm.md §3.3), so
/// a double tap on arrival cannot confirm. The time is passed in, so tests run it on their own clock.
public struct MatchConfirmGate: Equatable, Sendable {
    /// What the screens wait before enabling the button, in seconds.
    public static let defaultDelay: TimeInterval = 1.5

    /// When the words first showed (nil: not yet).
    public var shownAt: Date?
    public var delay: TimeInterval

    public init(shownAt: Date? = nil, delay: TimeInterval = MatchConfirmGate.defaultDelay) {
        self.shownAt = shownAt
        self.delay = delay
    }

    /// The words showed (the first call counts; later ones do not move it).
    public mutating func shown(at now: Date) { if shownAt == nil { shownAt = now } }

    /// Whether the button may be pressed at `now`, with `busy` true while the owner check or an approval runs.
    public func isEnabled(at now: Date, busy: Bool = false) -> Bool {
        guard !busy, let shownAt else { return false }
        return now.timeIntervalSince(shownAt) >= delay
    }
}

extension JoinRequestLookout {
    /// Two or more requests are waiting (docs/design/1.2-join-confirm.md §3.5): Add Device says to approve only the one
    /// whose words match, as an attacker's requests may have pushed the real one out of a short list.
    public var warnsOfSeveral: Bool { requests.count >= 2 }
}

/// What Add Device found when it last looked (`lookForJoinRequests`): the requests in the copy after a sync of every
/// target, and whether a run left one arriving (listed by the target's provider, not delivered yet).
public struct JoinRequestLookout: Sendable {
    public var requests: [JoinRequest]
    public var arriving: Bool
    public var checked: Date

    public init(requests: [JoinRequest], arriving: Bool, checked: Date) {
        self.requests = requests
        self.arriving = arriving
        self.checked = checked
    }
}

/// Where this device's join request stands on its way out (the join screen; build 11, where an iPad's request seemed
/// never to reach the Mac): written into the copy, taken by a run into the sync target, then uploaded by the target's
/// provider (iCloud Drive) before another device can see it.
public enum JoinDelivery: Equatable, Sendable {
    /// No run has taken the request to a target since it was made.
    case sending
    /// A run put it into the target's folder, and its provider has not uploaded it yet (`ProviderUploads`).
    case waitingForUpload(iCloud: Bool)
    /// In the target: the device that manages devices finds it with its next sync.
    case sent
    /// The last run failed; the text is the session's.
    case problem(String)

    /// What one target's session says (`SyncSession`), for `judge`.
    public struct Target: Sendable {
        var lastAttempt: Date?
        var syncing: Bool
        var failure: String?
        var joinsError: Bool
        /// The run's report says the target holds the request (`SyncReport.joinsHeld`: put there by it or an earlier
        /// run, or listed there). A run that ended without an error but did not carry `joins/` (the folder still
        /// arriving, a run held back or cut short before it) is no evidence (TestFlight 1.1.0 (69)).
        var holdsRequest: Bool
        var providerPending: Int
        var viaICloud: Bool

        init(lastAttempt: Date?, syncing: Bool, failure: String?, joinsError: Bool, holdsRequest: Bool = false,
             providerPending: Int, viaICloud: Bool) {
            self.lastAttempt = lastAttempt
            self.syncing = syncing
            self.failure = failure
            self.joinsError = joinsError
            self.holdsRequest = holdsRequest
            self.providerPending = providerPending
            self.viaICloud = viaICloud
        }
    }

    /// The request was made at `requestedAt` (nil: unknown, any run counts). A target holds it once a run started
    /// after it ended without failing, without an error for `joins/`, and saying the target holds it.
    static func judge(requestedAt: Date?, targets: [Target]) -> JoinDelivery {
        let carried = targets.filter { t in
            guard let last = t.lastAttempt, !t.syncing, t.failure == nil, !t.joinsError, t.holdsRequest else { return false }
            return requestedAt.map { last >= $0 } ?? true
        }
        if carried.isEmpty {
            if let failed = targets.first(where: { $0.failure != nil && !$0.syncing })?.failure { return .problem(failed) }
            return .sending
        }
        if let waiting = carried.first(where: { $0.providerPending > 0 }) { return .waitingForUpload(iCloud: waiting.viaICloud) }
        return .sent
    }
}

/// What the join screen keeps of `JoinDelivery.judge`: while a run is in flight `judge` says `.sending`, and with a run every
/// ten seconds the line flipped between that and the settled message. The last settled state of this request stays on
/// screen until a run settles again; `.sending` shows only before any run has settled.
final class JoinDeliveryMemory: @unchecked Sendable {
    private let lock = NSLock()
    private var requestedAt: Date?
    private var settled: JoinDelivery?

    func show(_ current: JoinDelivery, requestedAt at: Date?) -> JoinDelivery {
        lock.withLock {
            if at != requestedAt { requestedAt = at; settled = nil }
            if current != .sending { settled = current }
            return settled ?? current
        }
    }
}

/// A takeover about to be signed (design §6.3): its candidates and what it drops.
public struct TakeoverDraft: Sendable {
    var recovery: MLKEM768X25519Identity
    /// The root to check the chain against: from the passphrase copy, the kit, or nil for a device that keeps a
    /// trust record of the vault.
    var root: Data?
    public var plan: Vault.TakeoverPlan
    /// Keys made for a device joining by the kit (nil: this device's own).
    var newKeys: DeviceKeys?

    init(recovery: MLKEM768X25519Identity, root: Data?, plan: Vault.TakeoverPlan, newKeys: DeviceKeys?) {
        self.recovery = recovery
        self.root = root
        self.plan = plan
        self.newKeys = newKeys
    }
}

extension AppModelCore {
    // MARK: - Joining (the new device)

    /// The six words and the code of this device's request for `vault` (computed from its keys).
    nonisolated static func joinCodes(_ keys: DeviceKeys, vaultId: UUID, kind: String) -> (words: [String], qr: String) {
        let request = keys.joinRequest(vaultId: vaultId, name: "", kind: kind)
        return (JoinCodes.words(request.commitment), request.qrText)
    }

    /// Starts this device's join of the open, locked vault: new keys (stored), the request written into the
    /// copy, the runs switched to taking the approval. Returns the stage to show.
    public func startJoin(store: any DeviceKeyStore) async throws -> JoinStage {
        guard let locked = vault, let url = vaultURL, phase == .locked else { throw ModelError.noVaultOpen }
        let keys = try store.generate()
        let kind = services.platform.deviceKind, name = services.platform.deviceName
        // The keys first: a request whose keys are not kept could never be confirmed (review of #88, M3).
        try await store.save(keys, for: locked.vaultId, vaultName: vaultName ?? "")
        do {
            _ = try await offMain { try Vault.writeJoinRequest(at: url, device: keys, name: name, kind: kind) }
        } catch {
            try? await store.delete(for: locked.vaultId)
            throw error
        }
        joinIdentity = keys.nativeIdentity
        // An earlier request of this device (it asked before and gave up without Cancel) is withdrawn now that the new
        // one is written: the new keys supersede it, and home is never left with a request nobody will confirm (build
        // 12). Not before: a failure above leaves the earlier join as it was (review of #124, note 1).
        let fresh = keys.joinRequest(vaultId: locked.vaultId, name: "", kind: "").fileName
        if let previous = joinRequestedFile(locked.vaultId), previous != fresh {
            try? FileManager.default.removeItem(at: url.appendingPathComponent("joins").appendingPathComponent(previous))
        }
        setJoinRequested(keys, vaultID: locked.vaultId)
        // A run going (staging a large iCloud vault's files, say) is stopped: the request goes out now, not after it.
        syncSessions.forEach { $0.interruptRun(); $0.demand() }
        let codes = Self.joinCodes(keys, vaultId: locked.vaultId, kind: kind)
        return .waiting(words: codes.words, qr: codes.qr)
    }

    // MARK: - The join-requested marker (re-check of #88, stray)

    /// This device asked to join `vaultID` with `keys` and has neither confirmed nor given up: while it is set, a
    /// copy without the request file (home took it with its approval, which has not arrived) still counts as
    /// waiting, never as keys to forget. Kept as the keys' fingerprint and the time of the request.
    func setJoinRequested(_ keys: DeviceKeys, vaultID: UUID, at date: Date = Date()) {
        deviceMemory.set("\(Self.idText(keys.fingerprint)) \(RFC3339.string(date))", forKey: Self.joinRequestedKey(vaultID))
    }

    func clearJoinRequested(_ vaultID: UUID) {
        deviceMemory.removeObject(forKey: Self.joinRequestedKey(vaultID))
    }

    /// The marker of `keys`' join of `vaultID`.
    enum JoinMarker: Equatable { case none, open, lapsed }

    /// The marker lapses once home has deleted the request, which it does `joinRequestLifetime` after the request
    /// (design §6.2; second re-check of #88): the join is over, and the device is told to join again.
    func joinRequested(_ keys: DeviceKeys, vaultID: UUID, now: Date = Date()) -> JoinMarker {
        guard let text = deviceMemory.string(forKey: Self.joinRequestedKey(vaultID)) else { return .none }
        let parts = text.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.first == Self.idText(keys.fingerprint) else { return .none }
        guard parts.count == 2, let date = RFC3339.parse(parts[1]) else { return .lapsed }
        return now.timeIntervalSince(date) > Self.joinRequestLifetime ? .lapsed : .open
    }

    /// The file name of the request this device's open join of `vaultID` wrote (from its marker: the keys'
    /// fingerprint names the file, `JoinRequest.fileName`); nil without one.
    public func joinRequestedFile(_ vaultID: UUID) -> String? {
        guard let text = deviceMemory.string(forKey: Self.joinRequestedKey(vaultID)),
              let fingerprint = text.split(separator: " ").first, fingerprint.count >= 8 else { return nil }
        let name = "\(fingerprint.prefix(8)).join.json"
        return Vault.isJoinRequestName(name) ? name : nil
    }

    /// When this device asked to join `vaultID` (its marker), whatever keys asked.
    func joinRequestedAt(_ vaultID: UUID) -> Date? {
        guard let text = deviceMemory.string(forKey: Self.joinRequestedKey(vaultID)) else { return nil }
        let parts = text.split(separator: " ", maxSplits: 1).map(String.init)
        return parts.count == 2 ? RFC3339.parse(parts[1]) : nil
    }

    /// Where this device's join request of the open vault stands on its way to the other devices (the join screen).
    public var joinDelivery: JoinDelivery {
        let requestedAt = vault.flatMap { joinRequestedAt($0.vaultId) }
        let file = vault.flatMap { joinRequestedFile($0.vaultId) }
        let judged = JoinDelivery.judge(requestedAt: requestedAt, targets: syncSessions.map { s in
            let held = s.lastJoinsHeld ?? []
            return JoinDelivery.Target(lastAttempt: s.schedule.lastAttempt, syncing: s.isSyncing, failure: s.failure,
                                joinsError: s.lastReport?.errors.contains { $0.path.hasPrefix("joins") } == true,
                                holdsRequest: file.map { held.contains($0) } ?? !held.isEmpty,
                                providerPending: s.providerPending, viaICloud: s.uploadsViaICloud)
        })
        return joinDeliveryMemory.show(judged, requestedAt: requestedAt)
    }

    /// How long home keeps a join request before it deletes it (design §6.2; `SyncEngine`'s rule).
    nonisolated static var joinRequestLifetime: TimeInterval { 7 * 86_400 }

    nonisolated static func joinRequestedKey(_ vaultID: UUID) -> String {
        "Sempere.joinRequested.\(vaultID.uuidString.lowercased())"
    }

    /// Where this device's keys stand in the open, locked vault.
    enum JoinCheck: Equatable {
        /// Listed and confirmed: they unlock it.
        case member
        case stage(JoinStage)
        /// Not listed, no request of them in the copy, and no join of them asked for here and still open: keys a
        /// join cannot go on with (a failed kit join, a request home deleted). They are offered to be forgotten
        /// (review of #88, S3).
        case stray
        /// Not listed, no request in the copy, and this device's request is older than home keeps one: home deleted
        /// it. The device joins again (second re-check of #88).
        case expired
    }

    /// Where this device's join of the open, locked vault stands, from its keys: a member when the vault lists the
    /// keys and this device confirmed it, `.confirming` when listed but not confirmed yet, `.waiting` while its
    /// request is in the copy or its join is still open here (`joinRequested`) (the runs then keep looking for the approval), else stray.
    func joinStage(_ keys: DeviceKeys) async -> JoinCheck {
        guard let locked = vault, let url = vaultURL else { return .member }
        let trust = self.trust
        let listed = locked.manifest.devices.contains { $0.key == keys.key }
        if listed {
            // The words are computed only here, from the vault.json read and found to list this device.
            let words = await Task.detached(priority: .userInitiated) { () -> [String]? in
                guard let v = try? Vault.open(at: url, identities: [keys.nativeIdentity], signing: keys.signing, trust: trust),
                      v.listStatus.problem?.reason == .rootUnconfirmed else { return nil }
                return try? v.joinReplyWords()
            }.value
            return words.map { .stage(.confirming(words: $0)) } ?? .member
        }
        let request = url.appendingPathComponent("joins").appendingPathComponent(
            keys.joinRequest(vaultId: locked.vaultId, name: "", kind: "").fileName)
        // No request in the copy: home may have taken it with an approval this copy has not received yet, until
        // home would have deleted it anyway.
        if !FileManager.default.fileExists(atPath: request.path) {
            switch joinRequested(keys, vaultID: locked.vaultId) {
            case .none: return .stray
            case .lapsed: return .expired
            case .open: break
            }
        }
        joinIdentity = keys.nativeIdentity
        let codes = Self.joinCodes(keys, vaultId: locked.vaultId, kind: services.platform.deviceKind)
        return .stage(.waiting(words: codes.words, qr: codes.qr))
    }

    /// The joining device asks its targets for home's approval (the join screen, every `joinLookInterval`): a run going is stopped and
    /// each target makes one bounded run, so a long keyless pull or staging run does not hold the approval back.
    public func askForApprovalNow() async {
        await syncAllTargetsForJoinCheck()
    }

    /// The open vault's `vault.json` as on disk now (a run may have taken the approval since it opened).
    public func refreshLockedManifest() async {
        guard phase == .locked, let url = vaultURL, let gen = Optional(generation) else { return }
        guard let fresh = try? await offMain({ try Vault.open(at: url) }), generation == gen, phase == .locked else { return }
        replaceLockedVault(fresh)
    }

    /// Confirms the join with home's six reply words (design §6.2 step 4): checks them against this device's
    /// commitment, the vault's root and frontier, saves the trust record, then unlocks.
    public func confirmJoin(words: [String], keys: DeviceKeys) async throws {
        guard let url = vaultURL else { throw ModelError.noVaultOpen }
        let trust = self.trust
        try await offMain {
            var v = try Vault.open(at: url, identities: [keys.nativeIdentity], signing: keys.signing, trust: trust)
            try v.confirmJoin(words: words)
        }
        stopNearbyJoin()
        joinIdentity = nil
        if let id = vault?.vaultId { clearJoinRequested(id) }
        try await unlock(device: keys, awaitNotes: false)
    }

    /// The six reply words a scanned reply code stands for (design §6.2 step 4): the code names the vault, its
    /// root and home's frontier, and the words are computed from them with this device's commitment, so they
    /// check exactly what typed words check. Nil for a code of another vault.
    public func replyWords(fromQR text: String, keys: DeviceKeys) -> [String]? {
        guard let vault, let r = JoinCodes.parseReplyQR(text), r.vaultId == vault.vaultId else { return nil }
        let kind = vault.manifest.devices.first { $0.key == keys.key }?.kind ?? services.platform.deviceKind
        let c = JoinRequest.commitment(vaultId: vault.vaultId, key: keys.key, sign: keys.sign, kind: kind)
        return JoinCodes.words(JoinCodes.reply(vaultId: vault.vaultId, commitment: c, root: r.root, frontier: r.frontier))
    }

    /// Gives a join up: the request and this device's keys for the vault go.
    public func cancelJoin(store: any DeviceKeyStore) async {
        stopNearbyJoin()
        guard let locked = vault else { return }
        if let url = vaultURL, let keys = try? await store.keys(for: locked.vaultId, reason: .withdrawJoin) {
            let file = url.appendingPathComponent("joins").appendingPathComponent(
                keys.joinRequest(vaultId: locked.vaultId, name: "", kind: "").fileName)
            try? FileManager.default.removeItem(at: file)
        }
        // By the marker too, without the keys (a Keychain read that failed): the request is withdrawn either way.
        if let url = vaultURL, let file = joinRequestedFile(locked.vaultId) {
            try? FileManager.default.removeItem(at: url.appendingPathComponent("joins").appendingPathComponent(file))
        }
        try? await store.delete(for: locked.vaultId)
        clearJoinRequested(locked.vaultId)
        joinIdentity = nil
        // The withdrawal goes out with the next run: the targets drop the request (one side deleted it since both
        // held it), so home never waits on it (build 12).
        syncSessions.forEach { $0.demand() }
    }

    // MARK: - Declining (home)

    /// Declines a waiting request (Add Device's Decline, `sempere devices decline`): deleted from the copy under the
    /// vault's write lock when the file under its name is this request (by commitment, `Vault.declineJoinRequest`); the
    /// next runs delete it on the targets. One that came nearby is forgotten, and its session told.
    public func declineJoinRequest(_ request: JoinRequest) async throws {
        guard let current = vault, phase == .unlocked else { throw KeyError.notUnlocked }
        try requireWritableVault()
        let lock = vaultWriteLock
        _ = try await offMain { try Self.withWriteLock(lock) { try current.declineJoinRequest(request) } }
        nearbyDeclined(request)
        syncSessions.forEach { $0.demand() }
    }

    // MARK: - Approving (home)

    /// The requests that came nearby while Add Device shows (`nearbyRequests`, first) and those waiting in the open
    /// vault's `joins/`, readable, of this vault and of a key the vault does not list yet, one per commitment (a file
    /// under a nearby request's name but of other keys is listed beside it, never in its place), at most `limit`
    /// (their names are storage's to choose: shown, never trusted), read off the main actor.
    public func pendingJoinRequests(limit: Int = 20) async -> [JoinRequest] {
        guard let vault else { return [] }
        let nearby = nearbyRequests
        return await Task.detached(priority: .userInitiated) {
            let listed = Set(vault.manifest.keys.map(\.key))
            var seen = Set<Data>()
            let all = (nearby + vault.joinRequests().compactMap(\.request)).filter {
                $0.vaultId == vault.vaultId && !listed.contains($0.key) && seen.insert($0.commitment).inserted
            }
            return Array(all.prefix(limit))
        }.value
    }

    /// Add Device's look for requests (build 11: a request iCloud Drive delivered after the sheet opened was never
    /// seen, and typed words matched only what the copy held then): every target of the open vault is synced now,
    /// then the copy's `joins/` is read.
    public func lookForJoinRequests() async -> JoinRequestLookout {
        await syncAllTargetsForJoinCheck()
        let requests = await pendingJoinRequests()
        return JoinRequestLookout(requests: requests, arriving: joinRequestArriving, checked: Date())
    }

    /// The last run of a target of the open vault left a join request (or the `joins/` folder) arriving: the
    /// target's provider (iCloud Drive) listed it but has not delivered its bytes yet.
    var joinRequestArriving: Bool {
        syncSessions.contains { s in
            s.lastReport?.arriving.contains { $0.path.hasPrefix(Self.joinsPrefix) } == true
        }
    }

    /// Where join requests are in a vault and in a target (`format.md` §15.12), as sync reports name them.
    nonisolated static var joinsPrefix: String { "joins/" }

    /// Whether the copy holds the request six typed words (or a scanned code) name, read off the main actor: Add
    /// Device approves them again once their request has arrived.
    public func hasJoinRequest(words: [String]?, qr: String?) async -> Bool {
        guard let vault else { return false }
        let nearby = nearbyRequests
        return await Task.detached(priority: .userInitiated) { Self.findJoinRequest(vault, nearby, words, qr) != nil }.value
    }

    /// The request `words` or `qr` names (by its commitment): one that came nearby, else one in the copy's `joins/`.
    nonisolated static func findJoinRequest(_ vault: Vault, _ nearby: [JoinRequest], _ words: [String]?, _ qr: String?) -> JoinRequest? {
        Vault.joinRequest(in: nearby, vaultId: vault.vaultId, words: words, qr: qr) ?? vault.joinRequest(words: words, qr: qr)
    }

    /// Approves the request whose commitment `words` (typed) or `qr` (scanned) gives (design §6.2 step 2), after
    /// the device owner proves they are there; returns the reply to show. Under the vault's write lock.
    ///
    /// A request not in the copy yet is looked for once more after syncing every target: the new device's request
    /// travels through them, and a provider such as iCloud Drive may deliver it only after the last run. Still
    /// missing, it throws `requestArriving` when a run left a request arriving, else `noMatchingRequest`.
    ///
    /// `proceed` is asked after each wait (the sync, the owner check): false (the sheet was closed) stops it with
    /// `CancellationError` before anything is written.
    public func approveDevice(words: [String]?, qr: String?, replacing: [String] = [],
                              proceed: () -> Bool = { true }) async throws -> JoinReply {
        guard let first = vault, phase == .unlocked else { throw KeyError.notUnlocked }
        try requireWritableVault()
        var start = first
        // The copy's requests, and the one a device nearby sent (docs/design/nearby-join.md), which needs no sync.
        let nearby = nearbyRequests
        var found = await Task.detached(priority: .userInitiated) { Self.findJoinRequest(first, nearby, words, qr) }.value
        guard proceed() else { throw CancellationError() }
        let synced = found == nil && !syncSessions.isEmpty
        if synced {
            await syncAllTargetsForJoinCheck()
            guard proceed() else { throw CancellationError() }
            guard let again = vault, phase == .unlocked, again.vaultId == first.vaultId else { throw KeyError.notUnlocked }
            // The run may have taken a vault.json that makes this device read-only or not home (review of #117, N1).
            try requireWritableVault()
            start = again
            let nearbyNow = nearbyRequests
            found = await Task.detached(priority: .userInitiated) { Self.findJoinRequest(again, nearbyNow, words, qr) }.value
            guard proceed() else { throw CancellationError() }
        }
        guard let request = found else {
            if joinRequestArriving { throw DeviceJoinError.requestArriving }
            // With no target nothing can arrive: no word of syncs or iCloud Drive then.
            throw synced ? DeviceJoinError.requestNotArrived : DeviceJoinError.noMatchingRequest
        }
        return try await approveFound(request, start: start, replacing: replacing, proceed: proceed)
    }

    /// Approves a request the model listed (Add Device's "They Match", docs/design/1.2-join-confirm.md §3.1): the tap
    /// names the request by its commitment, never by a file name. The request must still be one the model holds (one
    /// that came nearby, or one in the copy's `joins/`, the commitment's own); else `noMatchingRequest`. From there it
    /// is `approveDevice(words:qr:)` after the lookup: owner check, write lock, same refusals.
    public func approveDevice(request: JoinRequest, replacing: [String] = [],
                              proceed: () -> Bool = { true }) async throws -> JoinReply {
        guard let first = vault, phase == .unlocked else { throw KeyError.notUnlocked }
        try requireWritableVault()
        let nearby = nearbyRequests
        let commitment = request.commitment
        let held = await Task.detached(priority: .userInitiated) { () -> JoinRequest? in
            (nearby + first.joinRequests().compactMap(\.request))
                .first { $0.vaultId == first.vaultId && $0.commitment == commitment }
        }.value
        guard proceed() else { throw CancellationError() }
        guard let listed = held else { throw DeviceJoinError.noMatchingRequest }
        return try await approveFound(listed, start: first, replacing: replacing, proceed: proceed)
    }

    /// The part both approvals share: the owner check, then the approval under the write lock.
    private func approveFound(_ request: JoinRequest, start first: Vault, replacing: [String],
                              proceed: () -> Bool) async throws -> JoinReply {
        try await ownerAuthenticator.authenticate(reason: .approveDevice)
        guard proceed() else { throw CancellationError() }
        guard vault?.vaultId == first.vaultId, phase == .unlocked else { throw KeyError.notUnlocked }
        try requireWritableVault()
        var start = first
        // A device that joins again replaces its old entry (TestFlight 121: two devices of one name). The owner has asked for
        // this approval (the words, or "They Match"); the old entries go in the same step: the ones the owner named
        // (`replacing`), and the ones that said they left with their own signature and look like this request.
        // Never by name alone: an entry that did not say it left, and was not named, stays.
        let old = first.replacedDevices(by: request, named: replacing)
        if !old.isEmpty {
            _ = try await performDeviceChange { v in try v.removeDevices(old) }
            guard let reopened = vault, phase == .unlocked, reopened.vaultId == first.vaultId else { throw KeyError.notUnlocked }
            start = reopened
        }
        let gen = generation
        let lock = vaultWriteLock
        let approving = start
        let next: Vault, reply: [String]
        do {
            (next, reply) = try await offMain { () throws -> (Vault, [String]) in
                var v = approving
                let reply = try Self.withWriteLock(lock) { try v.approveDevice(request) }
                return (v, reply)
            }
            try ensureCurrent(gen)
        } catch {
            // The old entries are gone already: say so, so the owner approves the request again.
            if !old.isEmpty, !(error is CancellationError) {
                throw DeviceJoinError.replacedButNotApproved("\(error)")
            }
            throw error
        }
        adoptReopened(next)
        // A device that sent this request nearby gets the approval over the link now; the targets get it with the runs.
        nearbyApproved(request)
        // The approval goes out now, not after the run going (a first upload of a large vault can take hours): that run is stopped
        // between files and each target makes one bounded run, which sends `vault.json` early. Not awaited: the reply shows at once.
        let approvedAt = Date()
        Task { [weak self] in await self?.syncAllTargetsForJoinCheck(since: approvedAt) }
        return JoinReply(deviceName: DeviceName.display(request.name), words: reply,
                         qr: JoinCodes.replyQR(vaultId: next.vaultId, root: next.root, frontier: next.manifest.epochId))
    }

    // MARK: - Leaving (a device that deletes the vault tells home)

    /// How long `announceLeaving` waits for the targets before it gives up and lets the deletion go on.
    nonisolated static var leaveAnnouncementTimeout: Duration { .seconds(20) }

    /// Called before this device deletes its copy of the store vault `vaultID`: when this device is a listed device of it
    /// that is not home, writes the signed leave notice into the copy (`Vault.writeLeaveNotice`) and syncs the vault's
    /// targets once, bounded, so home learns it left (its list shows it, and a join from the same device replaces the old
    /// entry). Best effort and silent: no keys (Face ID refused), a copy that does not list this device, home itself, a
    /// target that cannot be reached: nothing breaks, the deletion goes on, and home's list keeps the device until the
    /// owner removes it by hand.
    public func announceLeaving(_ vaultID: UUID, store: any DeviceKeyStore) async {
        // Everything that decides it is read without a prompt first (the copy's list, this device's fingerprint, whether
        // the copy can be removed at all): Face ID is asked only for a notice that will be written and sent.
        guard let entry = syncStore.entry(id: vaultID), let mine = await store.fingerprint(for: vaultID),
              syncStore.canRemove(vaultID) else { return }
        let url = entry.url
        let listed = (try? await offMain { () -> Bool in
            guard let m = (try? Vault.open(at: url))?.manifest else { return false }
            return m.home != mine && m.devices.contains { $0.fingerprint == mine }
        }) ?? false
        guard listed, let keys = try? await store.keys(for: vaultID, reason: .leaveVault(vaultName: entry.name)) else { return }
        let writeLock = syncStore.writeLock(for: vaultID)
        let wrote = (try? await offMain { (try? Vault.writeLeaveNotice(at: url, device: keys, lock: writeLock)) != nil }) ?? false
        guard wrote else { return }
        let sessions = syncCoordinator.sessions(of: vaultID)
        guard !sessions.isEmpty else { return }
        let runs = sessions.map { s in Task { _ = await s.syncForJoinCheck() } }
        let timer = Task { try? await Task.sleep(for: Self.leaveAnnouncementTimeout); sessions.forEach { $0.interruptRun() } }
        for run in runs { await run.value }
        timer.cancel()
    }

    /// Whether removing `location` takes the vault's last place on this device (no other sync target of it is left): only
    /// then does the device leave the vault, and only then does it say so (`announceLeaving`).
    public func removesLastPlace(of location: WebDAVLocation) -> Bool {
        guard let vault = UUID(uuidString: location.vaultId) else { return false }
        return syncStore.targets.targets(of: vault).allSatisfy { $0.id == location.id }
    }

    /// A listed device that looks like a join request (its name and kind), for Add Device's "already in this vault".
    public struct ExistingDevice: Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String
        /// It signed a notice that it left.
        public var hasLeft: Bool
    }

    /// The listed devices `request` may be a second life of, read from the open vault; empty when none, or when this
    /// device is not home.
    public func existingDevices(like request: JoinRequest) -> [ExistingDevice] {
        guard let vault, vault.isHome else { return [] }
        let left = Set(vault.leftDevices().map(\.fingerprint))
        return vault.listedDevices(like: request).map {
            ExistingDevice(id: $0.id ?? "", name: DeviceName.display($0.name), hasLeft: left.contains($0.fingerprint))
        }
    }

    // MARK: - Takeover (design §5.6 rule 3, §6.3)

    /// The recovery key and root from what the user gave: the passphrase of the vault's passphrase copy (which
    /// carries the root), or the kit's key text with its root (16 groups typed, or the root QR scanned).
    public func recoveryForTakeover(keyText: String?, rootText: String?, passphrase: String?) async throws
        -> (identity: MLKEM768X25519Identity, root: Data?) {
        guard let current = vault else { throw ModelError.noVaultOpen }
        if let passphrase, !passphrase.isEmpty {
            let copy = try await offMain { try current.openPassphraseCopy(passphrase: passphrase) }
            return (copy.identity, copy.root)
        }
        guard let keyText, case .mlkem768x25519(let pq)? = try? IdentityFile.parse(keyText) else {
            throw DeviceJoinError.notARecoveryKey
        }
        var root: Data?
        if let rootText, !rootText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let qr = KitRecovery.parseRootQR(rootText) {
                guard qr.vaultId == current.vaultId else { throw DeviceJoinError.otherVaultsRoot }
                root = qr.root
            } else {
                guard let typed = KitRecovery.parseRootText(rootText) else { throw DeviceJoinError.rootUnreadable }
                root = typed
            }
        }
        return (pq, root)
    }

    /// The takeover's plan: its parent, the devices to pick from (the current list checked, devices a later epoch
    /// removed unchecked) and the epochs it drops. A device with keys for the vault takes over as itself; one
    /// without (a kit join) gets new keys, stored once the takeover is written.
    public func planTakeover(recovery: MLKEM768X25519Identity, root: Data?, store: any DeviceKeyStore) async throws -> TakeoverDraft {
        guard let current = vault, let url = vaultURL else { throw ModelError.noVaultOpen }
        let own: DeviceKeys?
        if phase == .unlocked, let mine = unlockKeys.device {
            own = mine
        } else if await store.hasKeys(for: current.vaultId) {
            own = try await store.keys(for: current.vaultId, reason: .takeover)
        } else {
            own = nil
        }
        let keys = try own ?? store.generate()
        let trust = self.trust
        // A device with no record of the vault needs the root (design §4.3 step 4).
        let hasRecord = ((try? trust?.record(for: current.vaultId)) ?? nil) != nil
        if !hasRecord, root == nil { throw DeviceJoinError.rootNeeded }
        let plan = try await offMain { try Vault.takeoverPlan(at: url, device: keys, recovery: recovery, trust: trust, root: root) }
        return TakeoverDraft(recovery: recovery, root: root, plan: plan, newKeys: own == nil ? keys : nil)
    }

    /// Signs the takeover with the devices in `keep` (design §6.3): this device becomes home. The vault opens
    /// (again) under the new epoch; a kit join's new keys are stored first.
    public func takeOver(_ draft: TakeoverDraft, keep: Set<Data>, store: any DeviceKeyStore) async throws -> EpochChangeReport {
        guard let current = vault, let url = vaultURL else { throw ModelError.noVaultOpen }
        let keys: DeviceKeys
        if let fresh = draft.newKeys {
            try await store.save(fresh, for: current.vaultId, vaultName: vaultName ?? "")
            keys = fresh
        } else if let mine = unlockKeys.device {
            keys = mine
        } else {
            keys = try await store.keys(for: current.vaultId, reason: .takeover)
        }
        if phase == .unlocked { _ = await syncBeforeDeviceChange() }
        isChangingKeys = true
        defer { isChangingKeys = false }
        await editGate.acquire()
        defer { editGate.release() }
        try? await openEditor(for: nil)
        await closeWindowEditors()
        let trust = self.trust, stores = writeStores, root = draft.root, recovery = draft.recovery
        let name = services.platform.deviceName, kind = services.platform.deviceKind
        let next: Vault, report: EpochChangeReport
        do {
            (next, report) = try await offMain {
                try Vault.takeover(at: url, device: keys, recovery: recovery, keep: keep, name: name, kind: kind, trust: trust,
                                   root: root, ledger: stores?.ledger(for: current.vaultId), setAside: stores?.setAside)
            }
        } catch {
            // A kit join that did not happen leaves no keys behind (review of #88, S3).
            if draft.newKeys != nil { try? await store.delete(for: current.vaultId) }
            throw error
        }
        // The takeover was this device's: acknowledged (by id, as `applyTakeovers` keeps them), never alerted.
        let ackKey = Self.takeoverAckKey(next.vaultId)
        let acknowledged = ((deviceMemory.object(forKey: ackKey) as? [String]) ?? []) + [Self.idText(next.manifest.epochId)]
        deviceMemory.set(Array(acknowledged.suffix(Self.acknowledgedTakeoversLimit)), forKey: ackKey)
        clearJoinRequested(next.vaultId)
        isChangingKeys = false
        if phase == .unlocked {
            adoptReopened(next)
            syncSessions.forEach { $0.demand() }
        } else {
            try await unlock(device: keys, awaitNotes: false)
        }
        return report
    }
}
