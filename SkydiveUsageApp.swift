import AppKit
import ApplicationServices
import Combine
import Foundation
import SwiftUI

// MARK: - API Models

struct UsageResponse: Decodable, Sendable {
    let planType: String?
    let showUnifiedUsageInSettings: Bool?
    let rateLimit: RateLimit?
    let credits: CreditsInfo?
    let modelUsage: [String: ModelAvailability]?
    let ambientUsage: AmbientUsage?
    let spendControl: SpendControl?
    let rateLimitResetCredits: ResetCredits?

    enum CodingKeys: String, CodingKey {
        case planType = "plan_type"
        case showUnifiedUsageInSettings = "show_unified_usage_in_settings"
        case rateLimit = "rate_limit"
        case credits
        case modelUsage = "model_usage"
        case ambientUsage = "ambient_usage"
        case spendControl = "spend_control"
        case rateLimitResetCredits = "rate_limit_reset_credits"
    }
}

struct RateLimit: Decodable, Sendable {
    let allowed: Bool?
    let limitReached: Bool?
    let primaryWindow: RateWindow?
    let secondaryWindow: RateWindow?

    enum CodingKeys: String, CodingKey {
        case allowed
        case limitReached = "limit_reached"
        case primaryWindow = "primary_window"
        case secondaryWindow = "secondary_window"
    }
}

struct RateWindow: Decodable, Sendable, Identifiable {
    let usedPercent: Double
    let limitWindowSeconds: Int?
    let resetAfterSeconds: Int?
    let resetAt: Double?

    var id: String { "\(limitWindowSeconds ?? 0)-\(Int(resetAt ?? 0))" }
    var leftPercent: Double { max(0, min(100, 100 - usedPercent)) }

    var elapsedPercent: Double? {
        guard let win = limitWindowSeconds, win > 0, let rem = resetAfterSeconds else { return nil }
        return max(0, min(100, Double(win - rem) / Double(win) * 100.0))
    }

    var title: String {
        guard let sec = limitWindowSeconds, sec > 0 else { return "Usage limit" }
        let hours = Double(sec) / 3600.0
        if abs(hours - 168) < 1 { return "Weekly limit" }
        if abs(hours - 5) < 0.25 { return "5-hour limit" }
        if hours >= 24 && sec % 86400 == 0 { return "\(sec / 86400)-day limit" }
        return "\(Int(hours.rounded()))h limit"
    }

    var resetCountdown: String {
        guard let rem = resetAfterSeconds else { return "unknown" }
        let total = max(0, rem)
        let days = total / 86400
        let hours = (total % 86400) / 3600
        let mins = (total % 3600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(mins)m" }
        return "\(mins)m"
    }

    var resetDateString: String {
        guard let ts = resetAt else { return "" }
        let date = Date(timeIntervalSince1970: ts)
        let fmt = DateFormatter()
        fmt.dateFormat = "EEE MMM d, h:mm a"
        return fmt.string(from: date)
    }

    enum CodingKeys: String, CodingKey {
        case usedPercent = "used_percent"
        case limitWindowSeconds = "limit_window_seconds"
        case resetAfterSeconds = "reset_after_seconds"
        case resetAt = "reset_at"
    }
}

struct CreditsInfo: Decodable, Sendable {
    let hasCredits: Bool?
    let unlimited: Bool?
    let overageLimitReached: Bool?
    let balance: String?

    enum CodingKeys: String, CodingKey {
        case hasCredits = "has_credits"
        case unlimited
        case overageLimitReached = "overage_limit_reached"
        case balance
    }
}

struct ModelAvailability: Decodable, Sendable {
    let available: Bool?
    let availableAt: Double?
    let creditsWouldEnable: Bool?

    enum CodingKeys: String, CodingKey {
        case available
        case availableAt = "available_at"
        case creditsWouldEnable = "credits_would_enable"
    }
}

struct AmbientUsage: Decodable, Sendable {
    let `default`: AmbientDefault?
}

struct AmbientDefault: Decodable, Sendable {
    let source: AmbientSource?
}

struct AmbientSource: Decodable, Sendable {
    let kind: String?
    let heading: String?
}

struct SpendControl: Decodable, Sendable {
    let reached: Bool?
}

struct ResetCredits: Decodable, Sendable {
    let availableCount: Int?
    let applicableAvailableCount: Int?

    enum CodingKeys: String, CodingKey {
        case availableCount = "available_count"
        case applicableAvailableCount = "applicable_available_count"
    }
}

// MARK: - Auth Loader & Client

private struct CodexAuthFile: Decodable {
    struct Tokens: Decodable {
        let accessToken: String?
        let accountId: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case accountId = "account_id"
        }
    }

