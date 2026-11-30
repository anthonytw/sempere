import Foundation
import SempereInsights

/// The note counts the Note Insights screen shows, in one model so no two lines use a different total.
///
/// - `notes`: live (not in Recently Deleted) notes with text. Every "of N" on the screen is this number.
/// - `processed`: of those, the notes with a current summary. During a "Process Now" pass it is the pass's own count
///   (notes done before it plus its progress), so the status line and the progress line cannot drift apart between
///   refreshes of the status.
/// - `mapped`: notes the map shows right now (the shared map's notes that still exist, plus the ones this device placed).
/// - `unmapped`: notes with text that are not in the map yet (not embedded yet); said as its own line.
/// - `withoutText`: live notes with no text: not counted in `notes`, never processed or mapped; said as its own line.
public struct InsightsCounts: Equatable, Sendable {
    public var notes: Int
    public var processed: Int
    public var mapped: Int
    public var unmapped: Int
    public var withoutText: Int

    public init(status s: InsightsReader.Status, mapNodes: Int?, progress: InsightsPassProgress?) {
        notes = max(s.notes, progress?.shownTotal ?? 0)
        processed = min(notes, progress?.shownDone ?? s.processed)
        withoutText = s.withoutText
        let m = mapNodes ?? s.map?.notes ?? 0
        mapped = min(m, notes)
        unmapped = s.map == nil && mapNodes == nil ? 0 : max(0, notes - mapped)
    }
}
