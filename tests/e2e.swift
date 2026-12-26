// End-to-end tests: real AltTab.app, real key presses and clicks, real windows (see Fixture.swift).
// Usage: e2e <AltTab.app> <build dir> [scenario,scenario...]. REPEAT=n runs each scenario n times.
import AppKit
import Carbon.HIToolbox

@_silgen_name("_AXUIElementGetWindow") @discardableResult
func _AXUIElementGetWindow(_ el: AXUIElement, _ wid: inout CGWindowID) -> AXError

setvbuf(stdout, nil, _IOLBF, 0)
guard CommandLine.arguments.count > 2 else { print("usage: e2e <AltTab.app> <build dir> [filter]"); exit(2) }
let bundle = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
let build = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL
let filter = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : ""
let domain = "local.alttab" as CFString

// MARK: - Results

struct Failed: Error { let why: String }        // AltTab did the wrong thing
struct Inconclusive: Error { let why: String }  // the test could not set up its situation

func pump(_ s: TimeInterval) { RunLoop.main.run(until: Date() + s) }

func wait(_ timeout: TimeInterval, _ ok: () -> Bool) -> Bool {
    let end = Date() + timeout
    while !ok() {
        if Date() > end { return false }
        pump(0.02)
    }
    return true
}

// MARK: - Input

let source = CGEventSource(stateID: .hidSystemState)

func key(_ code: Int, _ down: Bool, _ flags: CGEventFlags) {
    let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down)!
    e.flags = flags
    e.post(tap: .cghidEventTap)
    pump(0.02)
}

func press(_ code: Int, _ flags: CGEventFlags) { key(code, true, flags); key(code, false, flags) }

// Holds Option, taps the keys, then releases. A single quick tap never shows the panel.
func optionTab(_ taps: Int = 1, then more: [(Int, CGEventFlags)] = [], hold: TimeInterval = 0) {
    key(kVK_Option, true, .maskAlternate)
    for _ in 0..<taps { press(kVK_Tab, .maskAlternate); pump(0.03) }
    for (code, flags) in more { press(code, flags.union(.maskAlternate)); pump(0.03) }
    pump(hold)
    key(kVK_Option, false, [])
}

// MARK: - What macOS reports

func frontPid() -> pid_t { NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0 }

func focusedWindow() -> CGWindowID {
    var v: CFTypeRef?, id: CGWindowID = 0
    let app = AXUIElementCreateApplication(frontPid())
    guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &v) == .success, let v else { return 0 }
    _AXUIElementGetWindow(v as! AXUIElement, &id)
    return id
}

func onScreen() -> [(id: CGWindowID, pid: pid_t, layer: Int, frame: CGRect)] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return list.compactMap {
        guard let id = $0[kCGWindowNumber as String] as? CGWindowID, let pid = $0[kCGWindowOwnerPID as String] as? pid_t,
              let layer = $0[kCGWindowLayer as String] as? Int, let b = $0[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: b) else { return nil }
        return (id, pid, layer, r)
    }
}

func savedOrder() -> [CGWindowID] {
    CFPreferencesAppSynchronize(domain)
    return CFPreferencesCopyAppValue("mru" as CFString, domain) as? [CGWindowID] ?? []
}

// MARK: - Fixture apps

final class Fixture {
    let name: String, app: NSRunningApplication
    private let input: FileHandle, output: UnsafeMutablePointer<FILE>
    private var slots = 0
    static var all: [Fixture] = []