    let tokens: Tokens?
    let lastRefresh: String?

    enum CodingKeys: String, CodingKey {
        case tokens
        case lastRefresh = "last_refresh"
    }
}

struct UsageFetchError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum SkydiveUsageClient {
    static let endpoint = URL(string: "https://chatgpt.com/backend-api/wham/usage")!

    static func candidateAuthURLs() -> [URL] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var candidates: [URL] = []
        if let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"], !codexHome.isEmpty {
            let expanded = (codexHome as NSString).expandingTildeInPath
            candidates.append(URL(fileURLWithPath: expanded).appendingPathComponent("auth.json"))
        }
        candidates.append(home.appendingPathComponent(".codex-t3/auth.json"))
        candidates.append(home.appendingPathComponent(".codex/auth.json"))

        var unique: [URL] = []
        for url in candidates where fm.fileExists(atPath: url.path) {
            if !unique.contains(where: { $0.standardizedFileURL == url.standardizedFileURL }) {
                unique.append(url)
            }
        }

        return unique.sorted { sortKey(for: $0) > sortKey(for: $1) }
    }

    private static func sortKey(for url: URL) -> (String, TimeInterval) {
        let refresh: String
        if let data = try? Data(contentsOf: url),
           let parsed = try? JSONDecoder().decode(CodexAuthFile.self, from: data) {
            refresh = parsed.lastRefresh ?? ""
        } else {
            refresh = ""
        }
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970) ?? 0
        return (refresh, mtime)
    }

    static func fetch() async throws -> (UsageResponse, String) {
        let urls = candidateAuthURLs()
        guard !urls.isEmpty else {
            throw UsageFetchError(message: "No auth.json found in ~/.codex-t3 or ~/.codex.")
        }

        var lastError: Error = UsageFetchError(message: "Unable to load ChatGPT credentials.")
        for url in urls {
            do {
                let raw = try Data(contentsOf: url)
                let auth = try JSONDecoder().decode(CodexAuthFile.self, from: raw)
                guard let token = auth.tokens?.accessToken, !token.isEmpty else {
                    lastError = UsageFetchError(message: "No ChatGPT OAuth token in \(url.path).")
                    continue
                }

                var req = URLRequest(url: endpoint)
                req.httpMethod = "GET"
                req.timeoutInterval = 15
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                if let accountId = auth.tokens?.accountId, !accountId.isEmpty {
                    req.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-ID")
                }
                req.setValue("Codex Desktop", forHTTPHeaderField: "originator")
                req.setValue("chatgpt", forHTTPHeaderField: "OAI-App-Brand")
                req.setValue("1", forHTTPHeaderField: "x-openai-codex-pricing-chooser")
                req.setValue("application/json", forHTTPHeaderField: "Accept")

                let (data, response) = try await URLSession.shared.data(for: req)
                guard let http = response as? HTTPURLResponse else {
                    throw UsageFetchError(message: "Invalid response from ChatGPT usage endpoint.")
                }
                if http.statusCode == 401 || http.statusCode == 403 {
                    lastError = UsageFetchError(message: "Session expired (HTTP \(http.statusCode)). Re-open Skydive or Codex to refresh.")
                    continue
                }
                guard (200...299).contains(http.statusCode) else {
                    throw UsageFetchError(message: "Usage API returned HTTP \(http.statusCode).")
                }

                let decoded = try JSONDecoder().decode(UsageResponse.self, from: data)
                return (decoded, url.path)
            } catch {
                lastError = error
            }
        }
        throw lastError
    }
}

// MARK: - ViewModel

