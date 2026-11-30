import Crypto
import Foundation
import Sempere

// MARK: - Device changes over sync (docs/design/key-hierarchy.md §4.3, §5.2–§5.5, §8.2; phase KH4)
//
// - `epochs/`: write-once records, the union of both sides, pushed by every device that holds one to every
//   target it syncs (a withheld record comes back). Synced before `vault.json`, so a later epoch's record is
//   usually here when its `vault.json` is judged. Never deleted. A received record is checked for its shape
//   only: it counts once a `vault.json` names it with its hash.
// - `vault.json` of another epoch: judged by `Vault.judgeIncoming` (the chain, the precedence rule), never by
//   which side changed since the last run. A later epoch this device follows is taken, the vault reopened,
//   pinned and caught up (§5.4); one it cannot verify yet is remembered (a sighting) and the run uploads
//   nothing new (J5b), on every target, until it is verified; one that does not list this device makes it
//   unlisted (§5.5): it uploads nothing and keeps pulling `vault.json` and `epochs/`; when this device's own
//   is the later one, it replaces the target's.
// - Received files under an earlier key that the acceptance rule does not take are set aside, never placed or
//   quarantined; files whose key's record has not arrived are pending (not placed, fetched again once a record
//   or `vault.json` arrives).
// - An accepted copy replaces an unaccepted copy of the same path (§5.4 step 4), on either side, after the
//   unaccepted one is set aside on this device; never an accepted one, and only under a strong version tag.
// - `joins/`: the union, and a request one side deleted since both held it (home approved or expired it) is
//   deleted on the other. Home deletes requests 7 days after it first saw them (its own clock, `joinsSeen`)
//   and those of listed keys.
// - `keys/`: the union, except passphrase copies whose fingerprint neither `vault.json` names: deleted on the
//   target by a device whose verified epoch is at least the target's, never brought back (§8.2).

/// Test-only switches that break one safeguard of the engine each (`EpochInterleavingTests` requires each to
/// break its own invariant of design §11.2).
enum SyncEpochMutation: Hashable, Sendable, CaseIterable {
    /// J5b: a run that waits for a device change still uploads.
    case uploadWhileWaiting
    /// J1: an uploaded file's ledger entry is dropped (as if the target kept it for good).
    case pruneLedgerOnUpload
    /// J5b (review of #86, M2): a held run still syncs `settings.age`.
    case syncSettingsWhileHeld
    /// J4 (review of #86, M1): records are taken by name (no hash checks on receipt, on the target or here).
    case recordByNameOnly
    /// J1 (M3): a detached sighting never lapses, so storage holds a device back for good.
    case sightingsNeverLapse
    /// Review of #88, M1: a keyless run (a joining device) uploads its `vault.json`, so a forged approval taken from
    /// one target spreads to another.
    case keylessUploadsManifest
    /// Review of #90 (S2): a device that asked to join and has not confirmed uploads what its copy holds, not only its
    /// join request (`HoldGate.joining` off).
    case joinerUploadsEverything
}

extension SyncEngine {
    /// The active `SyncEpochMutation`s (tests only).
    nonisolated(unsafe) static var epochMutations: Set<SyncEpochMutation> = []

    /// How long a device's `synced` time (design §5.5) may age before a complete two-way run writes it again:
    /// each write is an upload to every target, so not on every run.
    static let syncedInterval: TimeInterval = 3600
    /// Join requests home first saw longer ago than this are deleted by home (design §6.2; offline audit P2).
    static let joinRequestLifetime: TimeInterval = 7 * 86_400

    // MARK: Holding back (J5b, unlisted)

    /// This run uploads nothing new: a later epoch this device cannot verify yet (`waiting`), or it is unlisted.
    func holdForEpoch(waiting: String? = nil, unlisted: String? = nil) {
        if let unlisted {
            epochStatus.unlisted = SyncReport.printable(unlisted)
            epochHold = "this device is not on the newest device list (design §5.5): \(unlisted) Nothing is uploaded; "
                + "vault.json and epochs/ are still pulled"
        } else if let waiting {
            epochStatus.waiting = SyncReport.printable(waiting)
            if epochHold == nil {
                epochHold = "waiting for a device change to be verified (design §4.3): \(waiting). Nothing new is uploaded "
                    + "until it is"
            }
        }
    }

    // MARK: epochs/