    static func launch(_ name: String, delay: Int = 0) throws -> Fixture {
        let dir = build.appendingPathComponent("pipes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("in").path, b = dir.appendingPathComponent("out").path
        guard mkfifo(a, 0o600) == 0, mkfifo(b, 0o600) == 0 else { throw Inconclusive(why: "mkfifo failed") }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.arguments = [a, b, String(delay), "-ApplePersistenceIgnoreState", "YES"]
        cfg.createsNewApplicationInstance = true
        cfg.addsToRecentItems = false
        var app: NSRunningApplication?
        NSWorkspace.shared.openApplication(at: build.appendingPathComponent("Fixture\(name).app"), configuration: cfg) { r, _ in
            DispatchQueue.main.async { app = r }
        }
        guard wait(10, { app != nil }), let app else { throw Inconclusive(why: "Fixture\(name) did not launch") }
        // Non-blocking until the fixture has opened its end, so a crash there cannot hang the runner.
        var fd: Int32 = -1, err: Int32 = 0
        guard wait(10, { fd = open(a, O_WRONLY | O_NONBLOCK); err = errno; return fd >= 0 }) else {
            // Say what it was doing instead.
            let p = Process(), log = build.appendingPathComponent("stuck-\(name).txt").path
            p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            p.arguments = [String(app.processIdentifier), "1", "-file", log]
            try? p.run(); p.waitUntilExit()
            let state = "launched \(app.isFinishedLaunching), terminated \(app.isTerminated), pid \(app.processIdentifier), errno \(err)"
            app.forceTerminate()
            throw Inconclusive(why: "Fixture\(name) did not connect (\(state)); see \(log)")
        }
        guard let out = fopen(b, "r") else { throw Inconclusive(why: "no reply pipe") }
        let f = Fixture(name, app, FileHandle(fileDescriptor: fd, closeOnDealloc: true), out)
        all.append(f)
        return f
    }

    private init(_ n: String, _ a: NSRunningApplication, _ i: FileHandle, _ o: UnsafeMutablePointer<FILE>) {
        name = n; app = a; input = i; output = o
    }

    @discardableResult func send(_ s: String) throws -> CGWindowID {
        // Not write(_:), which raises an exception Swift cannot catch if the fixture is gone.
        do { try input.write(contentsOf: Data((s + "\n").utf8)) } catch { throw Inconclusive(why: "Fixture\(name) went away") }
        var buf = [CChar](repeating: 0, count: 64)
        guard fgets(&buf, 64, output) != nil else { throw Inconclusive(why: "Fixture\(name) went away") }
        let r = String(cString: buf).trimmingCharacters(in: .newlines)
        if r == "error" { throw Inconclusive(why: "Fixture\(name) refused: \(s)") }
        return CGWindowID(r) ?? 0
    }

    // Windows sit in a row per app, so none covers another and each can be clicked.
    func window() throws -> CGWindowID {
        let row = ["A": 0, "B": 1, "C": 2][name] ?? 3
        defer { slots += 1 }
        let id = try send("window \(60 + slots * 300) \(80 + row * 220)")
        guard wait(2, { onScreen().contains { $0.id == id } }) else { throw Inconclusive(why: "window \(id) did not appear") }
        return id
    }

    static func quitAll() {
        for f in all { try? f.input.close() }  // they quit when the pipe closes
        if !wait(3, { all.allSatisfy { $0.app.isTerminated } }) { for f in all { f.app.forceTerminate() } }
        all = []
    }
}

// MARK: - AltTab itself

func running() -> [NSRunningApplication] { NSRunningApplication.runningApplications(withBundleIdentifier: domain as String) }

func stopAltTab() {
    for a in running() { kill(a.processIdentifier, SIGTERM) }
    _ = wait(3) { running().isEmpty }
}

func launch(_ url: URL) {
    let cfg = NSWorkspace.OpenConfiguration()
    cfg.activates = false
    var done = false
    NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in DispatchQueue.main.async { done = true } }
    _ = wait(5) { done }
}

func startAltTab(_ order: [CGWindowID]?, boot: String? = nil, keepRest: Bool = false) throws {
    if !keepRest {
        for k in CFPreferencesCopyKeyList(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String] ?? [] {
            CFPreferencesSetAppValue(k as CFString, nil, domain)
        }
    }
    if let order { CFPreferencesSetAppValue("mru" as CFString, order as CFArray, domain) }
    if let boot { CFPreferencesSetAppValue("boot" as CFString, boot as CFString, domain) }
    CFPreferencesAppSynchronize(domain)
    launch(bundle)
    guard wait(5, { running().contains { $0.isFinishedLaunching } }) else { throw Inconclusive(why: "AltTab did not start") }
    pump(0.8)  // it has no window or signal to wait for; this covers its first scan of the open windows
}

// MARK: - Steps

func label(_ id: CGWindowID) -> String { names[id] ?? "a window that is not part of the test (\(id))" }
var names: [CGWindowID: String] = [:]

// Setup steps: if these do not take, something else took focus and the test proves nothing.
func settled(_ id: CGWindowID, _ step: String) throws {
    guard wait(2, { focusedWindow() == id }) else { throw Inconclusive(why: "\(step): expected \(label(id)), got \(label(focusedWindow()))") }
    pump(0.25)  // let AltTab handle its notifications
}