@MainActor
final class UsageStore: ObservableObject {
    @Published var usage: UsageResponse?
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var lastUpdated: Date?
    @Published var authSource: String?
    @Published var isExpanded = false
    @Published var isHovering = false
    @Published var dockHeight: CGFloat = 61
    @Published var ultraCompact = false
    @Published var hideInFullScreen: Bool = {
        if UserDefaults.standard.object(forKey: "skydiveUsage.hideInFullScreen") == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: "skydiveUsage.hideInFullScreen")
    }() {
        didSet {
            UserDefaults.standard.set(hideInFullScreen, forKey: "skydiveUsage.hideInFullScreen")
        }
    }

    private var timer: Timer?

    init() {
        Task { await refresh() }
        // Poll every 60 seconds so the on-screen HUD stays fresh during active Skydive sessions
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.refresh()
            }
        }
    }

    var windows: [RateWindow] {
        var result: [RateWindow] = []
        if let p = usage?.rateLimit?.primaryWindow { result.append(p) }
        if let s = usage?.rateLimit?.secondaryWindow { result.append(s) }
        return result
    }

    var primaryWindow: RateWindow? { windows.first }

    var primaryLeftPercent: Double? { primaryWindow?.leftPercent }

    var primaryLeftInt: Int? {
        guard let pct = primaryLeftPercent else { return nil }
        return Int(pct.rounded())
    }

    var menuBarLabel: String {
        if let pct = primaryLeftInt { return "\(pct)%" }
        if isLoading { return "…" }
        return "—"
    }

    var planLabel: String {
        switch (usage?.planType ?? "").lowercased() {
        case "promax": return "Pro Max"
        case "pro": return "Pro"
        case "plus": return "Plus"
        case "team": return "Team"
        case "enterprise": return "Enterprise"
        case "": return "ChatGPT"
        default: return (usage?.planType ?? "ChatGPT").capitalized
        }
    }

    var isAllowed: Bool {
        (usage?.rateLimit?.allowed ?? true) && !(usage?.rateLimit?.limitReached ?? false)
    }

    func tint(for leftPercent: Double) -> Color {
        if leftPercent <= 15 { return Color(red: 0.96, green: 0.30, blue: 0.30) }
        if leftPercent <= 35 { return Color(red: 0.96, green: 0.62, blue: 0.16) }
        return Color(red: 0.18, green: 0.82, blue: 0.48)
    }

    func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let (resp, source) = try await SkydiveUsageClient.fetch()
            self.usage = resp
            self.authSource = source
            self.lastUpdated = Date()
            self.errorMessage = nil
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Floating Bottom-Left HUD Panel

final class FloatingHUDPanel: NSPanel {
    var onDragEnded: ((NSPoint) -> Void)?

    private var trackingLeftDrag = false
    private var didDrag = false
    private var dragStartMouse = NSPoint.zero
    private var dragStartOrigin = NSPoint.zero
    private let dragThreshold: CGFloat = 4.0

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        // Sit alongside the Dock layer so it lives cleanly down in the bottom-left Dock band
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        collectionBehavior = [.canJoinAllSpaces, .ignoresCycle]
        animationBehavior = .utilityWindow
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    // Allow positioning all the way down in the Dock area (screen.frame, not clamped to visibleFrame)
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        return frameRect
    }

    func applyFullScreenBehavior(hideInFullScreen: Bool) {
        if hideInFullScreen {
            collectionBehavior = [.canJoinAllSpaces, .ignoresCycle]
        } else {
            collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        }
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            trackingLeftDrag = true
            didDrag = false
            dragStartMouse = NSEvent.mouseLocation
            dragStartOrigin = frame.origin
            super.sendEvent(event)

        case .leftMouseDragged:
            guard trackingLeftDrag else {
                super.sendEvent(event)
                return
            }
            let current = NSEvent.mouseLocation
            let dx = current.x - dragStartMouse.x
            let dy = current.y - dragStartMouse.y
            if !didDrag && hypot(dx, dy) >= dragThreshold {
                didDrag = true
            }
            if didDrag {
                setFrameOrigin(NSPoint(x: dragStartOrigin.x + dx, y: dragStartOrigin.y + dy))
            } else {
                super.sendEvent(event)
            }

        case .leftMouseUp:
            guard trackingLeftDrag else {
                super.sendEvent(event)
                return
            }
            trackingLeftDrag = false
            if didDrag {
                didDrag = false
                onDragEnded?(frame.origin)
                // Consume mouseUp after drag so releasing never triggers tap-to-expand
                return
            }
            super.sendEvent(event)

        default:
            super.sendEvent(event)
        }
    }
}

@MainActor
final class HUDWindowController {
    private let panel: FloatingHUDPanel
    private let hostingView: NSHostingView<AnyView>
    private let store: UsageStore
    private var cancellables = Set<AnyCancellable>()
    private var screenObserver: Any?
    private var spaceObserver: Any?
    private var appObserver: Any?

    private let cornerInsetX: CGFloat = 8
    private let cornerInsetY: CGFloat = 5
    private let preferredScreenKey = "skydiveUsage.preferredScreenName"
    private let customPosEnabledKey = "skydiveUsage.hasCustomPosition"
    private let customPosXKey = "skydiveUsage.customPosX"
    private let customPosYKey = "skydiveUsage.customPosY"

    private var dockPollTimer: Timer?
    private var fullScreenTimer: Timer?
    private var userHidden = false
    private var hiddenByFullScreen = false

    private var hasCustomPosition: Bool {
        get { UserDefaults.standard.bool(forKey: customPosEnabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: customPosEnabledKey) }
    }

