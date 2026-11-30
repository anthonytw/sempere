import Foundation

/// How far a "Process Now" pass has got, for the Insights screen: notes done of the notes to process (counted when the pass
/// began), the time it has run and an estimate of the time left. Pure value, with the clock passed in, so the math is tested
/// without a device; the view only draws it.
public struct InsightsPassProgress: Equatable, Sendable {
    /// Notes the pass set out to process, less those the model turned out to refuse by language (`skip`): they stay for a
    /// device whose model can write them, and the bar must still reach its end.
    public var total: Int { max(done, planned - skipped) }
    private let planned: Int
    /// Notes left to other devices (the language skips) and notes that failed (their failures are the pass's, listed at its
    /// end): both leave the total, each counted on its own so one never hides the other.
    private var languageSkipped = 0
    private var failedSkipped = 0
    private var skipped: Int { languageSkipped + failedSkipped }
    /// Notes processed so far; never more than `total`.
    public private(set) var done = 0
    /// When the pass began.
    public let started: Date
    /// Notes that already had a summary when the pass began, and every note the Status section counts (notes with text).
    /// The screen says "Notes: <before + done> of <population>", the same two numbers as Status > Processed, so the
    /// counts cannot disagree; `total` and `done` stay the pass's own work (the bar and the time left).
    public let before: Int
    public let population: Int

    /// The estimate waits for this many notes: fewer say too little about the rate.
    public static let notesBeforeEstimate = 3

    public init(total: Int, started: Date, before: Int = 0, population: Int? = nil) {
        self.planned = max(0, total)
        self.started = started
        self.before = max(0, before)
        self.population = max(population ?? self.planned, self.before + self.planned)
    }

    /// Notes with a summary now: the ones from before the pass plus this pass's.
    public var shownDone: Int { before + done }
    /// Notes the screen counts: all notes with text (never less than what is done or to do).
    public var shownTotal: Int { population }

    /// `count` more notes are processed (never past `total`, never backwards).
    public mutating func advance(by count: Int) {
        done = min(planned - skipped, done + max(0, count))
    }

    /// `count` notes of the pass are left to other devices (the model refused their language mid-pass): the pass's total
    /// shrinks by that many, so the bar finishes. The count is the whole pass's so far (the latest run's report counts them
    /// again each run), never more than the notes not yet done.
    public mutating func skip(_ count: Int) {
        languageSkipped = max(languageSkipped, min(max(0, count), planned - done - failedSkipped))
    }

    /// `count` notes of the pass failed so far (the whole pass's count, never more than the notes not yet done): they leave
    /// the total as the language skips do, so the bar ends full, and the estimate only counts notes still to make.
    public mutating func failed(_ count: Int) {
        failedSkipped = max(failedSkipped, min(max(0, count), planned - done - languageSkipped))
    }

    /// Done over total, 0...1 (0 when there is nothing to process).
    public var fraction: Double { total > 0 ? Double(done) / Double(total) : 0 }

    /// Time the pass has run at `now` (never negative).
    public func elapsed(at now: Date) -> TimeInterval { max(0, now.timeIntervalSince(started)) }

    /// Seconds left at `now`, from the average per note so far; nil until `notesBeforeEstimate` notes are done, when the
    /// rate is unknown (no time has passed) or nothing is left.
    public func estimatedRemaining(at now: Date) -> TimeInterval? {
        let spent = elapsed(at: now)
        guard done >= Self.notesBeforeEstimate, done < total, spent > 0 else { return nil }
        return spent / Double(done) * Double(total - done)
    }

    /// `seconds` rounded for saying "about …": 10-second steps under a minute (at least 10), whole minutes under an hour,
    /// 5-minute steps after that.
    public static func rounded(_ seconds: TimeInterval) -> TimeInterval {
        let s = max(0, seconds)
        if s < 60 { return max(10, (s / 10).rounded() * 10) }
        if s < 3600 { return (s / 60).rounded() * 60 }
        return (s / 300).rounded() * 300
    }
}