func click(_ id: CGWindowID, settle: Bool = true) throws {
    guard let w = onScreen().first(where: { $0.id == id }) else { throw Inconclusive(why: "\(label(id)) is not on screen") }
    let p = CGPoint(x: w.frame.midX, y: w.frame.maxY - 30)
    // Never click anything that is not ours.
    guard onScreen().first(where: { $0.layer == 0 && $0.frame.contains(p) })?.id == id else { throw Inconclusive(why: "\(label(id)) is covered") }
    for t in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: source, mouseType: t, mouseCursorPosition: p, mouseButton: .left)!.post(tap: .cghidEventTap)
        pump(0.03)
    }
    if settle { try settled(id, "click") }
}

// Option+Tab, then the window that must end up focused.
func switchTo(_ id: CGWindowID, taps: Int = 1, hold: TimeInterval = 0, _ step: String) throws {
    optionTab(taps, hold: hold)
    try expect(id, step)
}

func expect(_ id: CGWindowID, _ step: String) throws {
    guard wait(1.5, { focusedWindow() == id }) else {
        let order = savedOrder().prefix(8).map { names[$0] ?? "other" }.joined(separator: ", ")
        throw Failed(why: "\(step): expected \(label(id)), got \(label(focusedWindow())). Saved order: \(order)")
    }
    pump(0.25)
}

func expectOrder(_ want: [CGWindowID], _ step: String) throws {
    let got = savedOrder().filter { want.contains($0) }
    if got != want { throw Failed(why: "\(step): expected order \(want.map(label)), got \(got.map(label))") }
}

func add(_ f: Fixture) throws -> CGWindowID {
    let id = try f.window()
    names[id] = "\(f.name)\(names.values.filter { $0.hasPrefix(f.name) }.count + 1)"
    return id
}

func addTab(_ f: Fixture, _ host: CGWindowID) throws -> CGWindowID {
    let id = try f.send("tab \(host)")
    names[id] = "\(f.name)\(names.values.filter { $0.hasPrefix(f.name) }.count + 1)(tab)"
    pump(0.4)
    return id
}

// MARK: - Scenarios

var scenarios: [(name: String, body: () throws -> Void)] = []
func scenario(_ n: String, _ b: @escaping () throws -> Void) { scenarios.append((n, b)) }

scenario("toggle") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), b1 = try add(b)
    try startAltTab(nil)
    try click(a1); try click(b1)
    for i in 1...3 { try switchTo(a1, "tap \(2 * i - 1)"); try switchTo(b1, "tap \(2 * i)") }
}

scenario("hold-to-third") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), a2 = try add(a), b1 = try add(b)
    try startAltTab(nil)
    try click(a1); try click(a2); try click(b1)
    try switchTo(a1, taps: 2, hold: 0.3, "two tabs")
    try expectOrder([a1, b1, a2], "after")
    try switchTo(b1, "back")
}

scenario("shift-tab") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), a2 = try add(a), b1 = try add(b)
    try startAltTab(nil)
    try click(a1); try click(a2); try click(b1)
    optionTab(2, then: [(kVK_Tab, .maskShift)], hold: 0.2)
    try expect(a2, "two forward, one back")
}

scenario("escape") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), b1 = try add(b)
    try startAltTab(nil)
    try click(a1); try click(b1)
    optionTab(1, then: [(kVK_Escape, [])], hold: 0.2)
    try expect(b1, "cancelled")
    try expectOrder([b1, a1], "cancelled")
    try switchTo(a1, "next switch")
}

scenario("click") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), a2 = try add(a), b1 = try add(b), b2 = try add(b)
    try startAltTab(nil)
    for w in [a1, b1, a2, b2, a1] { try click(w) }
    try switchTo(b2, "back"); try switchTo(a1, "and again")
    try expectOrder([a1, b2, a2, b1], "after")
}

scenario("cmd-tab") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), b1 = try add(b)
    try startAltTab(nil)
    try click(a1); try click(b1)
    key(kVK_Command, true, .maskCommand); press(kVK_Tab, .maskCommand); pump(0.1); key(kVK_Command, false, [])
    try settled(a1, "Cmd+Tab")
    try switchTo(b1, "back")
}

