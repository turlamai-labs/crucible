import AppKit
import ApplicationServices
import Foundation

enum DriverError: Error { case failure(String) }
func attr(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, key as CFString, &value) == .success ? value : nil
}
func str(_ e: AXUIElement, _ key: String) -> String { attr(e,key) as? String ?? "" }
func walk(_ e: AXUIElement, _ depth: Int = 0) -> [AXUIElement] {
    if depth >= 30 { return [e] }
    return [e] + (attr(e,kAXChildrenAttribute) as? [AXUIElement] ?? []).flatMap { walk($0,depth+1) }
}
func wait<T>(_ label: String, _ probe: () -> T?) throws -> T {
    let deadline = Date().addingTimeInterval(45)
    while Date() < deadline {
        if let value = probe() { return value }
        Thread.sleep(forTimeInterval: 0.15)
    }
    throw DriverError.failure("timed out: \(label)")
}
func write(_ value: Any, _ path: URL) throws {
    try JSONSerialization.data(withJSONObject:value,options:[.prettyPrinted,.sortedKeys]).write(to:path)
}
var output: URL?
var frame: AXUIElement?
var trace: [[String:Any]] = []
var diagnostics: [String:Any] = [:]
func save() throws {
    guard let output = output else { return }
    try write(["platform":"macos","scope":"packaged bench, plan verification and native open/save journey","completed":trace.count == 16,"actions":trace],output.appendingPathComponent("interaction-trace.json"))
    try write(diagnostics,output.appendingPathComponent("process-diagnostics.json"))
    if let frame = frame {
        try write(walk(frame).prefix(300).map { e in
            ["role":str(e,kAXRoleAttribute),"title":str(e,kAXTitleAttribute),"label":str(e,kAXDescriptionAttribute),"value":str(e,kAXValueAttribute)]
        },output.appendingPathComponent("accessibility.json"))
    }
}
do {
    let args = CommandLine.arguments
    guard args.count == 6, let pid = Int32(args[1]) else { throw DriverError.failure("expected PID OUTPUT PLAN EXECUTABLE CWD") }
    output = URL(fileURLWithPath:args[2],isDirectory:true)
    try FileManager.default.createDirectory(at:output!,withIntermediateDirectories:true)
    guard AXIsProcessTrusted() else { throw DriverError.failure("accessibility access is unavailable") }
    // Resolve only the executable belonging to this relocated distribution.
    // A launcher PID is not necessarily the LaunchServices application PID.
    let expected = URL(fileURLWithPath:args[4]).resolvingSymlinksInPath().standardizedFileURL.path
    diagnostics["launchPid"] = Int(pid)
    diagnostics["expectedExecutable"] = expected
    var app = AXUIElementCreateApplication(pid)
    var activatedPid: pid_t?
    let window: AXUIElement = try wait("FlashPilot window") {
        let candidates = NSWorkspace.shared.runningApplications.filter {
            $0.executableURL?.resolvingSymlinksInPath().standardizedFileURL.path == expected
        }
        diagnostics["matchingApplications"] = candidates.map {
            ["pid": Int($0.processIdentifier), "activationPolicy": $0.activationPolicy.rawValue,
             "terminated": $0.isTerminated] as [String:Any]
        }
        // Prefer the exact launched PID, then an unambiguous exact-path
        // match. Never activate or click an unrelated FlashPilot instance.
        let candidate = candidates.first { $0.processIdentifier == pid }
            ?? (candidates.count == 1 ? candidates.first : nil)
        let selectedPid = candidate?.processIdentifier ?? pid
        diagnostics["selectedPid"] = Int(selectedPid)
        if selectedPid != activatedPid {
            app = AXUIElementCreateApplication(selectedPid)
            _ = AXUIElementSetMessagingTimeout(app, 1.0)
            activatedPid = selectedPid
        }
        // The first lookup can occur before LaunchServices registers
        // the app. Retry activation after registration, not just when
        // the numeric PID changes.
        if let candidate = candidate, !candidate.isActive {
            _ = candidate.activate(options: [])
        }
        let frontmost = AXUIElementSetAttributeValue(app,kAXFrontmostAttribute as CFString,kCFBooleanTrue)
        diagnostics["axFrontmostStatus"] = frontmost.rawValue
        let running = NSRunningApplication(processIdentifier: selectedPid)
        diagnostics["registered"] = running != nil
        diagnostics["activationPolicy"] = running?.activationPolicy.rawValue ?? -1
        diagnostics["windowServer"] = (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []).filter {
            ($0[kCGWindowOwnerPID as String] as? Int) == Int(selectedPid)
        }.map { row in
            ["number": row[kCGWindowNumber as String] ?? NSNull(),
             "layer": row[kCGWindowLayer as String] ?? NSNull(),
             "name": row[kCGWindowName as String] ?? NSNull(),
             "onscreen": row[kCGWindowIsOnscreen as String] ?? NSNull()]
        }
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(app,kAXWindowsAttribute as CFString,&value)
        diagnostics["axWindowsError"] = error.rawValue
        if error == .success, let windows = value as? [AXUIElement], let first = windows.first {
            diagnostics["windowCount"] = windows.count
            return first
        }
        diagnostics["windowCount"] = 0
        for key in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            if let value = attr(app,key), CFGetTypeID(value) == AXUIElementGetTypeID() {
                return unsafeBitCast(value, to: AXUIElement.self)
            }
        }
        return nil
    }
    frame = window
    _ = AXUIElementSetAttributeValue(app,kAXFrontmostAttribute as CFString,kCFBooleanTrue)
    _ = AXUIElementPerformAction(window,kAXRaiseAction as CFString)
    func named(_ element: AXUIElement,_ label: String) -> Bool {
        [kAXTitleAttribute,kAXDescriptionAttribute,kAXIdentifierAttribute].contains { str(element,$0) == label }
    }
    func check(_ label: String,_ fragments: [String]) throws {
        let button: AXUIElement = try wait(label) {
            walk(window).first { str($0,kAXRoleAttribute) == kAXButtonRole && named($0,label) && (attr($0,kAXEnabledAttribute) as? Bool ?? false) }
        }
        guard AXUIElementPerformAction(button,kAXPressAction as CFString) == .success else { throw DriverError.failure("AXPress failed: \(label)") }
        let _: Bool = try wait(label + " result") {
            let payload = walk(window).flatMap { e in [kAXTitleAttribute,kAXDescriptionAttribute,kAXValueAttribute].map { str(e,$0) } }.joined(separator:"\n")
            return fragments.allSatisfy { payload.contains($0) } ? true : nil
        }
        trace.append(["action":label,"assertions":fragments])
    }
    func enter(_ value: String) throws {
        let field: AXUIElement = try wait("plan path field") {
            walk(window).first { str($0,kAXRoleAttribute) == kAXTextFieldRole && (named($0,"Local plan path") || named($0,"path")) }
        }
        _ = AXUIElementSetAttributeValue(field,kAXFocusedAttribute as CFString,kCFBooleanTrue)
        guard AXUIElementSetAttributeValue(field,kAXValueAttribute as CFString,value as CFString) == .success else { throw DriverError.failure("AXValue input failed") }
        let _: Bool = try wait("entered plan path") { str(field,kAXValueAttribute) == value ? true : nil }
    }
    guard let ownerPid = activatedPid else { throw DriverError.failure("missing resolved app PID") }
    func appNodes() -> [AXUIElement] {
        let roots = (attr(app,kAXWindowsAttribute) as? [AXUIElement]) ?? []
        var unique: [AXUIElement] = []
        for node in roots.flatMap({ walk($0) }) + walk(app) {
            if !unique.contains(where: { CFEqual($0,node) }) { unique.append(node) }
        }
        return unique
    }
    func actualOwner(_ e: AXUIElement) -> Bool {
        var owner: pid_t = 0
        return AXUIElementGetPid(e,&owner) == .success && owner == ownerPid
    }
    func waitText(_ label: String,_ fragments: [String]) throws {
        let _: Bool = try wait(label) {
            let payload = walk(window).flatMap { e in
                [kAXTitleAttribute,kAXDescriptionAttribute,kAXValueAttribute].map { str(e,$0) }
            }.joined(separator:"\n")
            return fragments.allSatisfy { payload.contains($0) } ? true : nil
        }
    }
    func invoke(_ label: String) throws {
        let button: AXUIElement = try wait(label) {
            walk(window).first { str($0,kAXRoleAttribute) == kAXButtonRole &&
                named($0,label) && actualOwner($0) && (attr($0,kAXEnabledAttribute) as? Bool ?? false) }
        }
        let result = AXUIElementPerformAction(button,kAXPressAction as CFString)
        // Modal requests can outlive AX messaging; the next assertion
        // requires the exact native panel, never a second click.
        print("Packaged \(label) AXPress status: \(result.rawValue)")
    }
    func panel(_ title: String) throws -> AXUIElement {
        let found: AXUIElement = try wait("native panel " + title) {
            let candidates = appNodes().filter {
                let role = str($0,kAXRoleAttribute)
                return (role == kAXWindowRole || role == kAXSheetRole) &&
                    str($0,kAXTitleAttribute) == title && actualOwner($0)
            }
            return candidates.count == 1 ? candidates[0] : nil
        }
        diagnostics["lastPanel"] = title
        return found
    }
    func modalButton(_ panel: AXUIElement,_ label: String) throws {
        let button: AXUIElement = try wait("native " + label) {
            let matches = walk(panel).filter {
                str($0,kAXRoleAttribute) == kAXButtonRole && named($0,label) &&
                    actualOwner($0) && (attr($0,kAXEnabledAttribute) as? Bool ?? false)
            }
            return matches.count == 1 ? matches[0] : nil
        }
        let result = AXUIElementPerformAction(button,kAXPressAction as CFString)
        print("Native \(label) AXPress status: \(result.rawValue)")
        // Independent UI/file checks below determine completion.
    }
    func nativeKey(_ code: CGKeyCode, flags: CGEventFlags = [], value: String? = nil) throws {
        for down in [true,false] {
            guard let event = CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:down) else {
                throw DriverError.failure("cannot create native keyboard event")
            }
            event.flags = flags
            if down, let value = value {
                let units = Array(value.utf16)
                units.withUnsafeBufferPointer { buffer in
                    if let address = buffer.baseAddress {
                        event.keyboardSetUnicodeString(stringLength:buffer.count,unicodeString:address)
                    }
                }
            }
            event.postToPid(ownerPid)
        }
    }
    func selectOpenPath(_ open: AXUIElement,_ path: String) throws {
        guard actualOwner(open), str(open,kAXTitleAttribute) == "Choose a FlashPilot plan" else {
            throw DriverError.failure("unrelated native open panel")
        }
        _ = NSRunningApplication(processIdentifier:ownerPid)?.activate(options:[.activateIgnoringOtherApps])
        _ = AXUIElementSetAttributeValue(app,kAXFrontmostAttribute as CFString,kCFBooleanTrue)
        // Finder-style Go to Folder supports an absolute file path. Use the
        // actual panel's editor and verify the exact entered value.
        try nativeKey(5,flags:[.maskCommand,.maskShift])
        let field: AXUIElement = try wait("focused Go to Folder editor") {
            guard let value = attr(app,kAXFocusedUIElementAttribute),
                  CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            let e = unsafeBitCast(value,to:AXUIElement.self)
            let role = str(e,kAXRoleAttribute)
            return actualOwner(e) && (role == kAXTextFieldRole || role == kAXComboBoxRole) ? e : nil
        }
        try nativeKey(0,flags:.maskCommand)
        try nativeKey(0,value:path)
        let _: Bool = try wait("exact native open path readback") {
            str(field,kAXValueAttribute) == path ? true : nil
        }
        try nativeKey(36)
        // The selected path must come back through the product's picker,
        // not from test-side assignment. If the open panel is still
        // present, wait for the actual enabled Open control after the
        // Go to Folder editor has disappeared.
        let _: Bool = try wait("Go to Folder committed") {
            if let value = attr(app,kAXFocusedUIElementAttribute),
               CFGetTypeID(value) == AXUIElementGetTypeID(),
               CFEqual(value,field) { return nil }
            return true
        }
        try modalButton(open,"Open")
    }
    func currentPath() -> String? {
        walk(window).first {
            str($0,kAXRoleAttribute) == kAXTextFieldRole && named($0,"Local plan path")
        }.map { str($0,kAXValueAttribute) }
    }
    func displayedVerification() -> [String:Any]? {
        for node in walk(window) {
            for key in [kAXValueAttribute,kAXTitleAttribute,kAXDescriptionAttribute] {
                let value = str(node,key)
                guard value.trimmingCharacters(in:.whitespacesAndNewlines).hasPrefix("{"),
                      let data = value.data(using:.utf8),
                      let result = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any],
                      result["verificationId"] is String, result["ok"] as? Bool == true,
                      result["fingerprint"] is String else { continue }
                return result
            }
        }
        return nil
    }
    func normalized(_ path: String) -> String {
        URL(fileURLWithPath:path).resolvingSymlinksInPath().standardizedFileURL.path
    }
    try check("Refresh status",["FlashPilot sim-ecu","Ready · simulator","Simulator status refreshed."])
    try check("Validate bench",["transport.alive","\"passed\": true"])
    try check("Read simulated DTCs",["\"dtcs\":","\"ok\": true"])
    try check("Plans",["Bundled plans","plan.sim.json"])
    try check("Verify without ECU contact",["passed","Fingerprint:"])
    try enter(args[3] + ".missing")
    try check("Verify without ECU contact",["plan-unreadable"])
    try enter(args[3] + ".invalid")
    try check("Verify without ECU contact",["plan-invalid"])
    try enter(args[3])
    try check("Verify without ECU contact",["passed","Fingerprint:"])
    try check("Evidence",["\"verificationId\":","\"ok\": true"])
    let before: [String:Any] = try wait("displayed verification JSON",displayedVerification)
    try check("Plans",["Bundled plans","plan.sim.json"])
    guard let oldPath = currentPath(), normalized(oldPath) == normalized(args[3]) else {
        throw DriverError.failure("local path not retained")
    }
    let openTitle = "Choose a FlashPilot plan"
    try invoke("Choose plan")
    try modalButton(panel(openTitle),"Cancel")
    try waitText("native picker cancellation",["Plan selection cancelled; the current selection is unchanged."])
    guard currentPath() == oldPath else { throw DriverError.failure("picker cancellation changed selection") }
    trace.append(["action":"Choose plan / cancel","assertions":["native cancel","unchanged selected path"]])
    let chosen = URL(fileURLWithPath:args[3]).deletingLastPathComponent().appendingPathComponent("chosen-plan.json")
    try FileManager.default.copyItem(at:URL(fileURLWithPath:args[3]),to:chosen)
    try invoke("Choose plan")
    try selectOpenPath(panel(openTitle),chosen.path)
    let _: Bool = try wait("native selected path readback") {
        guard let path = currentPath() else { return nil }
        return normalized(path) == normalized(chosen.path) ? true : nil
    }
    try waitText("new selection invalidates verification",["No plan verified yet."])
    trace.append(["action":"Choose plan / open","assertions":["exact selected path","previous verification cleared"]])
    try check("Verify without ECU contact",["passed","Fingerprint:"])
    try check("Evidence",["\"verificationId\":","\"ok\": true"])
    let displayed: [String:Any] = try wait("new displayed verification JSON",displayedVerification)
    guard let file = displayed["file"] as? String, normalized(file) == normalized(chosen.path),
          let id = displayed["verificationId"] as? String, id != (before["verificationId"] as? String) else {
        throw DriverError.failure("verification did not bind to chosen file")
    }
    try write(displayed,output!.appendingPathComponent("displayed-verification.json"))
    let target = URL(fileURLWithPath:args[5],isDirectory:true).appendingPathComponent("verification-evidence.json")
    guard !FileManager.default.fileExists(atPath:target.path) else { throw DriverError.failure("expected fresh export destination") }
    let saveTitle = "Export verification evidence"
    try invoke("Export verification evidence")
    try modalButton(panel(saveTitle),"Cancel")
    try waitText("native save cancellation",["Export cancelled. No file was written."])
    guard !FileManager.default.fileExists(atPath:target.path) else { throw DriverError.failure("cancelled export created evidence") }
    trace.append(["action":"Export verification evidence / cancel","assertions":["native cancel","no output file"]])
    try invoke("Export verification evidence")
    let savePanel = try panel(saveTitle)
    let _: Bool = try wait("native suggested filename") {
        walk(savePanel).contains {
            str($0,kAXRoleAttribute) == kAXTextFieldRole &&
                ["verification-evidence","verification-evidence.json"].contains(str($0,kAXValueAttribute))
        } ? true : nil
    }
    try modalButton(savePanel,"Save")
    try waitText("native evidence saved",["Verification evidence exported."])
    let _: Bool = try wait("actual exported file") {
        FileManager.default.fileExists(atPath:target.path) ? true : nil
    }
    try FileManager.default.copyItem(at:target,to:output!.appendingPathComponent("packaged-verification.json"))
    trace.append(["action":"Export verification evidence / save","assertions":["native Save","exact default destination"]])
    try save()
} catch {
    try? save()
    if let data = try? JSONSerialization.data(withJSONObject: diagnostics, options: [.prettyPrinted, .sortedKeys]) {
        FileHandle.standardError.write(data)
        FileHandle.standardError.write(Data("\n".utf8))
    }
    FileHandle.standardError.write(Data("Glaze macOS interaction failed: \(error)\n".utf8))
    exit(1)
}
