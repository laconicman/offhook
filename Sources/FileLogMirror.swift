#if DEBUG
import Foundation
import OSLog

/// Mirrors this process's unified-log lines into `Documents/offhook.log`, so a device run can be
/// pulled with `devicectl device copy from` instead of a ~270 MB `log collect` archive
/// (docs/Testing-Playbook.md §9). Modelled on partner-ios's FlatLogger `DebugOSLogFileMirror`,
/// reduced to one file: the `pjsip` category is skipped because the engine already writes every
/// level to `Library/Caches/Logs/sip-<UTC>.log`.
///
/// The actor is the whole synchronization story: the poll loop and the file appends serialize
/// on it — no queue, no lock, no `@unchecked Sendable`.
actor FileLogMirror {
    static let shared = FileLogMirror()

    /// One live file plus one rotated generation — 8 MB worst case.
    private static let maxBytes: UInt64 = 4 * 1024 * 1024

    private var store: OSLogStore?
    /// `.distantPast` on purpose: the store is scoped to this process, so the first poll exports
    /// the whole launch — including the lines logged before `start()` ran.
    private var lastDate = Date.distantPast
    /// Boundary-timestamp entries can repeat between polls; fingerprints drop the duplicates.
    private var seen = Set<String>()

    private var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("offhook.log")
    }

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    /// Callable from synchronous contexts (e.g. `App.init`); the loop hops onto the actor.
    nonisolated func start() {
        Task { await self.run() }
    }

    /// Drains pending entries now. Called on backgrounding: a suspension can end in a kill, and
    /// the poll interval would otherwise lose up to a second of the push-handling tail.
    nonisolated func flush() {
        Task { await self.poll() }
    }

    private func run() async {
        while !Task.isCancelled {
            poll()
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func poll() {
        do {
            if store == nil { store = try OSLogStore(scope: .currentProcessIdentifier) }
            guard let store else { return }
            let entries = try store.getEntries(
                at: store.position(date: lastDate),
                matching: NSPredicate(format: "subsystem BEGINSWITH %@", "io.github.laconicman")
            )
            for case let entry as OSLogEntryLog in entries {
                lastDate = max(lastDate, entry.date)
                guard entry.category != "pjsip" else { continue }
                let fingerprint = "\(entry.date.timeIntervalSince1970)|\(entry.threadIdentifier)|\(entry.category)|\(entry.composedMessage)"
                guard seen.insert(fingerprint).inserted else { continue }
                if seen.count > 2_000 { seen.removeAll(keepingCapacity: true) }
                append(line: "\(Self.stamp.string(from: entry.date)) [\(levelLetter(entry.level))] [\(entry.category)] \(entry.composedMessage)")
            }
        } catch {
            // Best-effort mirror: a broken store is recreated on the next tick.
            store = nil
        }
    }

    private func levelLetter(_ level: OSLogEntryLog.Level) -> String {
        switch level {
        case .debug: return "D"
        case .info: return "I"
        case .notice: return "N"
        case .error: return "E"
        case .fault: return "C"
        case .undefined: return "?"
        @unknown default: return "?"
        }
    }

    /// Rotates `offhook.log` to `offhook.log.1` past `maxBytes`.
    private func append(line: String) {
        let data = Data((line + "\n").utf8)
        let fm = FileManager.default
        if let size = try? fm.attributesOfItem(atPath: fileURL.path)[.size] as? UInt64,
           size + UInt64(data.count) > Self.maxBytes {
            let rotated = fileURL.appendingPathExtension("1")
            try? fm.removeItem(at: rotated)
            try? fm.moveItem(at: fileURL, to: rotated)
        }
        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(atPath: fileURL.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: fileURL) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }
}
#endif