scenario("same-app") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), b1 = try add(b), a2 = try add(a)
    try startAltTab(nil)
    try click(b1); try click(a1); try click(a2)
    try switchTo(a1, "other window of the app"); try switchTo(a2, "back")
    try expectOrder([a2, a1, b1], "after")
}

// Random walk over two apps with three windows each, checked against a model after every switch.
scenario("many-windows") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    var model = [CGWindowID]()
    for f in [a, b, a, b, a, b] { model.insert(try add(f), at: 0) }
    try startAltTab(nil)
    for w in model.reversed() { try click(w) }
    var rng = SystemRandomNumberGenerator(), path = ""
    for i in 1...15 {
        let n = Int.random(in: 1...3, using: &rng)
        let w = model.remove(at: n)
        path += " \(n)"
        model.insert(w, at: 0)
        try switchTo(w, taps: n, "step \(i), taps\(path)")
        try expectOrder(model, "step \(i), taps\(path)")
    }
}

// The same, switching again at once instead of waiting for things to settle.
scenario("fast-toggle") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), a2 = try add(a), b1 = try add(b), b2 = try add(b)
    try startAltTab(nil)
    for w in [a2, b2, a1, b1] { try click(w) }
    for i in 1...10 {
        let w = i % 2 == 1 ? a1 : b1
        optionTab()
        guard wait(1.5, { focusedWindow() == w }) else { throw Failed(why: "tap \(i): expected \(label(w)), got \(label(focusedWindow()))") }
    }
    pump(0.3)
    try expectOrder([b1, a1, b2, a2], "after")
}

scenario("slow-launch") {
    let a = try Fixture.launch("A")
    let a1 = try add(a)
    try startAltTab(nil)
    try click(a1)
    let c = try Fixture.launch("C", delay: 2500)
    let c1 = try add(c)
    try settled(c1, "launch")
    try switchTo(a1, "away from the new app"); try switchTo(c1, "back to it")
}

scenario("slow-launch-click-away") {
    let a = try Fixture.launch("A")
    let a1 = try add(a)
    try startAltTab(nil)
    try click(a1)
    let c = try Fixture.launch("C", delay: 2500)
    let c1 = try add(c)
    try settled(c1, "launch")
    pump(1)
    try click(a1)
    try switchTo(c1, "back to the new app")
    let c2 = try add(c)
    try settled(c2, "its second window")
    try click(a1)
    try switchTo(c2, "back to its second window"); try switchTo(a1, "away"); try switchTo(c2, "and back")
}

scenario("new-window") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), b1 = try add(b)
    try startAltTab(nil)
    try click(a1); try click(b1)
    let b2 = try add(b)
    try settled(b2, "new window")
    try switchTo(b1, "to the window before it"); try switchTo(b2, "back to the new one"); try switchTo(b1, "and again")
}

// Each app is too busy to answer when it is clicked.
scenario("frozen") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), b1 = try add(b), a2 = try add(a)
    try startAltTab(nil)
    try click(b1); try click(a1); try click(a2); try click(b1)
    try a.send("freeze 700")
    try click(a2)
    try switchTo(b1, "away from the busy app"); try switchTo(a2, "back to it")
}

// The chosen app is busy for a moment, so it still reports its old window when it comes to the front.
scenario("busy-target") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), b1 = try add(b), b2 = try add(b)
    try startAltTab(nil)
    for ms in [100, 120, 140, 170, 220, 300] {
        try click(b1); try click(b2); try click(a1)
        try b.send("freeze \(ms)")  // Option is released about 90 ms in
        try switchTo(b1, taps: 2, "busy for \(ms) ms")
        pump(0.3)
        try expectOrder([b1, a1, b2], "busy for \(ms) ms")
    }
}

// Switching straight back while the app just switched to is still busy and reports its old window.
scenario("busy-second-tap") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), a2 = try add(a), b1 = try add(b), b2 = try add(b)
    try startAltTab(nil)
    for ms in [100, 140, 180, 220, 300] {
        try click(a2); try click(b1); try click(b2); try click(a1)
        try b.send("freeze \(ms)")
        optionTab(2); optionTab()
        pump(0.8)
        try expect(a1, "other app busy for \(ms) ms")
        try expectOrder([a1, b1, b2, a2], "other app busy for \(ms) ms")
        try click(a2)
        try a.send("freeze \(ms)")
        optionTab(); optionTab()
        pump(0.8)
        try expect(a2, "same app busy for \(ms) ms")
        try expectOrder([a2, a1, b1, b2], "same app busy for \(ms) ms")
    }
}

