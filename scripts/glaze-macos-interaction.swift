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
    try write(["platform":"macos","scope":"packaged bench, plan verification and evidence views","completed":trace.count == 9,"actions":trace],output.appendingPathComponent("interaction-trace.json"))
    try write(diagnostics,output.appendingPathComponent("process-diagnostics.json"))
    if let frame = frame {
        try write(walk(frame).prefix(300).map { e in
            ["role":str(e,kAXRoleAttribute),"title":str(e,kAXTitleAttribute),"label":str(e,kAXDescriptionAttribute),"value":str(e,kAXValueAttribute)]
        },output.appendingPathComponent("accessibility.json"))
    }
}
do {
    let args = CommandLine.arguments
    guard args.count == 5, let pid = Int32(args[1]) else { throw DriverError.failure("expected PID OUTPUT PLAN EXECUTABLE") }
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