    init(store: UsageStore) {
        self.store = store
        self.panel = FloatingHUDPanel(contentRect: NSRect(x: 8, y: 5, width: 134, height: 61))
        self.hostingView = NSHostingView(rootView: AnyView(EmptyView()))
        self.hostingView.translatesAutoresizingMaskIntoConstraints = false
        self.panel.contentView = hostingView
        self.panel.applyFullScreenBehavior(hideInFullScreen: store.hideInFullScreen)

        self.panel.onDragEnded = { [weak self] newOrigin in
            Task { @MainActor in
                self?.saveCustomPosition(newOrigin)
            }
        }

        let rootView = HUDContainerView(
            store: store,
            onSnapBottomLeft: { [weak self] in self?.snapToBottomLeft(animated: true) },
            onSelectDisplay: { [weak self] screenName in self?.pinToDisplay(named: screenName, animated: true) },
            onHideWidget: { [weak self] in self?.setUserHidden(true) }
        )
        self.hostingView.rootView = AnyView(rootView)

        // Re-fit panel anchored at its current bottom-left origin whenever expansion/data/dock metrics change
        store.$isExpanded
            .combineLatest(store.$usage, store.$errorMessage, store.$ultraCompact)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _, _ in
                self?.resizeKeepingBottomLeftAnchor(animated: true)
            }
            .store(in: &cancellables)