// The app is too busy to list its windows, and has changed tabs since it last did.
scenario("busy-tab") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), b1 = try add(b)
    try startAltTab(nil)
    try click(b1); try click(a1)
    let t = try addTab(a, a1)
    try settled(t, "new tab")
    try switchTo(b1, "away from the new tab"); try switchTo(t, "back to it")
    try a.send("select \(a1)")
    try settled(a1, "other tab")
    try click(b1)
    try a.send("freeze 800")
    try switchTo(a1, "to the tab now shown")
}

// A busy app makes listing the windows slow, so keys arrive while AltTab is still at it.
scenario("slow-scan") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B"), c = try Fixture.launch("C")
    let a1 = try add(a), a2 = try add(a), b1 = try add(b), c1 = try add(c)
    try startAltTab(nil)
    for gap in [0.08, 0.1, 0.15] {
        for w in [c1, a2, a1, b1] { try click(w) }
        try c.send("freeze 900")
        key(kVK_Option, true, .maskAlternate)
        press(kVK_Tab, .maskAlternate); press(kVK_Tab, .maskAlternate)
        key(kVK_Option, false, [])
        try expect(a2, "two taps")
        try expectOrder([a2, b1, a1, c1], "two taps")
        pump(0.8)
        for w in [a1, b1] { try click(w) }
        try c.send("freeze 900")
        for _ in 1...2 {
            key(kVK_Option, true, .maskAlternate)
            press(kVK_Tab, .maskAlternate)
            key(kVK_Option, false, [])
            pump(gap)
        }
        pump(0.8)
        try expect(b1, "there and back, \(gap) s apart")
        try expectOrder([b1, a1, a2, c1], "there and back, \(gap) s apart")
    }
}

// AltTab stalls while the switcher is open, and Option is released before it recovers: every tap must still count.
scenario("fast-taps") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), a2 = try add(a), b1 = try add(b)
    try startAltTab(nil)
    guard let pid = running().first?.processIdentifier else { throw Inconclusive(why: "AltTab is not running") }
    for i in 1...5 {
        try click(a1); try click(a2); try click(b1)
        key(kVK_Option, true, .maskAlternate)
        press(kVK_Tab, .maskAlternate); pump(0.05)
        kill(pid, SIGSTOP)
        press(kVK_Tab, .maskAlternate)
        key(kVK_Option, false, [])
        pump(0.05)
        kill(pid, SIGCONT)
        try expect(a1, "round \(i)")
        try expectOrder([a1, b1, a2], "round \(i)")
    }
}

scenario("dialog") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), b1 = try add(b)
    try startAltTab(nil)
    try click(b1); try click(a1)
    let d = try a.send("dialog")
    names[d] = "dialog of A"
    try settled(d, "dialog")
    try switchTo(b1, "away from the dialog")
    optionTab()
    guard wait(1.5, { frontPid() == a.app.processIdentifier }) else { throw Failed(why: "back: expected app A, got \(label(focusedWindow()))") }
}

scenario("minimized") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), b1 = try add(b)
    try startAltTab(nil)
    try click(b1); try click(a1); try click(b1)
    try a.send("minimize \(a1)")
    pump(1)
    try switchTo(a1, "to the minimized window"); try switchTo(b1, "back")
}

scenario("tab-switch") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), b1 = try add(b), b2 = try add(b)
    try startAltTab(nil)
    try click(b2); try click(b1); try click(a1)
    let t = try addTab(a, a1)
    try settled(t, "new tab")
    try switchTo(b1, "away from the new tab"); try switchTo(t, "back to it")
    try a.send("select \(a1)")
    try settled(a1, "other tab")
    try switchTo(b1, "away from the other tab"); try switchTo(a1, "back to it")
}

// Leaving by click: Option+Tab gets no chance to look at the tab first.
scenario("tab-click-away") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), a2 = try add(a), b1 = try add(b)
    try startAltTab(nil)
    try click(a2); try click(b1); try click(a1)
    let t = try addTab(a, a1)
    try settled(t, "new tab")
    try click(b1)
    try switchTo(t, "back to the new tab")
    try a.send("select \(a1)")
    try settled(a1, "other tab")
    try click(a2)
    try switchTo(a1, "back to the other tab")
}

