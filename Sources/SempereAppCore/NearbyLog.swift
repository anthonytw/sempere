import Foundation

/// The nearby join's event log (docs/design/nearby-join.md "Diagnostics"): the last `capacity` events of the link, kept in
/// memory on this device, for the owner to copy off it without Xcode ("Copy Nearby Log" on the join and Add Device screens).
///
/// What a line may hold: the side (`home` or `join`), a short event name, 8-hex prefixes of ids, a device-name prefix,
/// counts, durations, the system's error codes and states. Never a note, a key, the six words, a request or reply body, a
/// path or a vault secret: callers pass only what `short` and `LogSafe` let through, and `record` truncates every line.
public final class NearbyLog: @unchecked Sendable {
    /// The process's one log: the transport and the model write to it, the screens read it.
    public static let shared = NearbyLog()

    public struct Event: Equatable, Sendable {
        public var date: Date
        public var side: String
        public var text: String
    }

    public static let capacity = 400
    public static let maxLine = 240

    private let lock = NSLock()
    private var events: [Event] = []
    private var _mirror: (@Sendable (String, String) -> Void)?
    private let clock: @Sendable () -> Date

    public init(clock: @escaping @Sendable () -> Date = { Date() }) { self.clock = clock }

    /// Called with (side, text) for every event, outside the lock: the app sends it to `os.Logger` (category `nearby`).
    public var mirror: (@Sendable (String, String) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _mirror }
        set { lock.lock(); _mirror = newValue; lock.unlock() }
    }

    /// Adds one event. `side` is `home` (Add Device, advertising), `join` (the joining device, browsing) or `link` (either).
    public func record(_ side: String, _ text: String) {
        let line = text.count > Self.maxLine ? String(text.prefix(Self.maxLine)) + "..." : text
        let event = Event(date: clock(), side: side, text: line)
        lock.lock()
        events.append(event)
        if events.count > Self.capacity { events.removeFirst(events.count - Self.capacity) }
        let mirror = _mirror
        lock.unlock()
        mirror?(side, line)
    }

    public var all: [Event] {
        lock.lock(); defer { lock.unlock() }
        return events
    }

    public func clear() {
        lock.lock(); events = []; lock.unlock()
    }

    /// The log as text to paste into a message: a header, then one line per event with a local time (to the millisecond, with
    /// the zone's offset: the two devices' logs are read side by side).
    public func export(appVersion: String = "", platform: String = "", zone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS xxx"
        let list = all
        var out = "Sempere nearby log (\(list.count) events)"
        if !appVersion.isEmpty { out += " app \(appVersion)" }
        if !platform.isEmpty { out += " \(platform)" }
        out += "\nNo note content, keys, words or vault secrets are in this log.\n"
        for e in list { out += "\(f.string(from: e.date)) [\(e.side)] \(e.text)\n" }
        return out
    }

    /// The first 8 characters of an identifier (a vault id, a Bonjour instance name's tail): enough to match two logs.
    public static func short(_ id: String) -> String {
        let hex = id.filter { $0.isLetter || $0.isNumber }
        return String(hex.suffix(8))
    }

    /// A device name cut to 12 characters, control characters dropped.
    public static func shortName(_ name: String) -> String {
        String(name.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint && $0.value >= 32 }.map(Character.init).prefix(12))
    }
}