        store.$hideInFullScreen
            .receive(on: RunLoop.main)
            .sink { [weak self] hide in
                guard let self else { return }
                self.panel.applyFullScreenBehavior(hideInFullScreen: hide)
                self.updateFullScreenVisibility()
            }
            .store(in: &cancellables)

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleScreenChange()
            }
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        spaceObserver = wsCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.updateFullScreenVisibility()
            }
        }
        appObserver = wsCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.updateFullScreenVisibility()
            }
        }

        // Gently keep Dock height aligned when anchored to bottom-left
        dockPollTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.syncDockMetricsOnly()
            }
        }

        // Detect in-space full-screen video/apps (YouTube, games, borderless fullscreen)
        fullScreenTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateFullScreenVisibility()
            }
        }

        syncDockMetrics(for: nil)
        if hasCustomPosition {
            restoreCustomPosition()
        } else {
            resizeKeepingBottomLeftAnchor(animated: false)
            pinToBottomLeft(screen: nil, animated: false)
        }
        updateFullScreenVisibility()
        if !userHidden && !hiddenByFullScreen {
            panel.orderFrontRegardless()
        }
    }

    var isVisible: Bool { !userHidden && panel.isVisible }

    func setUserHidden(_ hidden: Bool) {
        userHidden = hidden
        if hidden {
            panel.orderOut(nil)
        } else {
            hiddenByFullScreen = false
            if hasCustomPosition {
                restoreCustomPosition()
            } else {
                syncDockMetricsAndPin(animated: false)
            }
            updateFullScreenVisibility()
            if !hiddenByFullScreen {
                panel.orderFrontRegardless()
            }
        }
    }

    func show() {
        setUserHidden(false)
    }

    func toggleVisibility() {
        setUserHidden(!userHidden)
    }

    func snapToBottomLeft(animated: Bool) {
        hasCustomPosition = false
        syncDockMetrics(for: nil)
        pinToBottomLeft(screen: nil, animated: animated)
        if !userHidden && !hiddenByFullScreen {
            panel.orderFrontRegardless()
        }
    }

    func pinToDisplay(named name: String, animated: Bool) {
        UserDefaults.standard.set(name, forKey: preferredScreenKey)
        hasCustomPosition = false
        let target = NSScreen.screens.first(where: { $0.localizedName == name })
        syncDockMetrics(for: target)
        pinToBottomLeft(screen: target, animated: animated)
        updateFullScreenVisibility()
    }

    private func saveCustomPosition(_ origin: NSPoint) {
        hasCustomPosition = true
        UserDefaults.standard.set(Double(origin.x), forKey: customPosXKey)
        UserDefaults.standard.set(Double(origin.y), forKey: customPosYKey)
        if let screenName = panel.screen?.localizedName {
            UserDefaults.standard.set(screenName, forKey: preferredScreenKey)
        }
        updateFullScreenVisibility()
    }

    private func restoreCustomPosition() {
        let x = CGFloat(UserDefaults.standard.double(forKey: customPosXKey))
        let y = CGFloat(UserDefaults.standard.double(forKey: customPosYKey))
        let size = fittingSize()
        var origin = NSPoint(x: x, y: y)

        // Ensure the restored origin lands on an existing connected screen
        let pointCenter = NSPoint(x: x + size.width / 2, y: y + size.height / 2)
        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(pointCenter) }) ?? resolvedScreen(nil)
        if let full = targetScreen?.frame {
            origin.x = max(full.minX, min(origin.x, full.maxX - size.width))
            origin.y = max(full.minY, min(origin.y, full.maxY - size.height))
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true, animate: false)
    }

    private func handleScreenChange() {
        syncDockMetrics(for: nil)
        if hasCustomPosition {
            restoreCustomPosition()
        } else {
            pinToBottomLeft(screen: nil, animated: false)
        }
        updateFullScreenVisibility()
    }

    private func resolvedScreen(_ explicit: NSScreen?) -> NSScreen? {
        if let explicit { return explicit }
        if let saved = UserDefaults.standard.string(forKey: preferredScreenKey),
           let match = NSScreen.screens.first(where: { $0.localizedName == saved }) {
            return match
        }
        // Default to the screen hosting the bottom Dock (or primary display)
        if let dockScreen = NSScreen.screens.first(where: { $0.visibleFrame.minY > $0.frame.minY }) {
            return dockScreen
        }
        return NSScreen.screens.first ?? NSScreen.main
    }

    /// Detects whether any app/video is currently full-screen on the display hosting this widget.
    private func isFullScreenOnWidgetScreen() -> Bool {
        guard let screen = panel.screen ?? resolvedScreen(nil),
              let primaryHeight = NSScreen.screens.first?.frame.height else {
            return false
        }

        // Convert AppKit bottom-up screen.frame to CoreGraphics top-down screen rect
        let cgScreen = CGRect(
            x: screen.frame.minX,
            y: primaryHeight - screen.frame.maxY,
            width: screen.frame.width,
            height: screen.frame.height
        )

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return false
        }

        let ignoredOwners: Set<String> = [
            "Window Server", "Dock", "Control Center", "SystemUIServer",
            "Wallpaper", "Skydive Usage", "Finder", "Notification Center",
            "Cua Driver", "Skydive"
        ]

        for entry in list {
            let owner = entry[kCGWindowOwnerName as String] as? String ?? ""
            if ignoredOwners.contains(owner) { continue }
            guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let app = NSRunningApplication(processIdentifier: pid),
                  app.activationPolicy == .regular else {
                continue
            }
            let layer = entry[kCGWindowLayer as String] as? Int ?? 0
            if layer < 0 || layer > 25 { continue }
            let alpha = entry[kCGWindowAlpha as String] as? Double ?? 1.0
            if alpha <= 0.01 { continue }
            guard let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }

            // A true full-screen window covers the entire display including the menu bar band
            let matchesOrigin = abs(bounds.minX - cgScreen.minX) <= 2 && abs(bounds.minY - cgScreen.minY) <= 2
            let matchesSize = bounds.width >= cgScreen.width - 2 && bounds.height >= cgScreen.height - 2
            if matchesOrigin && matchesSize {
                return true
            }
        }
        return false
    }

    func updateFullScreenVisibility() {
        guard !userHidden else { return }
        if !store.hideInFullScreen {
            if hiddenByFullScreen {
                hiddenByFullScreen = false
                panel.orderFrontRegardless()
            }
            return
        }

        let fullScreenNow = isFullScreenOnWidgetScreen()
        if fullScreenNow && !hiddenByFullScreen {
            hiddenByFullScreen = true
            panel.orderOut(nil)
        } else if !fullScreenNow && hiddenByFullScreen {
            hiddenByFullScreen = false
            panel.orderFrontRegardless()
        }
    }

    /// Reads the live Dock glass rect via Accessibility (when permitted) to match its height & avoid overlap.
    private func liveDockRect(on screen: NSScreen) -> CGRect? {
        guard let dockApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
            return nil
        }
        let axApp = AXUIElementCreateApplication(dockApp.processIdentifier)
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else {
            return nil
        }
        for child in children {
            var roleRef: CFTypeRef?
            var posRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleRef)
            guard (roleRef as? String) == (kAXListRole as String) else { continue }
            AXUIElementCopyAttributeValue(child, kAXPositionAttribute as CFString, &posRef)
            AXUIElementCopyAttributeValue(child, kAXSizeAttribute as CFString, &sizeRef)
            var pt = CGPoint.zero
            var sz = CGSize.zero
            if let p = posRef { AXValueGetValue(p as! AXValue, .cgPoint, &pt) }
            if let s = sizeRef { AXValueGetValue(s as! AXValue, .cgSize, &sz) }
            if sz.width > 40 && sz.height > 20 {
                if pt.x >= screen.frame.minX - 20 && pt.x < screen.frame.maxX {
                    return CGRect(origin: pt, size: sz)
                }
            }
        }
        return nil
    }

    private func syncDockMetrics(for explicitScreen: NSScreen? = nil) {
        guard let screen = resolvedScreen(explicitScreen) else { return }
        let band = screen.visibleFrame.minY - screen.frame.minY
        var targetHeight: CGFloat = band > 20 ? max(46, min(78, band - 6)) : 56
        var shouldUltraCompact = false

        if !hasCustomPosition, let dockRect = liveDockRect(on: screen) {
            targetHeight = max(46, min(78, dockRect.height))
            let availableLeftGap = dockRect.minX - screen.frame.minX - cornerInsetX - 10
            shouldUltraCompact = availableLeftGap < 134
        }

        if abs(store.dockHeight - targetHeight) > 0.5 {
            store.dockHeight = targetHeight
        }
        if store.ultraCompact != shouldUltraCompact {
            store.ultraCompact = shouldUltraCompact
        }
    }

    private func syncDockMetricsOnly() {
        guard !hasCustomPosition else { return }
        let prevH = store.dockHeight
        let prevCompact = store.ultraCompact
        syncDockMetrics(for: nil)
        if !store.isExpanded && (abs(prevH - store.dockHeight) > 0.5 || prevCompact != store.ultraCompact) {
            pinToBottomLeft(screen: nil, animated: true)
        }
    }

    private func syncDockMetricsAndPin(animated: Bool) {
        syncDockMetrics(for: nil)
        resizeKeepingBottomLeftAnchor(animated: false)
        pinToBottomLeft(screen: nil, animated: animated)
    }

    func pinToBottomLeft(screen: NSScreen? = nil, animated: Bool) {
        guard let targetScreen = resolvedScreen(screen) else { return }
        let fullFrame = targetScreen.frame
        let size = fittingSize()
        let frame = NSRect(
            x: fullFrame.minX + cornerInsetX,
            y: fullFrame.minY + cornerInsetY,
            width: size.width,
            height: size.height
        )
        panel.setFrame(frame, display: true, animate: animated)
    }

    private func fittingSize() -> NSSize {
        hostingView.layoutSubtreeIfNeeded()
        let fit = hostingView.fittingSize
        if store.isExpanded {
            return NSSize(width: max(288, ceil(fit.width)), height: max(180, ceil(fit.height)))
        }
        let h = ceil(store.dockHeight)
        let w = store.ultraCompact ? h : max(128, ceil(fit.width))
        return NSSize(width: w, height: h)
    }

    private func resizeKeepingBottomLeftAnchor(animated: Bool) {
        let size = fittingSize()
        var origin = panel.frame.origin
        if let fullFrame = (panel.screen ?? resolvedScreen(nil))?.frame {
            let minX = hasCustomPosition ? fullFrame.minX : fullFrame.minX + cornerInsetX
            let minY = hasCustomPosition ? fullFrame.minY : fullFrame.minY + cornerInsetY
            let maxX = hasCustomPosition ? fullFrame.maxX - size.width : fullFrame.maxX - size.width - cornerInsetX
            let maxY = hasCustomPosition ? fullFrame.maxY - size.height : fullFrame.maxY - size.height - cornerInsetY
            origin.x = max(minX, min(origin.x, maxX))
            origin.y = max(minY, min(origin.y, maxY))
        }
        let target = NSRect(origin: origin, size: size)
        panel.setFrame(target, display: true, animate: animated)
    }
}