scenario("tab-close") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), b1 = try add(b), b2 = try add(b)
    try startAltTab(nil)
    try click(a1)
    let t = try addTab(a, a1)
    try settled(t, "new tab")
    try click(b2); try click(b1); try click(t)
    try a.send("close \(t)")
    try settled(a1, "tab left after closing")
    try switchTo(b1, "away"); try switchTo(a1, "back")
}

// A command ends in a background terminal tab: the window now shows a tab last used long ago.
scenario("tab-close-background") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), b1 = try add(b), b2 = try add(b)
    try startAltTab(nil)
    try click(a1)
    let t = try addTab(a, a1)
    try settled(t, "new tab")
    try click(b2); try click(t); try click(b1)
    try a.send("close \(t)")
    pump(0.5)
    try switchTo(a1, "to the window whose tab closed")
}

// The same after a restart, when AltTab has not seen the app focused yet.
scenario("restart-tab-close") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), b1 = try add(b), b2 = try add(b)
    try startAltTab(nil)
    try click(a1)
    let t = try addTab(a, a1)
    try settled(t, "new tab")
    try click(b2); try click(t); try click(b1)
    stopAltTab()
    try startAltTab(nil, keepRest: true)
    try a.send("close \(t)")
    pump(0.5)
    try switchTo(a1, "to the window whose tab closed")
}

scenario("restart") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), a2 = try add(a), b1 = try add(b), b2 = try add(b)
    try startAltTab(nil)
    for w in [a1, b1, a2, b2] { try click(w) }
    stopAltTab()
    try startAltTab(nil, keepRest: true)
    try switchTo(a2, "after restart")
    try expectOrder([a2, b2, b1, a1], "after restart")
}

scenario("moved-while-off") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), a2 = try add(a), b1 = try add(b)
    try startAltTab(nil)
    try click(b1); try click(a2); try click(a1)
    stopAltTab()
    try click(b1)
    try startAltTab(nil, keepRest: true)
    try switchTo(a1, "to the window before"); try switchTo(b1, "back")
}

// Window ids start over at boot, so ids saved before it point at unrelated windows.
scenario("reboot") {
    let a = try Fixture.launch("A"), b = try Fixture.launch("B")
    let a1 = try add(a), a2 = try add(a), b1 = try add(b)
    for w in [b1, a2, a1] { try click(w) }
    try startAltTab([4_000_000_001, b1, 4_000_000_002], boot: "an earlier boot")
    try switchTo(a2, "ignoring the old order")
}

// MARK: - Real apps

// Drives an installed app through its menus, in windows opened here and closed again. It never types or
// clicks in the app, and never touches a window it did not open.
final class RealApp {
    let name: String, app: NSRunningApplication, startedHere: Bool
    private var opened: [CGWindowID] = []
    static var all: [RealApp] = []

    init(_ n: String, _ id: String) throws {
        name = n
        startedHere = NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty
        if startedHere {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { throw Inconclusive(why: "\(n) is not installed") }
            launch(url)
        }
        guard wait(10, { NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.isFinishedLaunching == true }),
              let a = NSRunningApplication.runningApplications(withBundleIdentifier: id).first else { throw Inconclusive(why: "\(n) did not start") }
        app = a
        RealApp.all.append(self)
        if startedHere { try waitForRestore() }
    }

    // It may reopen earlier windows, and one that comes late must not be taken for a test window.
    private func waitForRestore() throws {
        var last: Set<CGWindowID>?, since = Date()
        guard wait(40, {
            let now = (try? windows()).map { Set($0.keys) }
            if now == nil || now != last { last = now; since = Date() }
            return Date().timeIntervalSince(since) > (last?.isEmpty == false ? 5 : 15)
        }) else { throw Inconclusive(why: "\(name) kept changing its windows after launch, or did not list them") }
    }

