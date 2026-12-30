import Foundation

struct SessionRecord: Codable, Identifiable {
    var id = UUID()
    var start: Date
    var end: Date?
    var source: String
    var attempt = false
    var interrupted = false
}

struct SessionHistory {
    private(set) var records: [SessionRecord] = []
    private(set) var pending: SessionRecord?
    private var lastSeen: Date?
    private var pid: Int32?

    init(records: [SessionRecord] = []) {
        self.records = records
    }

    mutating func observe(_ open: Bool?, at now: Date, pid current: Int32, source: String) {
        if let lastSeen, (current != 0 && current != pid) || now.timeIntervalSince(lastSeen) > 5 {
            interrupt()
        }
        guard let open else { return }
        lastSeen = now
        pid = current
        if open {
            if pending == nil { pending = SessionRecord(start: now, source: source) }
        } else if var row = pending {
            row.end = now
            records.append(row)
            pending = nil
        }
    }

    mutating func interrupt() {
        if var row = pending {
            row.interrupted = true
            records.append(row)
            pending = nil
        }
    }

    static func legacy(_ text: String, source: String) -> [SessionRecord] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Australia/Sydney")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        var result = [SessionRecord]()
        var row: SessionRecord?
        for line in text.components(separatedBy: .newlines) {
            let parts = line.components(separatedBy: "] Skydive: ")
            guard parts.count == 2, let time = formatter.date(from: String(parts[0].dropFirst())) else { continue }
            let change = parts[1].components(separatedBy: " -> ")
            guard change.count == 2 else { continue }
            if change[0] == "Checking…" || change[0] == "Stopped" {
                if var lost = row { lost.interrupted = true; result.append(lost); row = nil }
            }
            switch change[1] {
            case "Stopped":
                if var closed = row { closed.end = time; result.append(closed); row = nil }
            case "Listening", "Working", "Voice paused", "Connecting…":
                if row == nil { row = SessionRecord(start: time, source: source, attempt: true) }
                if ["Listening", "Working"].contains(change[1]) { row?.attempt = false }
            default:
                if var lost = row { lost.interrupted = true; result.append(lost); row = nil }
            }
        }
        if var lost = row { lost.interrupted = true; result.append(lost) }
        return result
    }
}