// MARK: - SwiftUI HUD Views

struct GlassBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = blendingMode
        v.state = .active
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = .active
    }
}

struct HUDContainerView: View {
    @ObservedObject var store: UsageStore
    let onSnapBottomLeft: () -> Void
    let onSelectDisplay: (String) -> Void
    let onHideWidget: () -> Void

    private var cornerRadius: CGFloat {
        store.isExpanded ? 16 : min(22, store.dockHeight * 0.31)
    }

    var body: some View {
        Group {
            if store.isExpanded {
                ExpandedHUDView(store: store, onSnapBottomLeft: onSnapBottomLeft)
            } else {
                CompactHUDView(store: store, isHovering: store.isHovering)
            }
        }
        .background(GlassBackground(material: .hudWindow, blendingMode: .behindWindow))
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.20), lineWidth: 1)
        )
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                store.isHovering = hovering
            }
        }
        .contextMenu {
            Button("Refresh Now") {
                Task { await store.refresh() }
            }
            Button(store.isExpanded ? "Compact View" : "Expand Details") {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                    store.isExpanded.toggle()
                }
            }
            Button("Snap to Bottom-Left") {
                onSnapBottomLeft()
            }
            if NSScreen.screens.count > 1 {
                Menu("Pin to Display") {
                    ForEach(NSScreen.screens.map(\.localizedName), id: \.self) { name in
                        Button(name) {
                            onSelectDisplay(name)
                        }
                    }
                }
            }
            Divider()
            Button(store.hideInFullScreen ? "✓ Hide in Full Screen" : "Hide in Full Screen") {
                store.hideInFullScreen.toggle()
            }
            Button("Hide Widget") {
                onHideWidget()
            }
            Divider()
            Button("Open ChatGPT Usage") {
                if let url = URL(string: "https://chatgpt.com/settings/usage") {
                    NSWorkspace.shared.open(url)
                }
            }
            Button("Add Skydive Credits") {
                if let url = URL(string: "https://chatgpt.com/pricing/credits?source=skydive") {
                    NSWorkspace.shared.open(url)
                }
            }
            Divider()
            Button("Quit Skydive Usage") {
                NSApplication.shared.terminate(nil)
            }
        }
    }
}