    private func get<T>(_ e: AXUIElement, _ n: String) -> T? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v as? T : nil
    }
    private var root: AXUIElement { AXUIElementCreateApplication(app.processIdentifier) }
    // Throws rather than return a partial list: a window missing from it would look new later.
    private func windows() throws -> [CGWindowID: AXUIElement] {
        guard let ws: [AXUIElement] = get(root, kAXWindowsAttribute) else { throw Inconclusive(why: "\(name) did not list its windows") }
        var out: [CGWindowID: AXUIElement] = [:]
        for w in ws {
            var id: CGWindowID = 0
            guard _AXUIElementGetWindow(w, &id) == .success, id != 0 else { throw Inconclusive(why: "\(name) has a window without an id") }
            out[id] = w
        }
        return out
    }

    func menu(_ title: String) throws {
        let bar: AXUIElement? = get(root, kAXMenuBarAttribute)
        func kids(_ e: AXUIElement) -> [AXUIElement] { get(e, kAXChildrenAttribute) ?? [] }
        let items = bar.map { kids($0).flatMap(kids).flatMap(kids) } ?? []
        guard let item = items.first(where: { get($0, kAXTitleAttribute) == title }) else { throw Inconclusive(why: "\(name) has no menu item \(title)") }
        AXUIElementPerformAction(item, kAXPressAction as CFString)
    }

    // Opens a window or tab and returns its id. It is closed later, so there must be no doubt which one it is.
    func open(_ item: String, _ label: String) throws -> CGWindowID {
        let before = Set(try windows().keys)
        func added() throws -> [CGWindowID] { try windows().keys.filter { !before.contains($0) } }
        try menu(item)
        guard wait(5, { (try? added())?.isEmpty == false }) else { throw Inconclusive(why: "\(name): \(item) opened nothing") }
        pump(1)
        let new = try added()
        guard new.count == 1 else {
            throw Inconclusive(why: "\(name): \(new.count) new windows after \(item), so none will be closed; please close the test window by hand")
        }
        opened.append(new[0])
        names[new[0]] = label
        return new[0]
    }

    func focus(_ id: CGWindowID) throws {
        guard let w = try windows()[id] else { throw Inconclusive(why: "\(label(id)) is gone") }
        AXUIElementPerformAction(w, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(root, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        try settled(id, "focus")
    }

    func close() {
        // Closing one tab shows the next, so look again after each.
        for _ in 0..<(2 * opened.count) {
            guard let (_, w) = (try? windows())?.first(where: { opened.contains($0.key) }), let b: AXUIElement = get(w, kAXCloseButtonAttribute) else { break }
            AXUIElementPerformAction(b, kAXPressAction as CFString)
            pump(0.6)
        }
        if let left = (try? windows())?.keys.filter(opened.contains) {
            if !left.isEmpty { print("       \(name): please close \(left.count) test window(s) by hand") }
        } else if !opened.isEmpty {
            print("       \(name) did not list its windows; please check for test windows left open")
        }
        if startedHere { app.terminate() }
    }

    static func closeAll() { let a = all; all = []; a.forEach { $0.close() } }
}

scenario("real-apps") {
    let ghostty = try RealApp("Ghostty", "com.mitchellh.ghostty")
    let firefox = try RealApp("Firefox", "org.mozilla.firefoxdeveloperedition")
    let zed = try RealApp("Zed", "dev.zed.Zed")
    try startAltTab(nil)
    let g = try ghostty.open("New Window", "Ghostty"), f1 = try firefox.open("New Window", "Firefox 1")
    let f2 = try firefox.open("New Window", "Firefox 2"), z = try zed.open("New Window", "Zed")
    var model = [z, f2, f1, g]
    try ghostty.focus(g); try firefox.focus(f1); try firefox.focus(f2); try zed.focus(z)
    var path = ""
    func hop(_ n: Int) throws {
        let w = model.remove(at: n)
        path += " \(n)"
        model.insert(w, at: 0)
        try switchTo(w, taps: n, "taps\(path)")
        try expectOrder(model, "taps\(path)")
    }
    for n in [1, 1, 2, 3, 1, 2, 1, 3, 3, 1] { try hop(n) }
}

// Tabs in Ghostty: each one is a window of its own to macOS.
scenario("real-tabs") {
    let ghostty = try RealApp("Ghostty", "com.mitchellh.ghostty")
    let firefox = try RealApp("Firefox", "org.mozilla.firefoxdeveloperedition")
    try startAltTab(nil)
    let g = try ghostty.open("New Window", "Ghostty"), f1 = try firefox.open("New Window", "Firefox 1")
    let f2 = try firefox.open("New Window", "Firefox 2")
    try firefox.focus(f2); try firefox.focus(f1); try ghostty.focus(g)
    let t = try ghostty.open("New Tab", "Ghostty tab")
    try settled(t, "new Ghostty tab")
    try switchTo(f1, "away from the new Ghostty tab")
    try switchTo(t, "back to the new Ghostty tab")
    try ghostty.menu("Show Previous Tab")
    try settled(g, "previous Ghostty tab")
    try switchTo(f1, "away from the previous Ghostty tab")
    try switchTo(g, "back to the previous Ghostty tab"); try switchTo(f1, "and to Firefox")
}

// MARK: - Run

guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
    print("Grant Accessibility to this terminal: System Settings > Privacy & Security > Accessibility."); exit(2)
}
let chosen = scenarios.filter { filter.isEmpty ? !$0.name.hasPrefix("real-") : filter.split(separator: ",").contains(Substring($0.name)) }
guard !chosen.isEmpty else { print("No scenario \"\(filter)\". Known: \(scenarios.map(\.name).joined(separator: ", "))"); exit(2) }

