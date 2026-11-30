import Foundation
import Sempere
import VaultTestSupport
import XCTest
@testable import SempereInsights

/// Devices of one vault in different languages (the owner's phone in Spanish, the Mac in English; docs/design/1.2-note-insights.md
/// D22): Apple's on-device model supports the languages of the device it runs on, so the two devices' models differ. A model
/// that cannot write a note's language leaves the note to a device whose model can, without a failure or a back-off, and
/// says so; every device reads what the others made.
extension InsightsEveryDeviceTests {
    func spanishNotes() throws -> [InsightsNoteInput] {
        try inputs().map { n in var m = n; m.language = "es"; return m }
    }

    func updater(_ vault: Vault, model: FakeModelProvider?, memo: URL? = nil, _ edit: (inout InsightsUpdateOptions) -> Void = { _ in },
                 notes: [InsightsNoteInput]) async throws -> InsightsUpdateReport {
        var o = InsightsUpdateOptions()
        o.now = now
        o.platform = .init(platform: vault.writerDevice == a.writerDevice ? "mac" : "ios", os: "27.2")
        o.failureMemo = memo
        o.ignoreSettle = true
        edit(&o)
        let isA = vault.writerDevice == a.writerDevice
        return try await InsightsUpdater(vault: vault, model: model, embedder: nil, deviceState: isA ? stateA : stateB, app: "test/1")
            .run(o, notes: notes)
    }

    /// The Mac's model has no Spanish: its pass leaves the Spanish notes alone (no failure, no back-off memo), says why, and
    /// the phone's summaries are what the Mac shows once they arrive.
    func testADeviceWhoseModelLacksTheNotesLanguageLeavesThemToAnotherAndSaysSo() async throws {
        for (i, t) in Self.physics.enumerated() { try note("N\(i)", t) }
        let notes = try spanishNotes()
        // The Mac runs the phone's OS major: a summary made under another one is stale for it by design (D10), and a Mac
        // that cannot write Spanish would then report the phone's summaries as notes it must leave.
        var noSpanish = FakeModelProvider.Script(); noSpanish.unsupportedLanguages = ["es"]
        noSpanish.identity = model().identity
        let mac = FakeModelProvider(noSpanish), phone = model()
        let memo = tmp.appendingPathComponent("mac-memo.json")
        let copy = tmp.appendingPathComponent("B.sempere")
        try FileManager.default.copyItem(at: a.url, to: copy)
        let iphone = try TestVaults.open(at: copy, identity: ib)

        let r = try await updater(a, model: mac, memo: memo, notes: notes)
        XCTAssertEqual(r.generated, [])
        XCTAssertEqual(r.failures, [:], "not a failure")
        XCTAssertEqual(r.unsupportedLanguages, ["es": 3])
        XCTAssertEqual(InsightsPassOutcome.of([r], availability: .available), .languageUnsupported(["es"]))
        XCTAssertEqual(r.backedOff, 0)
        let second = try await updater(a, model: mac, memo: memo, notes: notes)
        XCTAssertEqual(second.unsupportedLanguages, ["es": 3], "asked again every pass: nothing was remembered as failed")
        XCTAssertEqual(second.backedOff, 0)

        // A "Process Now" count (a dry plan) does not count them as notes this device will do.
        let plan = try await updater(a, model: mac, { $0.dryRun = true; $0.planOnly = true }, notes: notes)
        XCTAssertEqual(plan.generated, [])

        // The phone, whose model has Spanish, makes them; the Mac then shows them current and has nothing left to say.
        let rp = try await updater(iphone, model: phone, notes: notes)
        XCTAssertEqual(rp.generated.count, 3)
        try deliver(from: iphone, to: a)
        for n in notes { XCTAssertEqual(InsightsReader(vault: a).show(n).state, "current") }
        let again = try await updater(a, model: mac, notes: notes)
        XCTAssertEqual(again.unsupportedLanguages, [:], "made elsewhere: nothing to leave")
        XCTAssertEqual(InsightsPassOutcome.of([again], availability: .available), .nothingToDo)
    }

    /// The insight language decides what a device must be able to write: a model without it makes nothing, whatever the
    /// notes' language, and the device whose model has it does.
    func testTheInsightLanguageMustBeSupportedToWrite() async throws {
        for (i, t) in Self.physics.enumerated() { try note("N\(i)", t) }
        try InsightsSettingsWrite.setLanguage("es", vault: a, now: now)
        let notes = try inputs()   // English notes, Spanish summaries wanted
        var noSpanish = FakeModelProvider.Script(); noSpanish.unsupportedLanguages = ["es"]
        let r = try await updater(a, model: FakeModelProvider(noSpanish), notes: notes)
        XCTAssertEqual(r.generated, [])
        XCTAssertEqual(r.unsupportedLanguages, ["es": 3])
        XCTAssertEqual(r.failures, [:])
    }
}
