import XCTest
@testable import SempereAppCore

final class NearbyLogTests: XCTestCase {
    func testKeepsTheLastEventsAndTruncatesLongLines() {
        let log = NearbyLog()
        for i in 0..<(NearbyLog.capacity + 25) { log.record("join", "event \(i)") }
        XCTAssertEqual(log.all.count, NearbyLog.capacity)
        XCTAssertEqual(log.all.first?.text, "event 25")
        log.record("home", String(repeating: "x", count: 1000))
        XCTAssertLessThanOrEqual(log.all.last?.text.count ?? 0, NearbyLog.maxLine + 3)
    }

    func testExportHasLocalTimesSidesAndTheNoSecretsNote() throws {
        let log = NearbyLog(clock: { Date(timeIntervalSince1970: 1_800_000_000.123) })
        log.record("home", "listener: ready")
        let text = log.export(appVersion: "1.4 (122)", platform: "iOS", zone: try XCTUnwrap(TimeZone(identifier: "America/New_York")))
        XCTAssertTrue(text.contains("app 1.4 (122) iOS"))
        XCTAssertTrue(text.contains("-05:00 [home] listener: ready") || text.contains("-04:00 [home] listener: ready"), text)
        XCTAssertTrue(text.contains("No note content, keys, words or vault secrets"))
    }

    func testIdsAndNamesAreCut() {
        XCTAssertEqual(NearbyLog.short("Sempere-0123456789ab"), "456789ab")
        XCTAssertEqual(NearbyLog.short("9F8E7D6C-5B4A-3210-FEDC-BA9876543210"), "76543210")
        XCTAssertEqual(NearbyLog.shortName("A very long device name indeed"), "A very long ")
    }

    func testMirrorGetsEveryEvent() {
        let log = NearbyLog()
        let seen = NearbyLogSeen<[String]>([])
        log.mirror = { side, text in seen.update { $0.append("\(side):\(text)") } }
        log.record("join", "a")
        XCTAssertEqual(seen.value, ["join:a"])
    }
}

private final class NearbyLogSeen<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T { lock.lock(); defer { lock.unlock() }; return v }
    func update(_ f: (inout T) -> Void) { lock.lock(); f(&v); lock.unlock() }
}