    func syncEpochRecords(remoteRoot: [String: RemoteEntry]) throws {
        defer { epochsDigest = localEpochsDigest() }
        // Until the target's records are known, no vault.json goes there (`push`).
        remoteEpochRecords = []
        let folder = Vault.epochsName
        let localDir = root.appendingPathComponent(folder, isDirectory: true)
        // A record a known vault.json names, held here with other bytes (junk planted under its name): set aside,
        // and fetched again (review of #86, M1).
        let expected = expectedRecordHashes()
        if !options.dryRun, !options.pushOnly {
            for name in try LocalFS.entries(localDir).filter(Vault.isEpochRecordFileName) {
                guard let hashes = expected[name], let mine = localRecordHash(name), !hashes.allows(mine) else { continue }
                try setAsideWrongRecord(name)
            }
        }
        // Records below a finished re-encryption open with keys from before it (KH6, J7): they go here, are never
        // pushed or fetched, and are deleted on the target below.
        if !options.dryRun, !options.pushOnly, recordsObsoleteBelow != nil {
            for name in try LocalFS.entries(localDir).filter(Vault.isEpochRecordFileName) where isObsoleteRecord(name) {
                try requireLocalWrite("delete \(folder)/\(name)")
                try LocalFS.remove(localDir.appendingPathComponent(name))
                report.deleted.append(.init(side: "local", path: "\(folder)/\(name)"))
            }
        }
        let local = Set(try LocalFS.entries(localDir).filter(Vault.isEpochRecordFileName))
        if let dir = remoteRoot[folder], dir.isCollection, folderArriving([folder], entry: dir) { return }
        // Unchanged on both sides since the last run left them in step: not listed (as unchanged notes).
        let digest = localEpochsDigest()
        let folderTag = remoteRoot[folder].flatMap { $0.isCollection ? $0.etag : nil }.flatMap { Self.isStrong($0) ? $0 : nil }
        if options.skipUnchangedNotes, hadState, state.folderETagsChange == true, let folderTag,
           state.epochsStamp == SyncState.EpochsStamp(etag: folderTag, local: digest) {
            remoteEpochRecords = local
            return
        }
        var transferred = false
        defer {
            if !options.dryRun {
                state.epochsStamp = (!transferred && folderTag != nil) ? SyncState.EpochsStamp(etag: folderTag ?? "", local: digest) : nil
            }
        }
        var listed: [String: RemoteEntry] = [:]
        var verified: Set<String> = []
        if remoteRoot[folder]?.isCollection == true, let entries = try transport.list([folder]) {
            try budget.list(entries.count)
            for e in entries where !e.isCollection {
                if Vault.isEpochRecordFileName(e.name), isObsoleteRecord(e.name) {
                    // Deleted once: one uploaded again (by a device that never learns of the finish) is left.
                    let path = "\(folder)/\(e.name)"
                    if !options.dryRun, !options.pushOnly, epochStatus.unlisted == nil, state.deletedObsolete?[path] == nil,
                       (try? transport.delete([folder, e.name], ifETag: e.etag.flatMap { Self.isStrong($0) ? $0 : nil })) == true {
                        report.deleted.append(.init(side: "remote", path: path))
                        state.deletedObsolete = state.deletedObsolete ?? [:]
                        state.deletedObsolete?[path] = ""
                    }
                } else if Vault.isEpochRecordFileName(e.name) {
                    listed[e.name] = e
                } else if !e.name.hasPrefix(".") {
                    report.ignored.append("\(folder)/\(SyncReport.printable(e.name))")
                    remoteJunk.append([folder, e.name])
                }
            }
        }
        // In step only when both sides held the same records before any transfer.
        if local != Set(listed.keys) { transferred = true }
        // Pushed by every device that holds one, unlisted ones excepted (they upload nothing). A device waiting for a
        // change it cannot verify pushes only the record the target's vault.json names (KH6): another may be a record a
        // finished re-encryption deleted there, which it cannot know.
        let waiting = vault?.waitingNotice != nil || epochHold != nil
            || (vault?.sightings().contains { $0.epoch > (vault?.manifest.epoch ?? 0) } ?? false)
        let targetRecord = fetchedManifest.flatMap { try? EpochManifest.parse($0.data) }
            .map { String($0.epochRecord.dropFirst(Vault.epochsName.count + 1)) }
        if epochStatus.unlisted == nil {
            for name in local.subtracting(listed.keys).sorted() {
                if waiting, name != targetRecord { continue }
                try checkCancelled()
                let path = "\(folder)/\(name)"
                let data = try BoundedRead.contents(of: localDir.appendingPathComponent(name), maxBytes: EpochRecord.maxBytes)
                if options.dryRun { report.uploaded.append(path); continue }
                try ensureCollection([folder])
                if try transport.write([folder, name], .data(data), condition: .create) {
                    report.uploaded.append(path)
                    listed[name] = RemoteEntry(name: name, isCollection: false)
                    verified.insert(name)
                } else {
                    // The name was taken meanwhile: what is there is checked below like any copy.
                    listed[name] = listed[name] ?? RemoteEntry(name: name, isCollection: false)
                }
            }
        }
        // Every record this device holds whose hash a vault.json or a record above names, when the target has a
        // file under its name: its bytes are checked (a name alone proves nothing, M1), again only when its version
        // tag moved; other bytes are replaced under their version tag, or the record does not count as there (so
        // no vault.json is uploaded beside it).
        var wrong: Set<String> = []
        if !options.dryRun, epochStatus.unlisted == nil {
            var checked = state.verifiedRecords ?? [:]
            var timing = state.verifiedRecordsTiming ?? [:]
            for name in local.intersection(listed.keys).sorted() where !verified.contains(name) {
                // Only a verified hash makes this device replace the target's copy.
                guard let hashes = expected[name], let mine = localRecordHash(name), hashes.verified.contains(mine) else { continue }
                if let tag = listed[name]?.etag, checked[name] == tag, timing[name]?.settled == true { continue }
                let data = try BoundedRead.contents(of: localDir.appendingPathComponent(name), maxBytes: EpochRecord.maxBytes)
                try checkCancelled()
                let got = try transport.read([folder, name], maxBytes: EpochRecord.maxBytes)
                try budget.downloaded(got.data.count)
                let theirs = Data(SHA256.hash(data: got.data))
                if theirs == mine {
                    let tag = got.etag ?? listed[name]?.etag
                    timing[name] = Self.settle(tag != nil && checked[name] == tag ? timing[name] : nil, trusted: Self.stampCanSettle(tag))
                    checked[name] = tag
                    continue
                }
                if let etag = got.etag ?? listed[name]?.etag, Self.isStrong(etag),
                   try transport.write([folder, name], .data(data), condition: .replace(etag: etag)) {
                    report.uploaded.append("\(folder)/\(name)")
                    report.replaced.append(.init(side: "remote", path: "\(folder)/\(name)"))
                    checked[name] = nil
                    timing[name] = nil
                } else {
                    wrong.insert(name)
                    report.rejected.append(.init(path: "\(folder)/\(name)", message: "not the record vault.json names, "
                        + "and not replaced here; vault.json is not uploaded beside it"))
                }
            }
            state.verifiedRecords = checked.filter { listed[$0.key] != nil }
            state.verifiedRecordsTiming = timing.filter { state.verifiedRecords?[$0.key] != nil }
        }
        remoteEpochRecords = Set(listed.keys).subtracting(wrong).union(options.dryRun ? local : [])
        targetHasUnknownRecords = !Set(listed.keys).subtracting(local).isEmpty
        guard !options.pushOnly else { return }
        defer {
            let now = Set(((try? LocalFS.entries(localDir)) ?? []).filter(Vault.isEpochRecordFileName))
            targetHasUnknownRecords = !Set(listed.keys).subtracting(now).isEmpty
        }
        for name in Set(listed.keys).subtracting(local).sorted() {
            try checkCancelled()
            let path = "\(folder)/\(name)"
            if let size = listed[name]?.size, size > EpochRecord.maxBytes {
                report.skipped.append(.init(path: path, message: "larger than an epoch record may be; not downloaded"))
                continue
            }
            if try !available([folder, name], entry: listed[name]) { continue }
            let got: (data: Data, etag: String?)
            do { got = try transport.read([folder, name], maxBytes: EpochRecord.maxBytes) } catch where Self.isUnavailable(error) {
                noteArriving([folder, name])
                continue
            }
            try budget.downloaded(got.data.count)
            do { try Vault.checkIncomingEpochRecord(got.data, name: name) } catch {
                quarantine(path, path: path, entry: listed[name], reason: Self.describe(error), data: got.data)
                continue
            }
            if let hashes = expected[name], !hashes.allows(Data(SHA256.hash(data: got.data))) {
                // Not the record a vault.json names under this name: not kept (another target may hold it).
                report.rejected.append(.init(path: path, message: "not the record vault.json names; not kept"))
                continue
            }
            try requireLocalWrite("write \(path)")
            report.downloaded.append(path)
            guard !options.dryRun else { continue }
            try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
            try LocalFS.write(got.data, to: localDir.appendingPathComponent(name), replacing: false)
        }
    }

    /// Record names with the SHA-256 values the `vault.json` versions this device knows name for them: its own,
    /// the target's (once read), and its sightings. A forged one can only add a value, never remove the right one.
    func expectedRecordHashes() -> [String: RecordHashes] {
        var out: [String: RecordHashes] = [:]
        if Self.epochMutations.contains(.recordByNameOnly) { return out }
        func add(_ data: Data?, verified: Bool) {
            guard let data, let m = try? EpochManifest.parse(data), m.epoch > 1 else { return }
            let name = String(m.epochRecord.dropFirst(Vault.epochsName.count + 1))
            if verified { out[name, default: RecordHashes()].verified.insert(m.epochRecordHash) } else {
                out[name, default: RecordHashes()].seen.insert(m.epochRecordHash)
            }
        }
        // Verified: this device's own list (checked at open) and the hash links down its chain. Seen only: the
        // target's list and the sightings, which nothing verified (re-check N3: they may reject, never accept).
        let ownVerified = epochJudge?.listStatus.allowsWriting == true
        add(try? localMutable(Vault.manifestName), verified: ownVerified)
        for (name, hash) in epochJudge?.boundRecordHashes() ?? [:] { out[name, default: RecordHashes()].verified.insert(hash) }
        add(remoteManifestData, verified: false)
        for s in vault?.sightings() ?? [] { add(s.manifest, verified: false) }
        return out
    }

    /// What a record's bytes must hash to under one name: a verified hash decides alone; without one, hashes only
    /// seen (unverified lists) can reject other bytes, and bytes matching one of them are kept for the judge to check.
    struct RecordHashes {
        var verified: Set<Data> = []
        var seen: Set<Data> = []
        /// False when `hash` is not the record's.
        func allows(_ hash: Data) -> Bool {
            verified.isEmpty ? (seen.isEmpty || seen.contains(hash)) : verified.contains(hash)
        }
    }

