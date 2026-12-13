import AppKit
import ApplicationServices
import Foundation

// A standalone native adapter qualification, not a packaged UI test.
// Every interaction is scoped to the exact child PID and its save panel.
enum Failure: Error { case message(String) }
func attr(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(e, key as CFString, &v) == .success else { return nil }
    return v
}
func string(_ e: AXUIElement, _ key: String) -> String {
    attr(e, key) as? String ?? ""
}
func nodes(_ root: AXUIElement, _ depth: Int = 0) -> [AXUIElement] {
    guard depth < 16 else { return [root] }
    return [root] + ((attr(root, kAXChildrenAttribute) as? [AXUIElement]) ?? []).flatMap { nodes($0, depth + 1) }
}
func wait<T>(_ description: String, _ probe: () -> T?) throws -> T {
    let deadline = Date().addingTimeInterval(30)
    repeat {
        if let result = probe() { return result }
        Thread.sleep(forTimeInterval: 0.2)
    } while Date() < deadline
    throw Failure.message("Timed out: \(description)")
}
guard CommandLine.arguments.count == 4,
      let pid = Int32(CommandLine.arguments[1]) else {
    throw Failure.message("usage: driver PID log output")
}
let log = URL(fileURLWithPath: CommandLine.arguments[2])
let output = URL(fileURLWithPath: CommandLine.arguments[3])
let app = AXUIElementCreateApplication(pid)
let title = "Export verification evidence"
_ = AXUIElementSetMessagingTimeout(app, 1.0)
func phase(_ name: String) throws {
    _ = try wait(name) {
        (try? String(contentsOf: log, encoding: .utf8))?.contains("dialog-case: " + name) == true ? true : nil
    }
}
func snapshot(_ name: String) {
    let windows = (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    var axValue: CFTypeRef?
    let windowsStatus = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &axValue)
    let running = NSRunningApplication(processIdentifier: pid)
    let cgWindows = (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []).filter {
        ($0[kCGWindowOwnerPID as String] as? Int) == Int(pid)
    }.map { row in
        ["number": row[kCGWindowNumber as String] ?? NSNull(),
         "layer": row[kCGWindowLayer as String] ?? NSNull(),
         "name": row[kCGWindowName as String] ?? NSNull(),
         "onscreen": row[kCGWindowIsOnscreen as String] ?? NSNull()]
    }
    print("AX diagnostic pid=\(pid) running=\(running != nil) activation=\(running?.activationPolicy.rawValue ?? -1) windowsStatus=\(windowsStatus.rawValue) windows=\(windows.count) CG=\(cgWindows)")
    let rows = (nodes(app) + windows.flatMap { nodes($0) }).prefix(300).map { e in
        ["role": string(e, kAXRoleAttribute), "subrole": string(e, kAXSubroleAttribute),
         "title": string(e, kAXTitleAttribute), "description": string(e, kAXDescriptionAttribute)]
    }
    if let data = try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: output.appendingPathComponent(name + ".json"))
        if let rendered = String(data: data, encoding: .utf8) { print(rendered) }
    }
}
func panel(_ name: String) throws -> AXUIElement {
    let result: AXUIElement = try wait(name) {
        if let running = NSRunningApplication(processIdentifier: pid) {
            _ = running.activate(options: [.activateIgnoringOtherApps])
        }
        let windows = (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        let focused = [kAXMainWindowAttribute, kAXFocusedWindowAttribute].compactMap { key -> AXUIElement? in
            guard let value = attr(app, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return unsafeBitCast(value, to: AXUIElement.self)
        }
        var unique: [AXUIElement] = []
        for element in windows + focused + nodes(app) {
            if !unique.contains(where: { CFEqual($0, element) }) { unique.append(element) }
        }
        let candidates = unique.filter {
            let role = string($0, kAXRoleAttribute)
            return (role == kAXWindowRole || role == kAXSheetRole) &&
                string($0, kAXTitleAttribute) == title
        }
        return candidates.count == 1 ? candidates[0] : nil
    }
    snapshot(name)
    return result
}
func control(_ root: AXUIElement, role: String, name: String) -> AXUIElement? {
    let candidates = nodes(root).filter {
        string($0, kAXRoleAttribute) == role && string($0, kAXTitleAttribute) == name
    }
    return candidates.count == 1 ? candidates[0] : nil
}
func press(_ root: AXUIElement, _ name: String) throws {
    let button = try wait(name) { control(root, role: kAXButtonRole, name: name) }
    guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
        throw Failure.message("AXPress failed: \(name)")
    }
}
do {
    guard AXIsProcessTrusted() else { throw Failure.message("AX permission not granted") }
    try phase("cancel")
    try press(panel("cancel-panel"), "Cancel")
    try phase("save")
    let save = try panel("save-panel")
    // The adapter supplies the working directory explicitly. The harness
    // checks the actual selected absolute path and bytes independently.
    let field: AXUIElement = try wait("filename field") {
        let fields = nodes(save).filter {
            string($0, kAXRoleAttribute) == kAXTextFieldRole &&
              (string($0, kAXDescriptionAttribute) == "Save As:" ||
               string($0, kAXTitleAttribute) == "Save As:" ||
               string($0, kAXIdentifierAttribute) == "saveAsNameTextField")
        }
        return fields.count == 1 ? fields[0] : nil
    }
    // AXFocusedUIElement can be a field-editor proxy, not the text
    // field itself. Use the supported AXValue setter and exact readback.
    _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString,
                                      "native-evidence.json" as CFString) == .success else {
        throw Failure.message("Unable to set filename")
    }
    _ = try wait("filename readback") {
        string(field, kAXValueAttribute) == "native-evidence.json" ? true : nil
    }
    let saveButton = try wait("enabled Save button") {
        guard let button = control(save, role: kAXButtonRole, name: "Save"),
              attr(button, kAXEnabledAttribute) as? Bool == true else { return nil as AXUIElement? }
        return button
    }
    // An AXPress acknowledged on arm64 previously left the panel open.
    // Use a single physical pointer click at the AX-derived button center.
    // Confirm the exact app PID, current panel title and enclosing bounds.
    func bounds(_ e: AXUIElement) -> CGRect? {
        guard let p = attr(e, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
              let s = attr(e, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(p, to: AXValue.self), .cgPoint, &point),
              AXValueGetValue(unsafeBitCast(s, to: AXValue.self), .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: point, size: size)
    }
    var owner: pid_t = 0
    guard AXUIElementGetPid(saveButton, &owner) == .success, owner == pid,
          string(save, kAXTitleAttribute) == title,
          let panelRect = bounds(save), let buttonRect = bounds(saveButton),
          panelRect.contains(buttonRect),
          let running = NSRunningApplication(processIdentifier: pid) else {
        throw Failure.message("Cannot safely locate native Save button")
    }
    let activationAccepted = running.activate(options: [.activateIgnoringOtherApps])
    let frontmostStatus = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString,
                                                        kCFBooleanTrue)
    print("Save activation accepted=\(activationAccepted) AXFrontmost status=\(frontmostStatus.rawValue)")
    // NSRunningApplication.isActive is not a reliable completion signal on
    // hosted macOS runners (the modal panel can be AX-visible while another
    // runner process owns activation). Require the exact target AX app to
    // report frontmost instead; the actual click remains PID-scoped.
    _ = try wait("frontmost save application") {
        (attr(app, kAXFrontmostAttribute) as? Bool) == true ? true : nil
    }
    let point = CGPoint(x: buttonRect.midX, y: buttonRect.midY)
    guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                            mouseCursorPosition: point, mouseButton: .left),
          let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                          mouseCursorPosition: point, mouseButton: .left) else {
        throw Failure.message("Cannot construct Save click")
    }
    // Post only to the verified child, never click another application.
    down.postToPid(pid)
    up.postToPid(pid)
    print("Issued one native Save button click")
    try phase("complete")
    print("Native macOS cancel/save completed")
} catch {
    snapshot("failure-accessibility")
    print("native dialog qualification failed: \(error)")
    exit(1)
}