// Your AltTab: its saved order goes to a file first, so a crash here cannot lose it.
let backup = build.appendingPathComponent("saved-order.plist")
let original = running().first?.bundleURL
if !FileManager.default.fileExists(atPath: backup.path) {
    let keys = CFPreferencesCopyKeyList(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) ?? [] as CFArray
    let all = CFPreferencesCopyMultiple(keys, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    guard (all as NSDictionary).write(to: backup, atomically: true) else { print("Cannot back up AltTab's settings."); exit(2) }
}

func restore() {
    key(kVK_Option, false, [])
    RealApp.closeAll()
    Fixture.quitAll()
    stopAltTab()
    if let saved = NSDictionary(contentsOf: backup) as? [String: Any] {
        for k in CFPreferencesCopyKeyList(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String] ?? [] {
            CFPreferencesSetAppValue(k as CFString, nil, domain)
        }
        for (k, v) in saved { CFPreferencesSetAppValue(k as CFString, v as CFPropertyList, domain) }
        if CFPreferencesAppSynchronize(domain) { try? FileManager.default.removeItem(at: backup) }
    }
    if let original { launch(original) }
}

// Ctrl+C: stop at the next pump, where the main queue runs, and put everything back.
let signals = [SIGINT, SIGTERM, SIGHUP].map { s -> DispatchSourceSignal in
    signal(s, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: s, queue: .main)
    src.setEventHandler { print("\nInterrupted, restoring AltTab."); restore(); exit(130) }
    src.resume()
    return src
}
signal(SIGPIPE, SIG_IGN)

print("Hands off keyboard and mouse. Starting in", terminator: "")
for i in stride(from: 5, to: 0, by: -1) { print(" \(i)", terminator: ""); fflush(stdout); pump(1) }
print("")

let back = NSWorkspace.shared.frontmostApplication, mouse = CGEvent(source: nil)?.location
let times = Int(ProcessInfo.processInfo.environment["REPEAT"] ?? "") ?? 1
var failed = 0, unclear = 0
for s in chosen {
    var results = [String](), notes = [String]()
    let began = Date()
    for _ in 0..<times {
        stopAltTab()
        names = [:]
        do { try s.body(); results.append("pass") }
        catch let e as Failed { results.append("FAIL"); notes.append("FAIL " + e.why); failed += 1 }
        catch let e as Inconclusive { results.append("inconclusive"); notes.append("inconclusive " + e.why); unclear += 1 }
        catch { results.append("inconclusive"); notes.append("\(error)"); unclear += 1 }
        key(kVK_Option, false, [])
        RealApp.closeAll()
        Fixture.quitAll()
    }
    let passes = results.filter { $0 == "pass" }.count
    print("\(passes == times ? "ok  " : "NOT ") \(s.name) \(passes)/\(times) (\(Int(Date().timeIntervalSince(began)))s)")
    for n in Set(notes) { print("       \(n)") }
}
restore()
if let mouse { CGWarpMouseCursorPosition(mouse) }
back?.activate()
print("\(failed) failed, \(unclear) inconclusive")
exit(failed > 0 ? 1 : unclear > 0 ? 3 : 0)