struct CompactHUDView: View {
    @ObservedObject var store: UsageStore
    let isHovering: Bool

    var body: some View {
        let pct = store.primaryLeftPercent ?? 0
        let pctInt = store.primaryLeftInt
        let tint = store.tint(for: pct)
        let ringSize = max(32, min(42, store.dockHeight - 21))

        HStack(spacing: 8) {
            // Compact circular remaining ring matched to the Dock's height
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.15), lineWidth: 3.5)
                Circle()
                    .trim(from: 0, to: pctInt != nil ? CGFloat(pct / 100.0) : 0)
                    .stroke(tint, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.35), value: pct)

                if let val = pctInt {
                    Text("\(val)%")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                } else {
                    ProgressView().controlSize(.mini)
                }
            }
            .frame(width: ringSize, height: ringSize)

            if !store.ultraCompact {
                VStack(alignment: .leading, spacing: 3.5) {
                    HStack(spacing: 4) {
                        Text("Skydive")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.primary)

                        Spacer(minLength: 2)

                        if isHovering || store.isLoading {
                            Button {
                                Task { await store.refresh() }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .rotationEffect(.degrees(store.isLoading ? 360 : 0))
                            }
                            .buttonStyle(.plain)
                            .help("Refresh usage")
                        } else {
                            Circle()
                                .fill(store.errorMessage == nil && store.isAllowed ? tint : Color.orange)
                                .frame(width: 5.5, height: 5.5)
                        }
                    }

                    // Thin remaining bar
                    GeometryReader { geo in
                        let w = geo.size.width
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.13))
                            if pctInt != nil {
                                Capsule()
                                    .fill(tint)
                                    .frame(width: max(4, w * CGFloat(pct / 100.0)))
                            }
                        }
                    }
                    .frame(height: 3.5)

                    if let err = store.errorMessage {
                        Text(err)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                    } else if let win = store.primaryWindow {
                        Text(win.resetCountdown)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    } else {
                        Text("…")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 68)
            }
        }
        .padding(.horizontal, store.ultraCompact ? 0 : 10)
        .frame(width: store.ultraCompact ? store.dockHeight : 134, height: store.dockHeight)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                store.isExpanded = true
            }
            Task { await store.refresh() }
        }
    }
}

