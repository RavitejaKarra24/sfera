import Foundation
import os

/// Sfera's diary: what you did, what macOS did with your devices and what the audio did.
/// It's the source of truth when something goes wrong ("it stopped at 10 pm"), so it
/// records events, not guesses.
///
/// - File: `~/Library/Logs/Sfera.log`. At 1 MB it becomes `Sfera.1.log` (the one before
///   that `Sfera.2.log`), so about a week of listening is kept.
/// - Line: `2026-12-01 10:15:07.123 +0530 [area] message`, local time.
/// - Also sent to the unified log: `log show --predicate 'subsystem == "dev.sfera"' --last 1h`.
///
/// Never called from the audio thread (the IOProc only bumps counters that the main
/// thread reads and logs).
enum Log {
    enum Area: String {
        /// Launch, quit, version, crashes.
        case app
        /// Something you did: on/off, settings, the menu.
        case user
        /// Which route Sfera built, closed or rebuilt, and why.
        case route
        /// Devices plugged/unplugged, the Mac's output, sample rates, which apps play where.
        case device
        /// What Sfera hears and plays: sound arriving, silence, content kind.
        case audio
        /// Faults and recoveries: IO stopped, silent reads, DSP resets, overloads.
        case health
        /// Sleep and wake.
        case system
        /// A periodic summary while listening.
        case beat
        /// "Log a Problem Now" from the menu: a full snapshot.
        case mark
    }

    static let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
    static let url = directory.appendingPathComponent("Sfera.log")
    static let maxBytes = 1 << 20
    /// Rotated files kept besides the live one.
    static let keep = 2

    private static let queue = DispatchQueue(label: "dev.sfera.log", qos: .utility)
    private static let system = Logger(subsystem: "dev.sfera", category: "sfera")
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS Z"
        return f
    }()
    // Only touched on `queue`.
    nonisolated(unsafe) private static var handle: FileHandle?
    nonisolated(unsafe) private static var size = 0

    static func write(_ area: Area, _ message: String) {
        // Stamp on the caller's thread, so the order and time are when it happened.
        let line = "\(formatter.string(from: Date())) [\(area.rawValue)] \(message)\n"
        system.log("[\(area.rawValue, privacy: .public)] \(message, privacy: .public)")
        queue.async { append(Data(line.utf8)) }
    }

    /// Several lines under one heading (snapshots), written together.
    static func write(_ area: Area, _ title: String, lines: [String]) {
        write(area, ([title] + lines.map { "    " + $0 }).joined(separator: "\n"))
    }

    /// Waits until everything written so far is on disk (quit).
    static func flush() {
        queue.sync { try? handle?.synchronize() }
    }

    private static func append(_ data: Data) {
        if handle == nil { open() }
        if size + data.count > maxBytes { rotate(); open() }
        guard let handle else { return }
        do {
            try handle.write(contentsOf: data)
            size += data.count
        } catch {
            try? handle.close()
            self.handle = nil
        }
    }

    private static func open() {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        size = Int((try? h.seekToEnd()) ?? 0)
        handle = h
    }

    /// Sfera.log → Sfera.1.log → Sfera.2.log; the oldest is dropped.
    private static func rotate() {
        try? handle?.close()
        handle = nil
        let fm = FileManager.default
        func numbered(_ i: Int) -> URL { directory.appendingPathComponent("Sfera.\(i).log") }
        try? fm.removeItem(at: numbered(keep))
        if keep > 1 {
            for i in stride(from: keep - 1, through: 1, by: -1) { try? fm.moveItem(at: numbered(i), to: numbered(i + 1)) }
        }
        try? fm.moveItem(at: url, to: numbered(1))
    }
}

/// Small formatting helpers for log lines.
enum LogFormat {
    /// "−23.4 dB", "silent", or "NaN".
    static func db(_ x: Float) -> String {
        guard x.isFinite else { return "NaN" }
        guard x > 0 else { return "silent" }
        return String(format: "%.1f dB", 20 * log10(x))
    }

    static func seconds(_ t: TimeInterval) -> String {
        t < 120 ? String(format: "%.1f s", t) : String(format: "%.0f min", t / 60)
    }
}