    /// Moves `epochs/<name>` aside (to `epochs/.unnamed-<name>`, which nothing reads): it is not the record a
    /// vault.json names, so the next pass fetches the right one.
    func setAsideWrongRecord(_ name: String) throws {
        guard !options.dryRun, !options.pushOnly else { return }
        try requireLocalWrite("set aside \(Vault.epochsName)/\(name)")
        let dir = root.appendingPathComponent(Vault.epochsName, isDirectory: true)
        let aside = dir.appendingPathComponent(".unnamed-" + name)
        try? FileManager.default.removeItem(at: aside)
        try FileManager.default.moveItem(at: dir.appendingPathComponent(name), to: aside)
        // Stamped now: every target's cached hash of `name` names the set-aside it was taken before (review of #89, N2).
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: aside.path)
        state.recordHashes?[name] = nil
        report.skipped.append(.init(path: "\(Vault.epochsName)/\(name)", message: "not the record vault.json names: "
            + "set aside here, fetched again"))
    }

    /// A digest of the names in the local `epochs/` (a new record makes pending files worth fetching again).
    func localEpochsDigest() -> String {
        // Names and bytes: junk set aside and the right record fetched under the same name is a change too.
        let dir = root.appendingPathComponent(Vault.epochsName)
        let names = ((try? LocalFS.entries(dir)) ?? []).filter(Vault.isEpochRecordFileName).sorted()
        let lines = names.map { n in n + " " + (localRecordHash(n).map { Hex.encode($0) } ?? "?") }
        return String(FileDigest.sha256(Data(lines.joined(separator: "\n").utf8)).prefix(16))
    }

    /// Tests only: a file system that gives no file numbers (the record-hash cache then relies on the set-aside stamp).
    nonisolated(unsafe) static var fileNumbersUnavailable = false

    /// SHA-256 of the local `epochs/<name>`, read again only when its size or modification time moved
    /// (`SyncState.recordHashes`; re-check N4: records carry the whole chain, so hashing them all every run grows
    /// with the square of the epochs).
    func localRecordHash(_ name: String) -> Data? {
        let url = root.appendingPathComponent(Vault.epochsName).appendingPathComponent(name)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int, let mtime = attrs[.modificationDate] as? Date else { return nil }
        // The file's number too (review of #86 follow-up): junk set aside and the right record fetched under its name is
        // a new file, even when its size and modification time match (a coarse clock), and another target's state that
        // cached the junk's hash sees it so.
        let inode = Self.fileNumbersUnavailable ? 0 : (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        // And the last set-aside of junk under this name (its `.unnamed-` copy's time), which does not depend on the
        // file system giving a file number: a cache filled before it is stale in every target's state (review of #89, N2).
        let aside = root.appendingPathComponent(Vault.epochsName).appendingPathComponent(".unnamed-" + name)
        let asideTime = ((try? FileManager.default.attributesOfItem(atPath: aside.path))?[.modificationDate] as? Date)
            .map { "\($0.timeIntervalSince1970)" } ?? "-"
        let key = "\(size):\(mtime.timeIntervalSince1970):\(inode):\(asideTime)"
        if let cached = state.recordHashes?[name], cached.hasPrefix(key + "|"),
           let hash = Hex.decode(String(cached.dropFirst(key.count + 1))) {
            return hash
        }
        guard let data = try? BoundedRead.contents(of: url, maxBytes: EpochRecord.maxBytes) else { return nil }
        let hash = Data(SHA256.hash(data: data))
        if !options.dryRun {
            state.recordHashes = state.recordHashes ?? [:]
            state.recordHashes?[name] = key + "|" + Hex.encode(hash)
        }
        return hash
    }

    // MARK: vault.json of another epoch

    /// The epoch and id `data` (a `vault.json`) names; nil when it does not parse.
    static func epochOf(_ data: Data) -> (epoch: Int, epochId: Data)? {
        guard let m = try? EpochManifest.parse(data) else { return nil }
        return (m.epoch, m.epochId)
    }

    /// True when both parse and name different epochs.
    static func otherEpochs(_ a: Data, _ b: Data) -> Bool {
        guard let x = epochOf(a), let y = epochOf(b) else { return false }
        return x.epochId != y.epochId
    }

    /// The vault this run judges epochs with: opened with a device key.
    var epochJudge: Vault? {
        guard let v = vault, v.canRead, v.deviceFingerprint != nil else { return nil }
        return v
    }

    /// Two-way: the remote `vault.json` is of another epoch than the local one (design §4.3, §5.6).
    func syncManifestAcrossEpochs(local: Data, remoteData: Data, stamp: String?, etag: String?) throws {
        let name = Vault.manifestName
        guard let v = epochJudge else {
            // Locked here (or the recovery key): only the numbers can be compared.
            if let r = Self.epochOf(remoteData), let l = Self.epochOf(local), r.epoch >= l.epoch {
                holdForEpoch(waiting: "the target holds vault.json of epoch \(r.epoch) (this copy: epoch \(l.epoch)); open "
                    + "this vault with its device key so the change can be checked")
                report.rejected.append(.init(path: name, message: "of another epoch: unlock (--identity) so it can be checked "
                    + "(design §4.3)"))
            } else {
                try conflict(name, remote: remoteData, detail: "of an earlier epoch; unlock (--identity) so it can be checked")
            }
            return
        }
        // Junk under the name of the record this vault.json names: set aside here, so the right one is fetched
        // (M1). Judged as not arrived meanwhile.
        if !Self.epochMutations.contains(.recordByNameOnly), let m = try? EpochManifest.parse(remoteData),
           m.vaultId == v.vaultId, m.root == v.manifest.root, Vault.holdsWrongRecord(root, manifest: m) {
            try setAsideWrongRecord(String(m.epochRecord.dropFirst(Vault.epochsName.count + 1)))
        }
        let judgment = v.judgeIncoming(remoteData, local: local)
        switch judgment {
        case .same:
            try accept(name, remoteData, stamp: stamp, judged: true)
        case .later, .laterRecordPending:
            try accept(name, remoteData, stamp: stamp, judged: true)
            noteEpochTaken(remoteData, recordPending: judgment == .laterRecordPending)
        case .behind:
            // This device's chain is the later one: its vault.json replaces the target's, under the version read.
            // Deferred until the write lock is released, under the version this round read (lock scope).
            try push(name, local, condition: Self.replaceCondition(etag: etag))
            try recordMutable(name, hash: FileDigest.sha256(local))
            compareSharedAfterBranch()
        case .waiting(let why):
            remember(remoteData, v)
            v.pinDeferredTakeover(remoteData)
            holdForEpoch(waiting: "\(why) (at \(SyncReport.printable(transport.location)))")
        case .unlisted(let notice):
            remember(remoteData, v)
            holdForEpoch(unlisted: notice)
        case .conflict(let why):
            epochStatus.conflict = SyncReport.printable(why)
            try conflict(name, remote: remoteData, detail: why)
        case .refused(let why):
            // Tampered or forged: never taken. This device's own verified copy replaces it on the target.
            report.rejected.append(.init(path: name, message: SyncReport.printable(why)))
            // Replaced only when it is a bad list of this vault (its own fields do not verify), never because of
            // anything else about it (M1 (d)).
            if v.listStatus.allowsWriting, v.unlistedNotice == nil, let m = try? EpochManifest.parse(remoteData),
               m.vaultId == v.vaultId, m.root == v.manifest.root {
                try push(name, local, condition: Self.replaceCondition(etag: etag))
                try recordMutable(name, hash: FileDigest.sha256(local))
                compareSharedAfterBranch()
            }
        }
    }

    /// The target held another branch's `vault.json`: its devices may have replaced accepted copies there with
    /// their own (`SyncState.compareShared`). Not once the notes pass already decided to skip unchanged notes.
    private func compareSharedAfterBranch() {
        guard !options.dryRun, epochHold == nil else { return }
        locked {
            state.compareShared = true
            state.comparedShared = nil
            skipsUnchangedNotes = false
        }
    }

    /// Push-only: the server's `vault.json` is of another epoch (design §4.3). Returns true when the server's
    /// copy is kept (it is later, or cannot be judged here); false when the local one may replace it.
    func keepServerManifestOfOtherEpoch(local: Data, server: Data) -> Bool {
        remoteManifestData = server
        guard let v = epochJudge else {
            guard let r = Self.epochOf(server), let l = Self.epochOf(local), r.epoch >= l.epoch else { return false }
            holdForEpoch(waiting: "the server holds vault.json of epoch \(r.epoch) (this copy: epoch \(l.epoch)); a run with "
                + "this vault's device key checks it")
            report.conflicts.append(.init(path: Vault.manifestName, remoteCopy: nil, detail: "the server holds another epoch; "
                + "kept on the server"))
            return true
        }
        switch v.judgeIncoming(server, local: local) {
        case .behind, .refused, .same:
            return false
        case .later, .laterRecordPending:
            remember(server, v)
            holdForEpoch(waiting: "the server holds a later device change (epoch \(Self.epochOf(server)?.epoch ?? 0)); a "
                + "two-way run takes it")
        case .waiting(let why):
            remember(server, v)
            v.pinDeferredTakeover(server)
            holdForEpoch(waiting: "\(why) (at \(SyncReport.printable(transport.location)))")
        case .unlisted(let notice):
            remember(server, v)
            holdForEpoch(unlisted: notice)
        case .conflict(let why):
            epochStatus.conflict = SyncReport.printable(why)
            report.conflicts.append(.init(path: Vault.manifestName, remoteCopy: nil, detail: why + "; kept on the server"))
        }
        return true
    }

    /// Remembers a `vault.json` this device did not take (`Vault.rememberSighting`).
    private func remember(_ data: Data, _ v: Vault) {
        guard !options.dryRun else { return }
        if let id = Self.epochOf(data)?.epochId {
            let seen = v.sightings().first { $0.epochId == id }?.seen ?? options.now
            epochStatus.heldSince = min(epochStatus.heldSince ?? seen, seen)
        }
        do { try v.rememberSighting(data, source: transport.location, now: options.now) } catch {
            report.errors.append(.init(path: Vault.manifestName, message: "cannot remember the later device change: "
                + Self.describe(error)))
        }
    }

    private func noteEpochTaken(_ data: Data, recordPending: Bool) {
        epochTaken = true
        if let e = Self.epochOf(data) {
            epochStatus.taken = e.epoch
            epochStatus.recordPending = recordPending
            if !options.dryRun { epochJudge?.forgetSighting(e.epochId) }
        }
    }

    /// Before the remote's `vault.json` is compared (two-way, under the write lock): a later epoch seen on
    /// another target whose record has arrived since is taken now, and sightings still waiting (or making
    /// this device unlisted) hold this run's uploads back too (J5b on every target).
    func takeSettledSightings() throws {
        guard !options.pushOnly, !options.dryRun, let v = epochJudge else { return }
        let settled = v.settleSightings()
        var holds: [IncomingEpoch] = []
        for (s, judgment) in settled.sorted(by: { $0.sighting.epoch > $1.sighting.epoch }) {
            // A detached sighting (nothing verifies it) holds back only runs on the targets that showed it (M3).
            let anchored = v.isAnchoredSighting(s)
            if !anchored, !judgment.isTaken {
                // Held only if this target still shows it (`refreshDetachedSightings`, `applyDetachedHolds`).
                if s.shown(at: transport.location), case .waiting(let why) = judgment {
                    detachedPending[s.epochId] = (why, s.seen)
                }
                continue
            }
            if judgment.isTaken, !epochTaken {
                try requireLocalWrite("write \(Vault.manifestName)")
                let local = try localMutable(Vault.manifestName)
                // Judged again against what is on disk now (another run may have moved it).
                let now = v.judgeIncoming(s.manifest, local: local)
                guard now.isTaken else { continue }
                try LocalFS.write(s.manifest, to: root.appendingPathComponent(Vault.manifestName), replacing: true)
                report.downloaded.append(Vault.manifestName)
                noteEpochTaken(s.manifest, recordPending: now == .laterRecordPending)
                v.forgetSighting(s.epochId)
                // The rest is judged against the vault as it is now.
                vault = try v.reopened()
                checkerCache = nil
                return try takeSettledSightings()
            }
            holds.append(judgment)
            if case .waiting = judgment { epochStatus.heldSince = min(epochStatus.heldSince ?? s.seen, s.seen) }
        }
        for j in holds {
            switch j {
            case .unlisted(let n): holdForEpoch(unlisted: n)
            case .waiting(let why): holdForEpoch(waiting: why)
            default: break
            }
        }
    }

    /// The target's `vault.json` was read (nil: it has none): detached sightings it no longer shows stop counting
    /// it (and are forgotten once no target shows them), and do not hold this run (M3).
    func refreshDetachedSightings(_ data: Data?) {
        guard !options.dryRun, !options.pushOnly, let v = epochJudge, !Self.epochMutations.contains(.sightingsNeverLapse) else { return }
        v.noteTargetShows(data, at: transport.location)
        let shown = data.flatMap { Self.epochOf($0)?.epochId }
        detachedPending = detachedPending.filter { $0.key == shown }
    }

    /// The detached sightings this target still shows (or whose absence could not be seen) hold this run.
    func applyDetachedHolds() {
        for (_, held) in detachedPending.sorted(by: { $0.value.seen < $1.value.seen }) {
            holdForEpoch(waiting: "\(held.why) (at \(SyncReport.printable(transport.location)))")
            epochStatus.heldSince = min(epochStatus.heldSince ?? held.seen, held.seen)
        }
        detachedPending = [:]
    }

    /// After the mutable files: a taken epoch reopens the vault under it, pins it (the trust record) and catches
    /// this device's own files up (design §5.4: re-encrypted under the new key, the rest set aside), outside the
    /// write lock, before the notes are judged or uploaded.
    func afterEpochTaken() {
        guard epochTaken, !options.dryRun, !options.pushOnly, let v = vault else { return }
        // This device's own summaries file, as the key it was sealed under opens it: resealed under the new key.
        var ownSummaries: (device: DeviceID, contents: PublishedSummaries.Contents)?
        if let me = v.writerDevice, v.canRead {
            let url = v.devicePublishedSummariesURL(me)
            if let data = try? BoundedRead.contents(of: url, maxBytes: PublishedSummaries.maxFileBytes),
               let contents = try? v.openDevicePublishedSummaries(data, device: me, now: options.now) {
                ownSummaries = (me, contents)
            }
        }
        do {
            let fresh = try v.reopened()
            vault = fresh.canRead ? fresh : nil
            checkerBaseManifest = manifestHash()
            checkerCache = nil
            // What holds this run back is judged again under the epoch taken (a takeover that lists this device
            // again ends its being unlisted).
            epochHold = nil
            epochStatus.unlisted = nil
            epochStatus.waiting = nil
            if let n = fresh.unlistedNotice { holdForEpoch(unlisted: n) }
            if let w = fresh.waitingNotice { holdForEpoch(waiting: w) }
            // Removals of this device's own that a takeover dropped (offline audit P16): read from the chain it followed
            // before (`v`), named from the new list.
            let undone = v.removalsDropped(by: fresh).flatMap { r in
                r.devices.map { SyncReport.UndoneRemoval(id: $0.id, name: $0.name, droppedEpoch: r.epoch) }
            }
            if !undone.isEmpty { epochStatus.undoneRemovals = undone }
            guard fresh.canRead, fresh.deviceFingerprint != nil, fresh.listStatus.allowsWriting, fresh.isReadOnly == false else {
                if let p = fresh.listStatus.problem {
                    report.skipped.append(.init(path: Vault.manifestName, message: SyncReport.printable("taken, not pinned: \(p.detail)")))
                }
                return
            }
            if fresh.ledger != nil {
                let caught = try fresh.catchUp()
                epochStatus.caughtUp = caught.reencrypted.count
                for (path, why) in caught.problems.sorted(by: { $0.key < $1.key }) where path != fresh.manifest.epochRecord {
                    report.skipped.append(.init(path: path, message: SyncReport.printable("not caught up: \(why)")))
                }
            } else {
                // Pinned (the trust record), nothing to catch up without a ledger.
                try fresh.requireWritable()
            }
            if let own = ownSummaries, fresh.writerDevice == own.device, options.deviceID == nil || options.deviceID == own.device {
                try? withLocalWriteLock { try fresh.resealOwnSummaries(own.contents, device: own.device, now: options.now) }
            }
        } catch {
            report.skipped.append(.init(path: Vault.manifestName, message: "the new epoch was taken; "
                + SyncReport.printable(Self.describe(error))))
        }
    }

    // MARK: Received files the acceptance rule does not take

    /// A received file that did not pass its checks: set aside (an earlier key the acceptance rule does not
    /// take), pending (its key's record has not arrived), or quarantined (format.md §9.1).
    func refuseIncoming(_ key: String, path: String, entry: RemoteEntry?, problem: IncomingFileProblem,
                        data: Data? = nil, file: URL? = nil) {
        if problem.pending {
            locked {
                report.pending.append(.init(path: path, message: SyncReport.printable(problem.reason)))
                let stamp = pendingStamp(entry)
                let timing = Self.settle(state.pendingEpoch?[key] == stamp ? state.pendingEpochTiming?[key] : nil,
                                         trusted: Self.stampCanSettle(Self.quarantineStamp(entry)))
                state.pendingEpoch = state.pendingEpoch ?? [:]
                state.pendingEpoch?[key] = stamp
                state.pendingEpochTiming = state.pendingEpochTiming ?? [:]
                state.pendingEpochTiming?[key] = timing
                refusedThisRun.insert(key)
            }
            if let file { try? FileManager.default.removeItem(at: file) }
            return
        }
        if let reason = problem.setAside, let checker = checker(), let store = checker.setAsideStore {
            // Read again because its record had not settled, and still the bytes set aside: nothing new to keep.
            let sha256 = Self.refusedDigest(data: data, file: file)
            if locked({ lockedRepeatedRefusal(key, path: path, entry: entry, checker: checker, sha256: sha256, setAside: true) }) {
                if let file { try? FileManager.default.removeItem(at: file) }
                return
            }
            do {
                if let data {
                    try store.keep(data, path: path, vaultId: checker.vaultId, reason: reason)
                } else if let file {
                    try store.keep(file: file, path: path, vaultId: checker.vaultId, reason: reason)
                }
                deleteObsoleteUnaccepted(path, entry: entry, data: data, file: file)
                locked {
                    report.setAside.append(.init(path: path, message: SyncReport.printable(problem.reason)))
                    state.quarantined = state.quarantined ?? [:]
                    let record = lockedRefusalRecord(key, entry: entry, checker: checker, sha256: sha256, setAside: true)
                    state.quarantined?[key] = record
                    refusedThisRun.insert(key)
                }
                if let file { try? FileManager.default.removeItem(at: file) }
                return
            } catch {
                // Not kept aside (design §5.8): quarantined instead, never placed.
            }
        }
        quarantine(key, path: path, entry: entry, reason: problem.reason, data: data, file: file)
    }

    /// The remote version and the local root a pending file was judged against.
    /// `Vault.heldKeysDigest` of this run's vault with what it pinned and whether its record is pending, set once
    /// before the notes are judged (`cachedHeldKeys`; the trust record is read once per run, re-check N4).
    var heldKeys: String { cachedHeldKeys ?? "" }

    func pendingStamp(_ entry: RemoteEntry?) -> String {
        // Also what this device pinned: a record that arrived is pinned a run later, and only then are the files
        // that waited for it readable.
        "\(Self.quarantineStamp(entry) ?? "")|\(manifestHash() ?? "")|\(epochsDigest)|\(heldKeys)"
    }

    /// True when `key` waited for a record in an earlier run and neither its remote version nor the local
    /// `vault.json` and `epochs/` changed since, once that version settled (`SyncState.pendingEpochTiming`): not
    /// fetched again.
    func skipPendingEpoch(_ key: String, path: String, entry: RemoteEntry?) -> Bool {
        locked {
            guard let recorded = state.pendingEpoch?[key] else { return false }
            guard recorded == pendingStamp(entry) else {
                state.pendingEpoch?[key] = nil
                state.pendingEpochTiming?[key] = nil
                return false
            }
            // Read again until its version settled: the target's copy may have been replaced under the same tag.
            guard state.pendingEpochTiming?[key]?.settled == true || refusedThisRun.contains(key) else { return false }
            report.skipped.append(.init(path: path, message: "waits for a device-change record; fetched again once one arrives"))
            return true
        }
    }

    // MARK: An accepted copy replaces an unaccepted one (design §5.4 step 4)

    /// What this run compares on shared paths: the working copy's set-aside files still in place, and the
    /// latest bytes of this device's own writes (catch-up re-encryptions among them).
    func prepareReplacements() {
        guard let v = epochJudge else { return }
        unacceptedHere = v.unacceptedInPlace()
        asidePaths = Set(v.setAsideStore?.items(vaultId: v.vaultId).map(\.path) ?? [])
        guard v.manifest.epoch > 1, let ledger = v.ledger, let entries = try? ledger.entries() else { return }
        // The latest bytes this device wrote at each path, whatever the epoch (a re-encryption made under an
        // epoch since replaced is still to be carried to a target that holds the older copy).
        var latest: [String: String] = [:]
        for e in entries { latest[e.path] = e.sha256 }
        ledgerShas = latest
    }

    /// True when the target's `vault.json` is this device's own epoch, as this run last knew it (read, or uploaded).
    func listStandsHere(_ v: Vault) -> Bool {
        locked { targetEpochId } == v.manifest.epochId
    }

    /// True when this device set the working copy's file at `path` aside (design §5.8): it is never uploaded.
    func heldAside(_ path: String) -> Bool {
        guard unacceptedHere[path] != nil else { return false }
        locked { report.skipped.append(.init(path: path, message: "set aside here (from before a device change); not uploaded")) }
        return true
    }

    /// Both sides hold revision `n` of note `id`: when this device set its copy aside, or rewrote it since both
    /// sides last matched, the remote's is read; the accepted one replaces an unaccepted one.
    func replaceUnacceptedRevision(_ id: String, _ n: RevisionName, entry: RemoteEntry?, recordedShared: Bool) throws {
        let k = key(id, n)
        let path = "\(Vault.notesName)/\(k)"
        // Both sides came to hold it on their own (neither copied it to the other): compared once.
        let unknown = !recordedShared && locked({ placedShas[k] }) == nil
        // The target's copy was replaced since both sides last matched (its version tag moved): compared.
        let recordedStamp = locked { state.files[k]?.stamp }
        let moved = recordedStamp != nil && entry?.stamp != nil && entry?.stamp != recordedStamp
        try replaceUnaccepted(path, remotePath: [Vault.notesName, id, n.filename], recordKey: k, entry: entry,
                              recorded: state.files[k]?.sha256, unknown: unknown, remoteMoved: moved) { data in
            guard let checker = checker(), let uuid = UUID(uuidString: id) else { return }
            try checker.checkIncomingRevision(data, noteId: uuid, name: n)
        }
    }

    /// The shared path `path` (remote `remotePath`): see `replaceUnacceptedRevision`. `check` must accept the
    /// remote copy before it is placed here.
    func replaceUnaccepted(_ path: String, remotePath: [String], recordKey: String, entry: RemoteEntry?, recorded: String?,
                           unknown: Bool = false, remoteMoved: Bool = false,
                           check: (Data) throws -> Void) throws {
        guard !options.dryRun, let v = epochJudge, v.setAsideStore != nil else { return }
        // After another branch's vault.json was replaced on this target, every shared file is compared once (design
        // §5.4 step 4, "Who replaces a target's copy"), whether or not its version tag moved: a losing branch's device
        // that re-sealed a file in place within the second its tag was recorded here, at the same size, kept the tag
        // (whole-second tags, §16.13). The pass ends after one complete run, so it reads each shared file once.
        // A file the pass already compared in an earlier run (cut short by a window) is not read again for it, under
        // the same epoch (the key names it: a comparison judged under another epoch is made again).
        let passKey = "\(Hex.encode(v.manifest.epochId).prefix(16))|\(recordKey)"
        let comparing = locked { state.compareShared == true && state.comparedShared?.contains(passKey) != true }
            && locked({ placedShas[recordKey] }) == nil
        let compareAll = comparing || remoteMoved
        let unknown = unknown || compareAll
        let here = unacceptedHere[path]
        let rewritten = ledgerShas[path]
        let wasAside = asidePaths.contains(path)
        guard here != nil || (rewritten != nil && rewritten != recorded) || wasAside || unknown else { return }
        // A copy set aside here is compared again only when the remote's version, or the epoch it is judged
        // under, changed (a copy unaccepted under one chain may be the accepted one under the next).
        let compareStamp = entry?.stamp.map { "\($0)@\(Hex.encode(v.manifest.epochId).prefix(16)):\(epochsDigest)" }
        // Only once that version settled (`SyncState.comparedAsideTiming`): until then the target's copy may have been
        // replaced under the same tag (a same-size rewrite within the second its tag was made in).
        if here != nil, let compareStamp, locked({ state.comparedAside?[path] == compareStamp
            && state.comparedAsideTiming?[path]?.settled == true }) { return }
        let file = root.appendingPathComponent(path)
        let local = try BoundedRead.contents(of: file, maxBytes: options.maxFileBytes)
        let localSha = FileDigest.sha256(local)
        guard localSha == here || ((localSha != recorded || compareAll) && (localSha == rewritten || wasAside || unknown))
        else { return }
        var readRemote = false
        defer {
            if here != nil, let compareStamp {
                locked {
                    // Settles only by a comparison that read the target's copy.
                    let same = readRemote && state.comparedAside?[path] == compareStamp
                    let timing = Self.settle(same ? state.comparedAsideTiming?[path] : nil)
                    state.comparedAside = state.comparedAside ?? [:]
                    state.comparedAside?[path] = compareStamp
                    state.comparedAsideTiming = state.comparedAsideTiming ?? [:]
                    state.comparedAsideTiming?[path] = timing
                }
            }
        }
        if try !available(remotePath, entry: entry) { return }
        let got = try transport.read(remotePath, maxBytes: options.maxFileBytes)
        readRemote = true
        // Counted as compared for the pass only once the comparison reached a decision without throwing: the same
        // bytes, a copy replaced on either side, or a skip no later run of the pass would change (no rewrap to make,
        // no strong tag, a copy that does not check). Not after a throw (a run limit, a failed set-aside, a cut PUT),
        // a hold or conflict, or a copy changed on the target meanwhile: a later window compares it again.
        var decided = false
        defer {
            if comparing, decided {
                locked { state.comparedShared = state.comparedShared ?? []; state.comparedShared?.insert(passKey) }
            }
        }
        try locked { try budget.downloaded(got.data.count) }
        let remoteSha = FileDigest.sha256(got.data)
        if remoteSha == localSha {
            if here == nil { locked { placedShas[recordKey] = localSha } }
            decided = true
            return
        }
        let mine = v.acceptance(of: local, path: path), theirs = v.acceptance(of: got.data, path: path)
        guard let store = v.setAsideStore else { return }
        let etag = got.etag ?? entry?.etag
        // The target's copy is unaccepted: set aside by the rule, or opened by no key this device holds while no
        // record it waits for is missing (under the key of an epoch dropped before this device saw it, or junk).
        // A copy no key here opens counts as under a dropped key only when every epoch the target shows is
        // accounted for: its vault.json is this device's own, and its epochs/ holds no record unknown here (S2).
        let standing = listStandsHere(v)
        var unaccepted: SetAsideReason?
        if case .setAside(let r) = theirs { unaccepted = r } else if theirs == .unreadable, standing,
           !locked({ targetHasUnknownRecords }) { unaccepted = .dropped }
        if mine.isAccepted, let reason = unaccepted {
            // Only a run whose own device list stands on this target replaces its files: its vault.json is this
            // device's (read so, or uploaded this run), and no conflict or hold was met (S1).
            guard standing, epochStatus.conflict == nil, epochHold == nil else {
                report.skipped.append(.init(path: path, message: "the target's copy is not accepted here, but its device "
                    + "list is not one this device can place; not replaced"))
                return
            }
            // The target holds an unaccepted copy: set aside here first (J6), then replaced under its version tag.
            guard let etag, Self.isStrong(etag) else {
                report.skipped.append(.init(path: path, message: "the target's copy is not accepted, and the target gives no "
                    + "strong version tag to replace it under; not replaced"))
                decided = true
                return
            }
            try store.keep(got.data, path: path, vaultId: v.vaultId, reason: reason)
            guard try transport.write(remotePath, .data(local), condition: .replace(etag: etag)) else {
                report.skipped.append(.init(path: path, message: "changed on the target meanwhile; compared again next run"))
                return
            }
            locked {
                report.uploaded.append(path)
                report.replaced.append(.init(side: "remote", path: path))
                placedShas[recordKey] = localSha
                remoteRewritten.insert(recordKey)
            }
            decided = true
        } else if theirs.isAccepted, !mine.isAccepted, mine != .pending {
            // This device's copy is not accepted, the target's is: kept aside first (J6), then replaced here.
            guard !options.pushOnly else { return }
            let reason: SetAsideReason
            if case .setAside(let r) = mine { reason = r } else { reason = .notSealed }
            try store.keep(local, path: path, vaultId: v.vaultId, reason: reason)
            do { try check(got.data) } catch {
                report.skipped.append(.init(path: path, message: SyncReport.printable("the target's copy does not check: \(error)")))
                decided = true
                return
            }
            try requireLocalWrite("replace \(path)")
            try LocalFS.write(got.data, to: file, replacing: true)
            locked {
                report.downloaded.append(path)
                report.replaced.append(.init(side: "local", path: path))
                placedShas[recordKey] = remoteSha
                state.comparedAside?[path] = nil
                state.comparedAsideTiming?[path] = nil
            }
            decided = true
        } else if mine.isAccepted, theirs.isAccepted {
            // Both accepted with one body (a sealed copy and its re-encryption): rewrap-replace (KH6, device-first-sync
            // §5.2): the copy under the later epoch's key wins, else the smaller SHA-256; only where this device's list
            // stands, and under a strong version tag on the target.
            guard let winner = rewrapWinner(v, local: local, remote: got.data, path: path) else {
                locked { placedShas[recordKey] = localSha }
                decided = true
                return
            }
            guard standing, epochStatus.conflict == nil, epochHold == nil else {
                // Not decided in this run: the target's bytes are what both sides are known to hold, so a later run
                // (its list standing) compares again. Recording this device's own bytes made every later run skip the
                // path, and a bridged target kept a copy under a key from before a re-encryption (sync stress seed 29).
                locked { placedShas[recordKey] = remoteSha }
                return
            }
            switch winner {
            case .local:
                guard let etag, Self.isStrong(etag) else {
                    report.skipped.append(.init(path: path, message: "the target's copy is under an earlier key, and the "
                        + "target gives no strong version tag to replace it under; not replaced"))
                    decided = true
                    return
                }
                guard try transport.write(remotePath, .data(local), condition: .replace(etag: etag)) else {
                    report.skipped.append(.init(path: path, message: "changed on the target meanwhile; compared again next run"))
                    return
                }
                locked {
                    report.uploaded.append(path)
                    report.replaced.append(.init(side: "remote", path: path))
                    placedShas[recordKey] = localSha
                    remoteRewritten.insert(recordKey)
                }
                decided = true
            case .remote:
                guard !options.pushOnly else { return }
                do { try check(got.data) } catch {
                    report.skipped.append(.init(path: path, message: SyncReport.printable("the target's copy does not check: \(error)")))
                    decided = true
                    return
                }
                try requireLocalWrite("replace \(path)")
                // In the ledger first (intent first), so this device's runs with its other targets carry it there too.
                try v.recordReplacedCopy(path: path, bytes: got.data)
                try LocalFS.write(got.data, to: file, replacing: true)
                locked {
                    report.downloaded.append(path)
                    report.replaced.append(.init(side: "local", path: path))
                    placedShas[recordKey] = remoteSha
                }
                decided = true
            }
        } else {
            // Neither side's copy is one to replace the other with under this epoch (both unaccepted, say): compared; a
            // new epoch compares again (`passKey`). Not while a copy waits for a record (pending, or one no key here
            // opens while records are missing): its arrival may decide it within the pass.
            decided = !(mine == .pending || theirs == .pending || (theirs == .unreadable && unaccepted == nil))
        }
    }

    // MARK: joins/

    func syncJoinRequests(remoteRoot: [String: RemoteEntry]) throws {
        let folder = Vault.joinsName
        let localDir = root.appendingPathComponent(folder, isDirectory: true)
        func isRequest(_ n: String) -> Bool {
            guard n.hasSuffix(".join.json") else { return false }
            let id = n.dropLast(".join.json".count)
            return id.count == 8 && id.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
        }
        var local = Set(try LocalFS.entries(localDir).filter(isRequest))
        // Home deletes requests 7 days after it first saw them, and those of keys already listed (design §6.2). The
        // lifetime runs on home's clock from its first sight (offline audit P2): never from the joiner's `created`,
        // so a request that waited for an offline home, or whose device's clock is behind, can still be approved.
        if let v = epochJudge, v.isHome, !options.dryRun, !options.pushOnly {
            var seen = state.joinsSeen ?? [:]
            for r in v.joinFiles() where local.contains(r.name) {
                let listed = r.request.map { req in v.manifest.keys.contains { $0.key == req.key } } ?? false
                // A leave notice (§15.12) is kept while its device is listed (home has not removed it yet) and goes
                // once it is not: the opposite of a request, which goes once its key is listed.
                let done = r.request?.leave != nil ? !listed : listed
                // Known since the last run that saw it, by home's clock; a clock that went back adds nothing (N3).
                var s = seen[r.name] ?? .init(age: 0, last: options.now)
                s.age += max(0, options.now.timeIntervalSince(s.last))
                s.last = options.now
                seen[r.name] = s
                if done || s.age > Self.joinRequestLifetime {
                    try? FileManager.default.removeItem(at: localDir.appendingPathComponent(r.name))
                    local.remove(r.name)
                    seen[r.name] = nil
                    report.deleted.append(.init(side: "local", path: "\(folder)/\(r.name)"))
                }
            }
            seen = seen.filter { local.contains($0.key) }
            state.joinsSeen = seen.isEmpty ? nil : seen
        }
        let recorded = Set(state.joins ?? [])
        /// This device's request `name`, put on the target if nothing is there under its name: true when it was.
        func upload(_ name: String) throws -> Bool {
            let path = "\(folder)/\(name)"
            let data = try BoundedRead.contents(of: localDir.appendingPathComponent(name), maxBytes: JoinRequest.maxBytes)
            if options.dryRun { report.uploaded.append(path); return false }
            try ensureCollection([folder])
            // A temporary name, then moved to its own (`placeWriteOnce`): a cut upload never leaves a partial request
            // under the name home lists. The same request already there counts as delivered.
            switch try placeWriteOnce([folder, name], .data(data), taken: .sameBytes(data)) {
            case .placed: report.uploaded.append(path); return true
            case .held: return true
            case .changed: return false
            }
        }
        /// True when the target's copy of this device's request `name` is the local file: its listed size, when
        /// listed, is the local size. A cut copy (smaller, a prefix) is replaced by the whole request (`repairCutFile`).
        func holds(_ name: String, _ entry: RemoteEntry) throws -> Bool {
            let file = localDir.appendingPathComponent(name)
            guard let size = entry.size, let have = LocalFS.regularFileSize(file), size != have else { return true }
            guard have <= JoinRequest.maxBytes else { return false }
            let data = try BoundedRead.contents(of: file, maxBytes: JoinRequest.maxBytes)
            return try repairCutFile([folder, name], local: data, entry: entry)
        }
        if let dir = remoteRoot[folder], dir.isCollection, folderArriving([folder], entry: dir) {
            // Listed before its files (a provider's empty `joins/` lists so too: TestFlight 1.1.0 (69)): nothing there is
            // judged, downloaded or deleted, but the requests the state does not record go up now. A create replaces
            // nothing, and a joining device sends nothing else.
            var held = recorded
            for name in local.subtracting(recorded).sorted() {
                try checkCancelled()
                if try upload(name) { held.insert(name) }
            }
            if !options.dryRun {
                state.joins = held.isEmpty ? nil : held.sorted()
                report.joinsHeld = held.sorted()
            }
            return
        }
        var listed: [String: RemoteEntry] = [:]
        var verified: Set<String> = []
        if remoteRoot[folder]?.isCollection == true, let entries = try transport.list([folder]) {
            try budget.list(entries.count)
            for e in entries where !e.isCollection {
                if isRequest(e.name) { listed[e.name] = e } else if !e.name.hasPrefix(".") {
                    report.ignored.append("\(folder)/\(SyncReport.printable(e.name))")
                }
            }
        }
        var both = Set<String>()
        for name in local.union(listed.keys).sorted() {
            try checkCancelled()
            let path = "\(folder)/\(name)"
            switch (local.contains(name), listed[name]) {
            case (true, .some(let e)):
                // Held only when the target's copy is whole (its listed size is the local one).
                do {
                    if try holds(name, e) { both.insert(name) }
                } catch {
                    try rethrowRunLimit(error)
                    report.errors.append(.init(path: path, message: Self.describe(error)))
                }
            case (true, nil):
                if recorded.contains(name) {
                    // Deleted on the target since (approved or expired by home): deleted here too.
                    guard !options.pushOnly else { continue }
                    try requireLocalWrite("delete \(path)")
                    if !options.dryRun { try LocalFS.remove(localDir.appendingPathComponent(name)) }
                    report.deleted.append(.init(side: "local", path: path))
                } else if try upload(name) {
                    both.insert(name)
                }
            case (false, .some(let e)):
                if recorded.contains(name) {
                    // Deleted here since (home approved it): deleted on the target, in the version listed.
                    if !options.dryRun {
                        let etag = e.etag.flatMap { Self.isStrong($0) ? $0 : nil }
                        guard try transport.delete([folder, name], ifETag: etag) else { continue }
                    }
                    report.deleted.append(.init(side: "remote", path: path))
                } else {
                    guard !options.pushOnly else { continue }
                    if try !available([folder, name], entry: e) { continue }
                    let got: (data: Data, etag: String?)
                    do { got = try transport.read([folder, name], maxBytes: JoinRequest.maxBytes) } catch where Self.isUnavailable(error) {
                        noteArriving([folder, name])
                        continue
                    }
                    try budget.downloaded(got.data.count)
                    // A request is plaintext and untrusted (format.md §15.12): it must parse, name this vault, and
                    // be named after its own key.
                    guard let request = try? JoinRequest.parse(got.data), request.fileName == name,
                          request.vaultId.uuidString.lowercased() == checkerVaultId() ?? request.vaultId.uuidString.lowercased() else {
                        report.skipped.append(.init(path: path, message: "not a join request of this vault; not placed"))
                        continue
                    }
                    try requireLocalWrite("write \(path)")
                    report.downloaded.append(path)
                    guard !options.dryRun else { continue }
                    try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
                    if try LocalFS.write(got.data, to: localDir.appendingPathComponent(name), replacing: false) {
                        both.insert(name)
                        if let v = epochJudge, v.isHome, !options.pushOnly {
                            state.joinsSeen = (state.joinsSeen ?? [:]).merging([name: .init(age: 0, last: options.now)]) { a, _ in a }
                        }
                    }
                }
            case (false, nil):
                break
            }
        }
        if !options.dryRun {
            state.joins = both.isEmpty ? nil : both.sorted()
            report.joinsHeld = both.sorted()
        }
    }

    /// The local vault's id (lowercase), from its `vault.json`.
    private func checkerVaultId() -> String? {
        (try? localMutable(Vault.manifestName)).flatMap { $0.flatMap { Self.manifestFields($0)?.vaultId } }
    }

    // MARK: keys/

    func syncPassphraseCopies(remoteRoot: [String: RemoteEntry]) throws {
        let folder = Vault.keysName
        let localDir = root.appendingPathComponent(folder, isDirectory: true)
        let local = Set(try LocalFS.entries(localDir).filter { Vault.passphraseCopyFingerprint($0) != nil })
        if let dir = remoteRoot[folder], dir.isCollection, folderArriving([folder], entry: dir) { return }
        var listed: [String: RemoteEntry] = [:]
        var verified: Set<String> = []
        if remoteRoot[folder]?.isCollection == true, let entries = try transport.list([folder]) {
            try budget.list(entries.count)
            for e in entries where !e.isCollection {
                if Vault.passphraseCopyFingerprint(e.name) != nil { listed[e.name] = e } else if !e.name.hasPrefix(".") {
                    report.ignored.append("\(folder)/\(SyncReport.printable(e.name))")
                }
            }
        }
        // Superseded (design §8.2): the fingerprint matches no key of either vault.json.
        let localManifest = (try? localMutable(Vault.manifestName)).flatMap { $0.flatMap { try? EpochManifest.parse($0) } }
        let remoteManifest = remoteManifestData.flatMap { try? EpochManifest.parse($0) }
        var named = Set<Data>()
        for m in [localManifest, remoteManifest].compactMap({ $0 }) { for k in m.keys { named.insert(k.fingerprint) } }
        // Only a kit this device verified as an epoch's recovery key that a later kept epoch replaced is superseded;
        // an unknown fingerprint (a new kit whose vault.json has not arrived) is never deleted (review of #86, S4).
        let retired: Set<Data> = {
            guard let v = epochJudge, let record = try? v.publicTrustStore?.record(for: v.vaultId) else { return [] }
            return Set(record.chain.map(\.recovery)).subtracting(named)
        }()
        func superseded(_ name: String) -> Bool {
            guard localManifest != nil, let fp = Vault.passphraseCopyFingerprint(name) else { return false }
            return !named.contains(fp) && retired.contains(fp)
        }
        // Deleting needs this device's own verified epoch at least the target's, and a run that is not held.
        let mayDelete: Bool = {
            guard epochHold == nil, let v = epochJudge, case .verified = v.listStatus else { return false }
            return v.manifest.epoch >= (remoteManifest?.epoch ?? 0)
        }()
        for name in local.union(listed.keys).sorted() {
            try checkCancelled()
            let path = "\(folder)/\(name)"
            switch (local.contains(name), listed[name]) {
            case (true, .some(let e)):
                if !superseded(name), !options.dryRun, let size = e.size,
                   let have = LocalFS.regularFileSize(localDir.appendingPathComponent(name)), size < have,
                   have <= RecoveryPassphraseCopy.maxBytes {
                    // A cut upload an earlier client left under the final name: replaced by the whole copy.
                    let data = try BoundedRead.contents(of: localDir.appendingPathComponent(name), maxBytes: RecoveryPassphraseCopy.maxBytes)
                    _ = try repairCutFile([folder, name], local: data, entry: e)
                }
                if superseded(name), mayDelete, !options.pushOnly {
                    // Kept by nobody: deleted on both sides, never brought back (under the version listed).
                    if !options.dryRun {
                        let etag = listed[name]?.etag.flatMap { Self.isStrong($0) ? $0 : nil }
                        guard try transport.delete([folder, name], ifETag: etag) else { continue }
                    }
                    report.deleted.append(.init(side: "remote", path: path))
                    try requireLocalWrite("delete \(path)")
                    if !options.dryRun { try LocalFS.remove(localDir.appendingPathComponent(name)) }
                    report.deleted.append(.init(side: "local", path: path))
                }
            case (true, nil):
                if superseded(name) {
                    if mayDelete, !options.pushOnly {
                        try requireLocalWrite("delete \(path)")
                        if !options.dryRun { try LocalFS.remove(localDir.appendingPathComponent(name)) }
                        report.deleted.append(.init(side: "local", path: path))
                    }
                    continue
                }
                let data = try BoundedRead.contents(of: localDir.appendingPathComponent(name), maxBytes: RecoveryPassphraseCopy.maxBytes)
                if options.dryRun { report.uploaded.append(path); continue }
                try ensureCollection([folder])
                // A temporary name, then moved to its own (`placeWriteOnce`): never a partial copy under its name.
                if try placeWriteOnce([folder, name], .data(data), taken: .sameBytes(data)) == .placed { report.uploaded.append(path) }
            case (false, .some(let e)):
                if superseded(name) {
                    // Deleted once: a copy uploaded again (by a device that never learns of the replacement) is left.
                    if mayDelete, state.deletedObsolete?[path] == nil {
                        if !options.dryRun {
                            let etag = e.etag.flatMap { Self.isStrong($0) ? $0 : nil }
                            guard try transport.delete([folder, name], ifETag: etag) else { continue }
                            state.deletedObsolete = state.deletedObsolete ?? [:]
                            state.deletedObsolete?[path] = ""
                        }
                        report.deleted.append(.init(side: "remote", path: path))
                    }
                    continue
                }
                guard !options.pushOnly else { continue }
                if try !available([folder, name], entry: e) { continue }
                let got: (data: Data, etag: String?)
                do { got = try transport.read([folder, name], maxBytes: RecoveryPassphraseCopy.maxBytes) } catch where Self.isUnavailable(error) {
                    noteArriving([folder, name])
                    continue
                }
                try budget.downloaded(got.data.count)
                do { try Vault.checkIncomingPassphraseCopy(got.data, name: name) } catch {
                    quarantine(path, path: path, entry: e, reason: Self.describe(error), data: got.data)
                    continue
                }
                try requireLocalWrite("write \(path)")
                report.downloaded.append(path)
                guard !options.dryRun else { continue }
                try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
                try LocalFS.write(got.data, to: localDir.appendingPathComponent(name), replacing: false)
            case (false, nil):
                break
            }
        }
    }

    // MARK: synced, unsynced changes (design §5.5)

    /// At the end of a complete two-way run: this device's `synced` time in its own summaries file.
    func recordOwnSynced() {
        guard options.recordSynced, !options.dryRun, !options.pushOnly, !options.pullOnly, options.partial == nil,
              // A provider's late file is no more a failure here than an arriving one (P5).
              !report.errors.contains(where: { $0.kind != .arrivalStall }),
              // A large blob left for a longer run is a change this device has not sent yet (offline audit P3).
              report.deferred.isEmpty,
              let v = epochJudge, let me = v.writerDevice, options.deviceID == nil || options.deviceID == me else { return }
        do { try v.recordSynced(device: me, now: options.now, granularity: Self.syncedInterval) } catch {
            report.skipped.append(.init(path: PublishedSummaries.deviceFolderName, message: "synced time not recorded: "
                + SyncReport.printable(Self.describe(error))))
        }
    }

    /// While unlisted: this device's own changes that the target does not hold, by its sync state (the files
    /// of its write ledger whose path the last runs did not find on both sides).
    func unsyncedChangeCount() -> Int {
        guard let v = vault, let paths = try? UnsyncedChanges.paths(vault: v, states: [state]) else { return 0 }
        return paths.count
    }
}

