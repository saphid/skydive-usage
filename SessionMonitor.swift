import AppKit
import ApplicationServices
import SwiftUI

enum SessionProbe {
    // Never launch, activate, send input, or request permission.
    static func read(_ pid: pid_t) -> Bool? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        func value(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
            var result: CFTypeRef?
            guard AXUIElementCopyAttributeValue(node, key as CFString, &result) == .success else { return nil }
            return result
        }
        func children(_ node: AXUIElement) -> [AXUIElement] {
            value(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        func title(_ node: AXUIElement) -> String? { value(node, kAXTitleAttribute) as? String }
        guard let bar = value(app, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID(),
              let session = children(bar as! AXUIElement).first(where: { title($0) == "Session" }),
              let menu = children(session).first,
              let stop = children(menu).first(where: { title($0) == "Stop Skydive" }) else { return nil }
        return value(stop, kAXEnabledAttribute) as? Bool
    }
}

@MainActor
final class SessionMonitor: ObservableObject {
    @Published var status = "Checking"
    private(set) var history = SessionHistory()
    @Published var warning: String?
    @Published var readable = AXIsProcessTrusted()
    let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state/skydive-usage")
    private var file: URL { directory.appendingPathComponent("sessions.json") }
    private var timer: Timer?
    private var probing = false
    private var writable = true
    private let host = ProcessInfo.processInfo.hostName.components(separatedBy: ".")[0]

    init() {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: file.path) {
                var rows = try JSONDecoder().decode([SessionRecord].self, from: Data(contentsOf: file))
                for i in rows.indices where rows[i].end == nil { rows[i].interrupted = true }
                history = SessionHistory(records: rows)
            } else {
                let log = directory.appendingPathComponent("legacy-transitions.log")
                if FileManager.default.fileExists(atPath: log.path) {
                    history = SessionHistory(records: SessionHistory.legacy(try String(contentsOf: log, encoding: .utf8), source: "Legacy"))
                    save()
                }
            }
        } catch { writable = false; warning = "History unavailable · existing file preserved" }
        sample()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sample() }
        }
    }

    private func save() {
        guard writable else { return }
        do {
            var rows = history.records
            if let row = history.pending { rows.append(row) }
            try JSONEncoder().encode(rows).write(to: file, options: .atomic)
            warning = nil
        } catch { warning = "Could not save session history" }
    }

    private func sample() {
        guard !probing else { return }
        let trusted = AXIsProcessTrusted()
        if readable != trusted { readable = trusted }
        if UserDefaults.standard.object(forKey: "sessionAccess") as? Bool != trusted {
            UserDefaults.standard.set(trusted, forKey: "sessionAccess")
        }
        let apps = NSWorkspace.shared.runningApplications.filter {
            ["com.openai.sky.dive", "com.openai.sky.dive.dev"].contains($0.bundleIdentifier ?? "")
        }
        guard let app = apps.first else { record(false, pid: 0); return }
        guard apps.count == 1 else { record(nil, pid: -1); return }
        let pid = app.processIdentifier
        probing = true
        Task {
            let open = await Task.detached(priority: .utility) { SessionProbe.read(pid) }.value
            probing = false
            if !app.isTerminated { record(open, pid: pid) }
            else { sample() }
        }
    }

    private func record(_ open: Bool?, pid: pid_t) {
        let next = open.map { $0 ? "Open" : "Closed" } ?? "Unknown"
        if status != next { status = next }
        let previous = history.pending?.id
        var copy = history
        copy.observe(open, at: Date(), pid: pid, source: host)
        history = copy
        if previous != copy.pending?.id { objectWillChange.send(); save() }
    }
}

struct SessionHistoryView: View {
    @ObservedObject var monitor: SessionMonitor
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Skydive · " + monitor.status, systemImage: "clock.arrow.circlepath")
                .font(.headline).foregroundStyle(monitor.status == "Open" ? Color.orange : Color.primary)
            Text("Live on this Mac · shared quota includes Codex").font(.caption).foregroundStyle(.secondary)
            if !monitor.readable {
                Text("Enable Accessibility for Skydive Usage to detect sessions when the app runs.").font(.caption).foregroundStyle(.orange)
            } else if monitor.status == "Unknown" {
                Text("Cannot read session state. Check Accessibility for Skydive Usage and the Skydive Session menu.").font(.caption)
            }
            if let warning = monitor.warning { Text(warning).foregroundStyle(.orange) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if let row = monitor.history.pending { entry(row) }
                    ForEach(monitor.history.records.reversed()) { entry($0) }
                    if monitor.history.records.isEmpty && monitor.history.pending == nil {
                        Text("No sessions observed yet").foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 145)
        }
    }
    func entry(_ row: SessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(row.source + (row.attempt ? " · Connection attempt" : " · Session")).font(.caption.bold())
            Text(row.start.formatted(date: .abbreviated, time: .standard) + " → " +
                 (row.end.map { $0.formatted(date: Calendar.current.isDate(row.start, inSameDayAs: $0) ? .omitted : .abbreviated, time: .standard) }
                  ?? (row.interrupted || monitor.status != "Open" ? "End unknown" : "Open")))
                .font(.caption.monospacedDigit())
            Divider()
        }
    }
}
