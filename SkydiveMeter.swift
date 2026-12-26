// Read only the accessibility labels exposed by Skydive. Never request permission,
// activate windows, press controls, read editable text, or return arbitrary strings.
import ApplicationServices
import Foundation

func attr(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
    return result
}

let number = #"(?:[0-9]{1,3}(?:[,. \u00a0\u202f][0-9]{3})+|[0-9]{1,18})"#
let tokenPattern = try! NSRegularExpression(
    pattern: #"^frame (input|output) tokens[\s,:·—-]+("# + number + #")$"#,
    options: [.caseInsensitive])
let numericPattern = try! NSRegularExpression(pattern: "^" + number + "$")

struct Reading: Encodable {
    var voice = "unknown"
    var logOpen = false
    var input: UInt64?
    var output: UInt64?
    var stale = false

    mutating func inspect(_ parts: [String], button: Bool, inLog: Bool) {
        let clean = parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.utf8.count < 110 }
        if button {
            for text in clean {
                switch text.lowercased() {
                case "listening": voice = "listening"
                case "voice paused": voice = "paused"
                case "microphone muted", "unmute microphone": voice = "muted"
                case "starting voice": voice = "starting"
                case "voice unavailable": voice = "unavailable"
                default: break
                }
            }
        }
        guard inLog else { return }
        if clean.contains(where: { $0.localizedCaseInsensitiveContains("last reported") }) { stale = true }
        for text in clean + [clean.joined(separator: " ")] {
            let range = NSRange(text.startIndex..., in: text)
            guard let match = tokenPattern.firstMatch(in: text, range: range),
                  let side = Range(match.range(at: 1), in: text),
                  let digits = Range(match.range(at: 2), in: text),
                  let n = UInt64(text[digits].filter { $0.isNumber }) else { continue }
            if text[side].lowercased() == "input" { input = n } else { output = n }
        }
    }
}

func inspectApp(_ pid: pid_t) -> Reading {
    guard AXIsProcessTrusted() else { return Reading(voice: "no-access") }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.12)
    let windows = attr(app, "AXWindows") as? [AXUIElement] ?? []
    return inspectWindows(windows, attr: attr)
}

func inspectWindows<Element>(_ windows: [Element], attr: (Element, String) -> Any?) -> Reading {
    var result = Reading()
    var budget = 230
    func visit(_ element: Element, _ depth: Int, _ log: Bool) -> String? {
        guard depth < 14, budget > 0 else { return nil }
        budget -= 1
        let role = attr(element, "AXRole") as? String ?? ""
        if ["AXTextField", "AXTextArea", "AXTable", "AXOutline", "AXList", "AXWebArea"].contains(role)
            || (role == "AXScrollArea" && !log) { return nil }
        var sibling: String?
        if role == "AXButton" || (log && ["AXGroup","AXStaticText","AXValueIndicator"].contains(role)) {
            let values = ["AXDescription","AXTitle","AXValue"].compactMap { attr(element, $0) as? String }
            result.inspect(values, button: role == "AXButton", inLog: log)
            if log {
                sibling = values.first { value in
                    ["frame input tokens","frame output tokens"].contains(value.lowercased()) ||
                        (value.utf8.count < 32 && numericPattern.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil)
                }
            }
        }
        if let children = attr(element, "AXChildren") as? [Element] {
            var previous: String?
            for child in children.prefix(60) {
                let current = visit(child, depth + 1, log)
                if log, let a = previous, let b = current, a.lowercased().hasPrefix("frame ") {
                    result.inspect([a,b], button: false, inLog: log)
                }
                previous = current
            }
        }
        return sibling
    }
    for window in windows {
        let title = attr(window,"AXTitle") as? String ?? ""
        let identifier = attr(window,"AXIdentifier") as? String ?? ""
        let log = title.localizedCaseInsensitiveContains("Connection Log") || identifier.contains("SkydiveWebSocketLog")
        if log { result.logOpen = true }
        _ = visit(window, 0, log)
    }
    return result
}

if CommandLine.arguments.contains("--test") {
    var test = Reading()
    test.inspect(["Listening"], button: true, inLog: false)
    precondition(test.voice == "listening")
    test.inspect(["Frame input tokens", "500"], button: false, inLog: false)
    precondition(test.input == nil)
    test.inspect(["Frame input tokens", "1,234,567"], button: false, inLog: true)
    test.inspect(["Frame output tokens: 4\u{202f}890"], button: false, inLog: true)
    test.inspect(["Frame output tokens: 5.4k"], button: false, inLog: true)
    precondition(test.input == 1234567 && test.output == 4890)

    let log: [String: Any] = ["AXTitle": "Connection Log", "AXChildren": [
        ["AXRole": "AXStaticText", "AXTitle": "Frame input tokens: 123"],
        ["AXRole": "AXStaticText", "AXTitle": "Frame output tokens: 321"]
    ]]
    let ordinary: [String: Any] = ["AXTitle": "Other", "AXChildren": [
        ["AXRole": "AXButton", "AXTitle": "Listening"],
        ["AXRole": "AXButton", "AXTitle": "Frame input tokens: 999",
         "AXValue": "Frame output tokens: 888", "AXDescription": "Last reported"]
    ]]
    for windows in [[ordinary, log], [log, ordinary]] {
        let reading = inspectWindows(windows) { $0[$1] }
        precondition(reading.input == 123, "Expected 123 input tokens, got \(String(describing: reading.input))")
        precondition(reading.output == 321)
        precondition(!reading.stale)
        precondition(reading.logOpen && reading.voice == "listening")
    }
    print("Meter parsing passed")
} else {
    while let line = readLine(), let pid = Int32(line), pid > 0 {
        autoreleasepool {
            let reading = inspectApp(pid)
            if var data = try? JSONEncoder().encode(reading) {
                data.append(10)
                FileHandle.standardOutput.write(data)
            }
        }
    }
}
