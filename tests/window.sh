#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Exercise the real AppKit panel offscreen, without account or session access.
sed -e '/^@main/,$d' -e 's/panel.orderFrontRegardless()/panel.orderOut(nil)/g' -e '/Task { await refresh() }/d' -e 's/private let panel: FloatingHUDPanel/let panel: FloatingHUDPanel/' SkydiveUsageApp.swift > "$tmp/HUD.swift"
sed '/^    init() {/,/^    }/c\
    init() { status = "Closed" }
' SessionMonitor.swift > "$tmp/Monitor.swift"
cat >> "$tmp/HUD.swift" <<'SWIFT'
@main struct WindowTest {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let defaults = UserDefaults.standard
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.45)) }
        let store = UsageStore()
        let controller = HUDWindowController(store: store)
        for pos in [NSPoint(x: 9, y: 6), NSPoint(x: 170, y: 190), NSPoint(x: NSScreen.screens[0].frame.maxX - 145, y: NSScreen.screens[0].frame.maxY - 90)] {
            controller.panel.onDragEnded?(pos)
            settle()
            for active in [true, false] {
                store.isExpanded = true
                settle()
                store.sessions.status = active ? "Open" : "Closed"
                settle()
                let expanded = controller.panel.frame
                var frames: [NSRect] = []
                let observer = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: controller.panel, queue: nil) { note in
                    frames.append((note.object as! NSWindow).frame)
                }
                store.toggleDetails()
                settle()
                NotificationCenter.default.removeObserver(observer)
                let compact = controller.panel.frame
                if expanded.origin == pos {
                    guard frames.allSatisfy({ $0.origin == pos }) else { print("Drift", frames); exit(1) }
                }
                print("expanded",expanded,"compact",compact)
                guard expanded.height > 200, expanded.width >= 340,
                      compact.origin == pos, compact.width == 134, compact.height == store.dockHeight else { exit(1) }
            }
        }
        defaults.set(false, forKey: "skydiveUsage.hasCustomPosition")
        store.isExpanded = true
        settle()
        store.toggleDetails()
        settle()
        let frame = controller.panel.frame
        guard NSScreen.screens.contains(where: { frame.minY == $0.frame.minY + 5 && frame.minX == $0.frame.minX + 8 }) else { exit(1) }
        print("Pinned and custom position checks passed")
    }
}
SWIFT
swiftc -parse-as-library "$tmp/HUD.swift" "$tmp/Monitor.swift" SessionHistory.swift -o "$tmp/WindowTest"
"$tmp/WindowTest"
