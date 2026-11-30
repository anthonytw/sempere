import Foundation
@testable import SempereAppCore
import SempereInsights
import Testing

/// The one model behind the Note Insights counts (`InsightsCounts`): every "of N" is the notes with text, and a pass's
/// progress line says the same numbers as the Status line.
struct InsightsCountsTests {
    /// `Status` has no public initializer (the reader makes it): build one the way the CLI's `--json` shows it.
    func status(notes: Int = 614, processed: Int = 20, withoutText: Int = 0, mapNotes: Int? = 605) throws -> InsightsReader.Status {
        var json: [String: Any] = [
            "enabled": true, "notes": notes, "processed": processed, "stale": 0, "missing": notes - processed,
            "withoutText": withoutText, "capableDevices": [String](), "language": "en", "leftOutByUpgrade": [String](),
            "compatibility": "compatible", "devices": [Any](), "ignoredFiles": 0,
        ]
        if let mapNotes {
            json["map"] = ["device": "abcdef01", "written": 0, "key": "", "notes": mapNotes, "clusters": 39] as [String: Any]
        }
        return try JSONDecoder().decode(InsightsReader.Status.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func theMapCountIsLiveAndTheGapIsExplained() throws {
        let c = InsightsCounts(status: try status(), mapNodes: 610, progress: nil)
        #expect(c.notes == 614 && c.processed == 20)
        #expect(c.mapped == 610 && c.unmapped == 4, "the drawn map's count, not the map file's 605")
        let file = InsightsCounts(status: try status(), mapNodes: nil, progress: nil)
        #expect(file.mapped == 605 && file.unmapped == 9)
        #expect(InsightsCounts(status: try status(mapNotes: nil), mapNodes: nil, progress: nil).unmapped == 0, "no map yet: nothing to explain")
    }

    @Test func aPassShowsTheStatusNumbersWhileItRuns() throws {
        // 1 note of 614 was already done; the pass found 612 to do (one is open in an editor).
        var p = InsightsPassProgress(total: 612, started: Date(timeIntervalSince1970: 0), before: 1, population: 614)
        p.advance(by: 19)
        let c = InsightsCounts(status: try status(processed: 1), mapNodes: nil, progress: p)
        #expect(c.processed == 20 && c.notes == 614, "Processed 20 of 614, as the progress line says")
        #expect(p.shownDone == 20 && p.shownTotal == 614)
        // The status refreshes mid-pass (a stale 5 or an already-current 20): the pass's count wins, so they never differ.
        #expect(InsightsCounts(status: try status(processed: 20), mapNodes: nil, progress: p).processed == 20)
        #expect(p.fraction == 19.0 / 612, "the bar is the pass's own work")
    }

    @Test func withoutTextNotesAreNotInTheTotal() throws {
        let c = InsightsCounts(status: try status(notes: 600, processed: 600, withoutText: 9, mapNotes: 600), mapNodes: nil, progress: nil)
        #expect(c.notes == 600 && c.withoutText == 9 && c.unmapped == 0)
    }
}