/// This device's own changes that no target holds (key-hierarchy design §5.5: the unlisted device's count, and
/// what its Export copies): the files of its write ledger whose path no given target's sync state shows as held
/// on both sides.
public enum UnsyncedChanges {
    /// The paths, from the sync states at `stateURLs` (unreadable ones count as holding nothing).
    public static func paths(vault: Vault, stateURLs: [URL]) throws -> [String] {
        try paths(vault: vault, states: stateURLs.compactMap { (try? SyncState.load($0)) ?? nil })
    }

    /// Copies `paths` of the vault folder `vault`, as they are (age files), under their vault paths in `directory`
    /// (the unlisted device's Export, design §5.5; `sempere devices status --export`). Never over an existing file.
    /// Returns the files written.
    public static func export(_ paths: [String], from vault: URL, to directory: URL) throws -> [URL] {
        try paths.map { path in
            let target = directory.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard !FileManager.default.fileExists(atPath: target.path) else {
                throw SyncError.io("\(target.path) exists: not overwritten")
            }
            try FileManager.default.copyItem(at: vault.appendingPathComponent(path), to: target)
            return target
        }
    }

    static func paths(vault: Vault, states: [SyncState]) throws -> [String] {
        guard let ledger = vault.ledger else { return [] }
        let all = Set(try ledger.entries().map(\.path))
        return all.filter { p in
            let file = vault.url.appendingPathComponent(p)
            guard FileManager.default.fileExists(atPath: file.path) else { return false }
            let parts = p.split(separator: "/").map(String.init)
            return !states.contains { state in
                if parts.count >= 3, parts[0] == Vault.notesName { return state.files[parts.dropFirst().joined(separator: "/")] != nil }
                if parts.count == 2, parts[0] == CaptureFile.folderName { return state.inbox?[parts[1]] != nil }
                if parts.count == 2, parts[0] == NotebookRecords.folderName { return state.notebookNames?.contains(parts[1]) == true }
                if p == SharedSettings.fileName {
                    return state.mutable[p]?.hash == (try? FileDigest.sha256(of: file).hex)
                }
                return false
            }
        }.sorted()
    }
}