struct ExpandedHUDView: View {
    @ObservedObject var store: UsageStore
    let onSnapBottomLeft: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Top bar
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text("Skydive Usage")
                            .font(.system(size: 14, weight: .bold))
                        Text(store.planLabel)
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.18), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                    if let heading = store.usage?.ambientUsage?.default?.source?.heading {
                        Text(heading)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        store.isExpanded = false
                    }
                } label: {
                    Image(systemName: "chevron.down.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Collapse to compact HUD")
            }

            if let err = store.errorMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            ForEach(store.windows) { w in
                let tint = store.tint(for: w.leftPercent)
                VStack(alignment: .leading, spacing: 7) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(w.title)
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Text("\(Int(w.leftPercent.rounded()))% left")
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                            .foregroundStyle(tint)
                            .monospacedDigit()
                    }

                    GeometryReader { geo in
                        let width = geo.size.width
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.12))
                            Capsule()
                                .fill(tint)
                                .frame(width: max(4, width * CGFloat(w.leftPercent / 100.0)))
                        }
                    }
                    .frame(height: 8)

                    HStack {
                        Text("Resets in \(w.resetCountdown)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !w.resetDateString.isEmpty {
                            Text(w.resetDateString)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    HStack {
                        Text("\(Int(w.usedPercent.rounded()))% used")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                        if let elapsed = w.elapsedPercent {
                            Text("· \(String(format: "%.1f", elapsed))% of week elapsed")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .padding(10)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            }

            if let usage = store.usage {
                VStack(spacing: 6) {
                    HStack {
                        Label("Credits", systemImage: "sparkles")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(usage.credits?.unlimited == true ? "Unlimited" : "\(usage.credits?.balance ?? "0") credits")
                            .font(.system(size: 12, weight: .medium))
                            .monospacedDigit()
                    }

                    if let models = usage.modelUsage, !models.isEmpty {
                        ForEach(models.keys.sorted(), id: \.self) { name in
                            if let info = models[name] {
                                HStack {
                                    Label(name, systemImage: "cpu")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    HStack(spacing: 4) {
                                        Circle()
                                            .fill(info.available == true ? Color.green : Color.orange)
                                            .frame(width: 6, height: 6)
                                        Text(info.available == true ? "Available" : "Limited")
                                            .font(.system(size: 11.5, weight: .medium))
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 2)
            }

            Divider().opacity(0.4)

            HStack(spacing: 8) {
                Button {
                    Task { await store.refresh() }
                } label: {
                    Label(store.isLoading ? "Updating…" : "Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(store.isLoading)

                Button {
                    onSnapBottomLeft()
                } label: {
                    Image(systemName: "arrow.down.left.square")
                }
                .help("Snap back to bottom-left corner")

                Spacer()

                if let updated = store.lastUpdated {
                    Text(updated, style: .time)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }

                Button("Quit") {
                    NSApplication.shared.terminate(nil)
                }
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 288)
    }
}

// MARK: - App Delegate & Entry Point

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = UsageStore()
    var hudController: HUDWindowController?
    private var statusItem: NSStatusItem?
    private var hideInFullScreenMenuItem: NSMenuItem?
    private var labelCancellable: AnyCancellable?
    private var fullScreenMenuCancellable: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        hudController = HUDWindowController(store: store)
        setupMenuBarItem()
    }

    private func setupMenuBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = item

        let menu = NSMenu()
        menu.addItem(withTitle: "Show / Hide Widget", action: #selector(toggleHUD), keyEquivalent: "h")
        menu.addItem(withTitle: "Snap to Bottom-Left", action: #selector(snapHUD), keyEquivalent: "l")

        let fsItem = NSMenuItem(title: "Hide in Full Screen", action: #selector(toggleHideInFullScreen), keyEquivalent: "f")
        fsItem.state = store.hideInFullScreen ? .on : .off
        fsItem.target = self
        menu.addItem(fsItem)
        self.hideInFullScreenMenuItem = fsItem

        if NSScreen.screens.count > 1 {
            let displayItem = NSMenuItem(title: "Pin to Display", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for s in NSScreen.screens {
                let mi = NSMenuItem(title: s.localizedName, action: #selector(pinDisplayFromMenu(_:)), keyEquivalent: "")
                mi.representedObject = s.localizedName
                mi.target = self
                sub.addItem(mi)
            }
            displayItem.submenu = sub
            menu.addItem(displayItem)
        }
        menu.addItem(withTitle: "Refresh Now", action: #selector(refreshNow), keyEquivalent: "r")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Open ChatGPT Usage Page", action: #selector(openUsagePage), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Skydive Usage", action: #selector(quitApp), keyEquivalent: "q")
        for m in menu.items where m.submenu == nil { m.target = self }
        item.menu = menu

        updateStatusButton()
        labelCancellable = store.$usage
            .combineLatest(store.$isLoading)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in
                self?.updateStatusButton()
            }
        fullScreenMenuCancellable = store.$hideInFullScreen
            .receive(on: RunLoop.main)
            .sink { [weak self] hide in
                self?.hideInFullScreenMenuItem?.state = hide ? .on : .off
            }
    }

    private func updateStatusButton() {
        guard let button = statusItem?.button else { return }
        button.image = NSImage(systemSymbolName: "gauge.with.dots.needle.67percent", accessibilityDescription: "Skydive Usage")
        button.imagePosition = .imageLeading
        button.title = " \(store.menuBarLabel)"
    }

    @objc private func toggleHUD() {
        hudController?.toggleVisibility()
    }

    @objc private func toggleHideInFullScreen() {
        store.hideInFullScreen.toggle()
    }

    @objc private func snapHUD() {
        hudController?.snapToBottomLeft(animated: true)
    }

    @objc private func pinDisplayFromMenu(_ sender: NSMenuItem) {
        if let name = sender.representedObject as? String {
            hudController?.pinToDisplay(named: name, animated: true)
        }
    }

    @objc private func refreshNow() {
        Task { await store.refresh() }
    }

    @objc private func openUsagePage() {
        if let url = URL(string: "https://chatgpt.com/settings/usage") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}

@main
struct SkydiveUsageMain {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
