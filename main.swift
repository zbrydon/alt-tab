import AppKit
import Carbon.HIToolbox
import ScreenCaptureKit

// Private but long-stable: maps an AX window to its CGWindowID (used by AltTab, yabai).
@_silgen_name("_AXUIElementGetWindow") @discardableResult
func _AXUIElementGetWindow(_ el: AXUIElement, _ wid: inout CGWindowID) -> AXError

struct Win {
    let ax: AXUIElement
    let id: CGWindowID
    let app: NSRunningApplication
    let title: String
    let minimized: Bool
    var z: Int
}

func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
    return v as? T
}

func optionDown() -> Bool {
    CGEventSource.flagsState(.combinedSessionState).contains(.maskAlternate)
}

// MARK: - Window enumeration

// Each app's windows as last listed or focused, for when it is too busy to answer.
var lastListed: [pid_t: [Win]] = [:]
// Whether the user went to another Space since then, which takes open windows off screen.
var spaceChanged = false
let offScreen = 1_000_000

// A window focused since the last listing (e.g. another tab) is missing there.
func remember(_ w: AXUIElement, _ id: CGWindowID, _ pid: pid_t) {
    if let i = lastListed[pid]?.firstIndex(where: { $0.id == id }) { lastListed[pid]![i].z = 0; return }
    guard id != 0, let app = NSRunningApplication(processIdentifier: pid),
          attr(w, kAXSubroleAttribute) == kAXStandardWindowSubrole else { return }
    let title = attr(w, kAXTitleAttribute) as String? ?? ""
    lastListed[pid, default: []].append(Win(ax: w, id: id, app: app, title: title.isEmpty ? app.localizedName ?? "" : title, minimized: false, z: 0))
}

func listWindows() -> [Win] {
    // Front-to-back z-order of on-screen windows. Needs no permission (we only read ids).
    var z = [CGWindowID: Int]()
    if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
        for (i, w) in list.enumerated() where w[kCGWindowLayer as String] as? Int == 0 {
            if let id = w[kCGWindowNumber as String] as? CGWindowID { z[id] = i }
        }
    }
    let me = getpid()
    let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != me }
    var perApp = [[Win]](repeating: [], count: apps.count)
    let lock = NSLock(), last = lastListed, moved = spaceChanged
    DispatchQueue.concurrentPerform(iterations: apps.count) { i in
        let app = apps[i], known = last[app.processIdentifier] ?? []
        var out = [Win]()
        // Off-screen (minimized/hidden) windows go last, grouped by app.
        func add(_ w: Win) { var w = w; w.z = z[w.id] ?? offScreen + i * 1000 + out.count; out.append(w) }
        if let ws: [AXUIElement] = attr(AXUIElementCreateApplication(app.processIdentifier), kAXWindowsAttribute) {
            for w in ws {
                var id: CGWindowID = 0
                _AXUIElementGetWindow(w, &id)
                guard let subrole: String = attr(w, kAXSubroleAttribute) else {
                    if let k = known.first(where: { $0.id == id }) { add(k) }
                    continue
                }
                // AppKit reports a minimized window as a dialog.
                let minimized = attr(w, kAXMinimizedAttribute) as Bool? ?? false
                guard subrole == kAXStandardWindowSubrole || minimized else { continue }
                let title = attr(w, kAXTitleAttribute) as String? ?? ""
                add(Win(ax: w, id: id, app: app, title: title.isEmpty ? app.localizedName ?? "" : title, minimized: minimized, z: 0))
            }
        } else if !known.isEmpty {
            // Too busy to answer: keep the windows that still exist. Closed windows and background tabs can
            // exist too, so one that has left the screen counts as gone, unless its app or Space was hidden.
            let all = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
            let open = Set(all.compactMap { $0[kCGWindowNumber as String] as? CGWindowID })
            known.filter { open.contains($0.id) && (z[$0.id] != nil || $0.z >= offScreen || moved || app.isHidden) }.forEach(add)
        }
        lock.lock(); perApp[i] = out; lock.unlock()
    }
    lastListed = Dictionary(zip(apps.map(\.processIdentifier), perApp), uniquingKeysWith: { $1 })
    spaceChanged = false
    // Recently focused windows first; the rest keep their z-order behind them.
    let rank = Dictionary(mru.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
    func key(_ w: Win) -> Int { rank[w.id] ?? mru.count + w.z }
    return perApp.joined().sorted { key($0) < key($1) }
}

// MARK: - Recency

// Most recently focused window ids, newest first. The z-order alone can't give this order:
// activating an app raises all of its windows, so it groups them by app.
var mru: [CGWindowID] = []
var observers: [pid_t: AXObserver] = [:]
// Apps that have accepted or refused main-window notifications.
var mainSettled: Set<pid_t> = []

// The window each app focused last.
var lastFocused: [pid_t: CGWindowID] = [:]

// Window ids outlive our process but start over at boot.
let bootID: String = {
    var buf = [CChar](repeating: 0, count: 64), n = 64
    return sysctlbyname("kern.bootsessionuuid", &buf, &n, nil, 0) == 0 ? String(cString: buf) : ""
}()

// Saved so a restart (e.g. a rebuild) keeps the order.
func touch(_ id: CGWindowID, _ pid: pid_t, behind: Bool = false) {
    guard id != 0 else { return }
    // A window that comes up in a background app takes the place of the one it replaced there.
    let place = behind ? lastFocused[pid].flatMap { mru.firstIndex(of: $0) } : 0
    lastFocused[pid] = id
    guard let place, !(behind && mru.prefix(place + 1).contains(id)) else { return }
    mru.insert(id, at: place)
    mru = mru.enumerated().filter { $0.offset == place || $0.element != id }.map(\.element)
    if mru.count > 500 { mru.removeLast(mru.count - 500) }
    UserDefaults.standard.set(mru, forKey: "mru")
    UserDefaults.standard.set(bootID, forKey: "boot")
}

// The window last switched to, until its app reports it as focused. For a moment macOS may still name
// the app that was left, and a busy app its old window.
var pending: (id: CGWindowID, pid: pid_t, until: TimeInterval)?

func unconfirmed() -> (id: CGWindowID, pid: pid_t)? {
    guard let p = pending, ProcessInfo.processInfo.systemUptime < p.until else { return nil }
    return (p.id, p.pid)
}

func touch(_ w: AXUIElement, behind: Bool = false) {
    var id: CGWindowID = 0, pid: pid_t = 0
    _AXUIElementGetWindow(w, &id)
    AXUIElementGetPid(w, &pid)
    if id == pending?.id, isFront(pid) { pending = nil }
    remember(w, id, pid)
    touch(id, pid, behind: behind)
}

func touchFocused(_ app: NSRunningApplication?) {
    guard let app, let w: AXUIElement = attr(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute) else { return }
    var id: CGWindowID = 0
    _AXUIElementGetWindow(w, &id)
    if let p = unconfirmed(), p.pid == app.processIdentifier, p.id != id { return }
    touch(w)
}

func isFront(_ pid: pid_t) -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }

// Watches an app's focused window. Fails while the app is still launching, hence the retries.
func observe(_ app: NSRunningApplication, retries: Int = 0) {
    let pid = app.processIdentifier
    guard app.activationPolicy == .regular, pid != getpid(), !mainSettled.contains(pid), !app.isTerminated else { return }
    let el = AXUIElementCreateApplication(pid)
    if observers[pid] == nil {
        var obs: AXObserver?
        if AXObserverCreate(pid, { _, el, _, _ in
            var pid: pid_t = 0
            AXUIElementGetPid(el, &pid)
            touch(el, behind: !isFront(pid))
        }, &obs) == .success, let obs, AXObserverAddNotification(obs, el, kAXFocusedWindowChangedNotification as CFString, nil) == .success {
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
            observers[pid] = obs
        }
    }
    // Changing tabs only changes the main window: each tab is a window, but no focus change is sent.
    // Some apps do not support this one and do without; only a timeout is worth another try.
    if let obs = observers[pid], AXObserverAddNotification(obs, el, kAXMainWindowChangedNotification as CFString, nil) != .cannotComplete {
        mainSettled.insert(pid)
    } else if retries > 0 {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            observe(app, retries: retries - 1)
            if observers[pid] != nil, isFront(pid) { touchFocused(app) }
        }
    }
}

// Needs Accessibility, so it runs at launch and again on every switch until granted.
func trackRecency() {
    guard AXIsProcessTrusted() else { return }
    // Without history, z-order is the best guess, but it is grouped by app; saved history comes first.
    if mru.isEmpty {
        let boot = UserDefaults.standard.string(forKey: "boot") ?? bootID
        let saved = boot == bootID ? UserDefaults.standard.array(forKey: "mru") as? [CGWindowID] ?? [] : []
        let known = Set(saved)
        mru = saved
        let wins = listWindows().filter { $0.id != 0 }
        mru += wins.map(\.id).filter { !known.contains($0) }
        // Best guess at what each app focused last: its most recent window.
        for w in wins where lastFocused[w.app.processIdentifier] == nil { lastFocused[w.app.processIdentifier] = w.id }
    }
    NSWorkspace.shared.runningApplications.forEach { observe($0) }
}

// Private SkyLight calls, as used by alt-tab-macos and yabai. The public ways to activate an app
// (kAXFrontmostAttribute, NSRunningApplication.activate) raise all of its windows; these raise one.
@_silgen_name("GetProcessForPID") @discardableResult
func GetProcessForPID(_ pid: pid_t, _ psn: UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
@_silgen_name("_SLPSSetFrontProcessWithOptions") @discardableResult
func _SLPSSetFrontProcessWithOptions(_ psn: UnsafeMutablePointer<ProcessSerialNumber>, _ wid: CGWindowID, _ mode: UInt32) -> CGError
@_silgen_name("SLPSPostEventRecordTo") @discardableResult
func SLPSPostEventRecordTo(_ psn: UnsafeMutablePointer<ProcessSerialNumber>, _ bytes: UnsafeMutablePointer<UInt8>) -> CGError

// Makes the window key with a synthetic mouse-down addressed to it by id. The click point is far
// outside any window so no content is hit (layout from alt-tab-macos's makeKeyWindow).
func makeKey(_ psn: inout ProcessSerialNumber, _ wid: CGWindowID) {
    var wid = wid, point = CGPoint(x: 300_000, y: 300_000)
    var bytes = [UInt8](repeating: 0, count: 0x100)  // record is 0xf8; WindowServer reads past it
    bytes[0x04] = 0xf8
    bytes[0x08] = 0x01  // left mouse down
    bytes[0x3a] = 0x10
    memcpy(&bytes[0x20], &point, MemoryLayout<CGPoint>.size)
    memcpy(&bytes[0x3c], &wid, MemoryLayout<CGWindowID>.size)
    SLPSPostEventRecordTo(&psn, &bytes)
}

func focus(_ w: Win) {
    if w.app.isHidden { w.app.unhide() }
    if w.minimized { AXUIElementSetAttributeValue(w.ax, kAXMinimizedAttribute as CFString, kCFBooleanFalse) }
    if w.id != 0 {
        var psn = ProcessSerialNumber()
        GetProcessForPID(w.app.processIdentifier, &psn)
        _SLPSSetFrontProcessWithOptions(&psn, w.id, 0x200)  // user generated; this window only
        makeKey(&psn, w.id)
    } else {
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(w.app.processIdentifier), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }
    AXUIElementPerformAction(w.ax, kAXRaiseAction as CFString)
}

// Window previews need Screen Recording; without it tiles show app icons only.
func capture(_ ids: Set<CGWindowID>, _ done: @escaping (CGWindowID, NSImage) -> Void) {
    guard !ids.isEmpty, CGPreflightScreenCaptureAccess() else { return }
    SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { content, _ in
        for w in content?.windows ?? [] where ids.contains(w.windowID) && w.frame.width > 0 && w.frame.height > 0 {
            // Pixel size for the largest preview at 2x.
            let k = min(2 * Grid.pw / w.frame.width, 2 * Grid.ph / w.frame.height, 2)
            let cfg = SCStreamConfiguration()
            cfg.width = Int(w.frame.width * k)
            cfg.height = Int(w.frame.height * k)
            cfg.showsCursor = false
            cfg.ignoreShadowsSingleWindow = true
            SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: cfg) { img, _ in
                guard let img else { return }
                let ns = NSImage(cgImage: img, size: NSSize(width: CGFloat(img.width) / 2, height: CGFloat(img.height) / 2))
                DispatchQueue.main.async { done(w.windowID, ns) }
            }
        }
    }
}

func aspectFit(_ size: NSSize, in r: NSRect) -> NSRect {
    let k = min(r.width / size.width, r.height / size.height)
    return NSRect(x: r.midX - size.width * k / 2, y: r.midY - size.height * k / 2, width: size.width * k, height: size.height * k)
}

// MARK: - UI

final class Grid: NSView {
    // Preview size at scale 1; tiles shrink until the grid fits the screen.
    static let pw: CGFloat = 220, ph: CGFloat = 140, pad: CGFloat = 12, maxCols = 6
    var wins: [Win] = [], sel = 0, cols = 1, scale: CGFloat = 1
    var previews: [CGWindowID: NSImage] = [:]  // kept across shows so the panel never opens blank
    var tw: CGFloat { Grid.pw * scale + 16 }
    var th: CGFloat { Grid.ph * scale + 38 }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if trackingAreas.isEmpty {
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        }
    }

    func index(_ e: NSEvent) -> Int? {
        let p = convert(e.locationInWindow, from: nil)
        guard p.x >= Grid.pad, p.y >= Grid.pad else { return nil }
        let c = Int((p.x - Grid.pad) / tw), i = Int((p.y - Grid.pad) / th) * cols + c
        return c < cols && i < wins.count ? i : nil
    }

    // Close and quit buttons at the right end of the selected tile's title row, below the preview.
    func buttons(_ i: Int) -> (close: NSRect, quit: NSRect) {
        let f = tileRect(i), s: CGFloat = 18, y = f.minY + Grid.ph * scale + 13
        return (NSRect(x: f.maxX - 12 - 2 * s, y: y, width: s, height: s), NSRect(x: f.maxX - 8 - s, y: y, width: s, height: s))
    }

    static func symbol(_ name: String, _ label: String, _ color: NSColor) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: label)?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 18, weight: .regular).applying(.init(paletteColors: [.white, color])))
    }
    static let closeIcon = symbol("xmark.circle.fill", "Close window", .systemRed)
    static let quitIcon = symbol("power.circle.fill", "Quit app", .systemOrange)

    // Hover selects, click switches (or closes/quits via the buttons), click between tiles cancels.
    override func mouseMoved(with e: NSEvent) { if let i = index(e), i != sel { switcher.select(i) } }
    override func mouseDown(with e: NSEvent) {
        guard let i = index(e) else { switcher.stop(); return }
        // Buttons are only drawn on the selected tile, so only it can hit them.
        let p = convert(e.locationInWindow, from: nil), b = buttons(i)
        if i == sel && b.close.contains(p) { switcher.close(i) } else if i == sel && b.quit.contains(p) { switcher.quit(i) } else { switcher.select(i); switcher.finish() }
    }

    static let attrs: [NSAttributedString.Key: Any] = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        return [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.white, .paragraphStyle: p]
    }()

    func layout(_ n: Int, _ maxW: CGFloat, _ maxH: CGFloat) -> NSSize {
        scale = 1
        while true {
            cols = max(1, min(n, Grid.maxCols, Int((maxW - Grid.pad * 2) / tw)))
            let h = CGFloat((n + cols - 1) / cols) * th + Grid.pad * 2
            if h <= maxH || scale < 0.2 { return NSSize(width: CGFloat(cols) * tw + Grid.pad * 2, height: h) }
            scale *= 0.9
        }
    }

    func tileRect(_ i: Int) -> NSRect {
        NSRect(x: Grid.pad + CGFloat(i % cols) * tw, y: Grid.pad + CGFloat(i / cols) * th, width: tw, height: th)
    }

    override func draw(_ dirty: NSRect) {
        for (i, w) in wins.enumerated() {
            let f = tileRect(i)
            guard f.intersects(dirty) else { continue }
            if i == sel {
                NSColor.white.withAlphaComponent(0.2).setFill()
                NSBezierPath(roundedRect: f.insetBy(dx: 2, dy: 2), xRadius: 10, yRadius: 10).fill()
            }
            let alpha: CGFloat = w.minimized ? 0.5 : 1
            let area = NSRect(x: f.minX + 8, y: f.minY + 8, width: f.width - 16, height: Grid.ph * scale)
            let icon = w.app.icon ?? NSImage()
            if let img = previews[w.id] {
                img.draw(in: aspectFit(img.size, in: area), from: .zero, operation: .sourceOver, fraction: alpha, respectFlipped: true, hints: nil)
            } else {
                let s = min(area.width, area.height) * 0.6
                icon.draw(in: NSRect(x: area.midX - s / 2, y: area.midY - s / 2, width: s, height: s), from: .zero,
                          operation: .sourceOver, fraction: alpha, respectFlipped: true, hints: nil)
            }
            let ty = area.maxY + 6
            icon.draw(in: NSRect(x: f.minX + 8, y: ty, width: 16, height: 16), from: .zero, operation: .sourceOver,
                      fraction: 1, respectFlipped: true, hints: nil)
            // The selected tile's title makes room for the buttons.
            let titleW = f.width - (i == sel ? 80 : 36)
            (w.title as NSString).draw(in: NSRect(x: f.minX + 28, y: ty + 1, width: titleW, height: 16), withAttributes: Grid.attrs)
            if i == sel {
                let b = buttons(i)
                Grid.closeIcon?.draw(in: b.close, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                Grid.quitIcon?.draw(in: b.quit, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
        }
    }
}

// MARK: - Switcher

final class Switcher {
    let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    let grid = Grid()
    var active = false
    var timer: Timer?
    var lastTick = 0.0, finishAt = 0.0, slowStart = false
    var showWork: DispatchWorkItem?
    var tempKeys: [EventHotKeyRef] = []

    init() {
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.acceptsMouseMovedEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.appearance = NSAppearance(named: .vibrantDark)
        let fx = NSVisualEffectView()
        fx.material = .hudWindow
        fx.state = .active
        fx.blendingMode = .behindWindow
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 16
        fx.layer?.masksToBounds = true
        panel.contentView = fx
        grid.autoresizingMask = [.width, .height]
        fx.addSubview(grid)
    }

    func hotkey(_ id: UInt32) {
        finishIfPressedAgain()
        switch id {
        case 1, 2:
            let d = id == 1 ? 1 : -1
            active ? move(d) : start(d)
        case 3: stop()
        case 4: move(-1)
        case 5: move(1)
        case 6: moveRow(-1)
        case 7: moveRow(1)
        default: break
        }
    }

    func start(_ d: Int) {
        guard AXIsProcessTrusted() else { promptAccessibility(); return }
        let began = ProcessInfo.processInfo.systemUptime
        trackRecency()
        // The window being left must come second next time, even if its focus event was missed.
        let front = NSWorkspace.shared.frontmostApplication
        var current = front?.processIdentifier
        touchFocused(front)
        // Right after a switch, trust the switch over what is reported.
        if let p = unconfirmed() { touch(p.id, p.pid); current = p.pid }
        let wins = listWindows()
        guard !wins.isEmpty else { return }
        active = true
        grid.wins = wins
        // Skip the current window only if it is in the list (the frontmost app may have no standard window).
        let skip = wins.count > 1 && wins[0].app.processIdentifier == current ? 1 : 0
        grid.sel = d > 0 ? skip : wins.count - 1
        tempKeys = [register(kVK_Escape, optionKey, 3), register(kVK_LeftArrow, optionKey, 4), register(kVK_RightArrow, optionKey, 5),
                    register(kVK_UpArrow, optionKey, 6), register(kVK_DownArrow, optionKey, 7)].compactMap { $0 }
        finishAt = 0
        lastTick = ProcessInfo.processInfo.systemUptime
        slowStart = lastTick - began > 0.05
        let t = Timer(timeInterval: 0.01, repeats: true) { [unowned self] _ in self.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        makeClickTap()
        swallowUp = false
        if let clickTap { CGEvent.tapEnable(tap: clickTap, enable: true) }
        // Quick taps switch without ever showing the panel.
        let w = DispatchWorkItem { [unowned self] in
            self.tick()  // Option may be up already
            if self.active && self.finishAt == 0 { self.show() }
        }
        showWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: w)
    }

    // Switches once Option is up. After a stall (a busy app or system), taps made before the release
    // can still be on their way, and would otherwise start a second switch. Those made while start()
    // was listing windows are already queued here, so they need less time.
    func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let grace = now - lastTick > 0.05 ? 0.1 : slowStart ? 0.03 : 0
        lastTick = now
        slowStart = false
        finishIfPressedAgain()
        guard active, !optionDown() else { return }
        if finishAt == 0 { finishAt = now + grace }
        if now >= finishAt { finish() }
    }

    // Option was released and is down again: that is a new switch, so complete the one still waiting.
    func finishIfPressedAgain() {
        if active && finishAt != 0 && optionDown() { finish() }
    }

    func show() {
        let wins = grid.wins
        let ids = Set(wins.map(\.id))
        grid.previews = grid.previews.filter { ids.contains($0.key) }
        relayout()
        panel.orderFrontRegardless()
        // Minimized and hidden windows can't be captured; they keep their last preview.
        capture(Set(wins.filter { !$0.minimized && !$0.app.isHidden }.map(\.id))) { [unowned self] id, img in
            self.grid.previews[id] = img
            if self.active, let i = self.grid.wins.firstIndex(where: { $0.id == id }) { self.grid.setNeedsDisplay(self.grid.tileRect(i)) }
        }
    }

    func relayout() {
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main!
        let vf = screen.visibleFrame
        let size = grid.layout(grid.wins.count, vf.width * 0.9, vf.height * 0.9)
        panel.setFrame(NSRect(x: vf.midX - size.width / 2, y: vf.midY - size.height / 2, width: size.width, height: size.height), display: false)
        grid.needsDisplay = true
    }

    // Unsaved changes may make the window or app refuse; it reappears next time.
    func close(_ i: Int) {
        let w = grid.wins[i]
        if let b: AXUIElement = attr(w.ax, kAXCloseButtonAttribute) { AXUIElementPerformAction(b, kAXPressAction as CFString) }
        remove { $0.id == w.id }
    }

    func quit(_ i: Int) {
        let app = grid.wins[i].app
        app.terminate()
        remove { $0.app == app }
    }

    // Selection follows its window, or the next one if it was removed.
    func remove(_ gone: (Win) -> Bool) {
        let kept = grid.wins.prefix(grid.sel).filter { !gone($0) }.count
        grid.wins.removeAll(where: gone)
        guard !grid.wins.isEmpty else { stop(); return }
        grid.sel = min(kept, grid.wins.count - 1)
        relayout()
    }

    // Hotkey and mouse events can arrive after stop() has emptied the list.
    func move(_ d: Int) {
        guard active else { return }
        let n = grid.wins.count
        select((grid.sel + d + n) % n)
    }

    // Up/down by one row, wrapping to the other end of the same column.
    func moveRow(_ d: Int) {
        let n = grid.wins.count, c = grid.cols, col = grid.sel % c, s = grid.sel + d * c
        select(s >= n ? col : s < 0 ? col + (n - 1 - col) / c * c : s)
    }

    func select(_ i: Int) {
        guard active else { return }
        grid.setNeedsDisplay(grid.tileRect(grid.sel))
        grid.sel = i
        grid.setNeedsDisplay(grid.tileRect(i))
    }

    func finish() {
        guard active else { return }
        let w = grid.wins[grid.sel]
        stop()
        focus(w)
        touch(w.id, w.app.processIdentifier)
        pending = w.id == 0 ? nil : (w.id, w.app.processIdentifier, ProcessInfo.processInfo.systemUptime + 0.7)
    }

    func stop() {
        timer?.invalidate(); timer = nil
        showWork?.cancel(); showWork = nil
        panel.orderOut(nil)
        // Keep the tap until the swallowed click's mouse-up has been eaten too.
        if let clickTap, !swallowUp { CGEvent.tapEnable(tap: clickTap, enable: false) }
        tempKeys.forEach { UnregisterEventHotKey($0) }
        tempKeys = []
        grid.wins = []
        active = false
    }
}

// MARK: - Hotkeys and startup

func register(_ key: Int, _ mods: Int, _ id: UInt32) -> EventHotKeyRef? {
    var ref: EventHotKeyRef?
    let st = RegisterEventHotKey(UInt32(key), UInt32(mods), EventHotKeyID(signature: 0x414C_5442, id: id), GetApplicationEventTarget(), 0, &ref)
    if st != noErr { NSLog("RegisterEventHotKey(%d) failed: %d", id, st) }
    return ref
}

func promptAccessibility() {
    AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
}

let app = NSApplication.shared
let switcher = Switcher()

// A click outside the open switcher cancels it and is swallowed: with Option held it would otherwise
// reach the clicked app as an Option-click, which hides apps. Enabled only while the switcher is open.
var swallowUp = false
var clickTap: CFMachPort?

// Creating the tap needs Accessibility, so start() retries until it has been granted.
func makeClickTap() {
    guard clickTap == nil else { return }
    clickTap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
        eventsOfInterest: [CGEventType.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp].reduce(0) { $0 | 1 << $1.rawValue },
        callback: { _, type, event, _ in
            switch type {
            case .tapDisabledByTimeout, .tapDisabledByUserInput:
                if switcher.active, let clickTap { CGEvent.tapEnable(tap: clickTap, enable: true) }
            case .leftMouseDown, .rightMouseDown:
                let p = switcher.panel
                if switcher.active && !(p.isVisible && NSMouseInRect(NSEvent.mouseLocation, p.frame, false)) {
                    swallowUp = true
                    switcher.stop()
                    return nil
                }
            case .leftMouseUp, .rightMouseUp:
                if swallowUp {
                    swallowUp = false
                    if !switcher.active, let clickTap { CGEvent.tapEnable(tap: clickTap, enable: false) }
                    return nil
                }
            default: break
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: nil)
    if let clickTap {
        CGEvent.tapEnable(tap: clickTap, enable: false)
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, clickTap, 0), .commonModes)
    }
}
makeClickTap()

var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
    var hk = EventHotKeyID()
    GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                      MemoryLayout<EventHotKeyID>.size, nil, &hk)
    switcher.hotkey(hk.id)
    return noErr
}, 1, &spec, nil, nil)
_ = register(kVK_Tab, optionKey, 1)
_ = register(kVK_Tab, optionKey | shiftKey, 2)

// A hung app must not stall the switcher.
AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.1)
if !AXIsProcessTrusted() { promptAccessibility() }

// Focus changes within an app come from its observer; switching apps (Cmd+Tab, Dock, clicks) from here.
let ws = NSWorkspace.shared.notificationCenter
ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { n in
    guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
    touchFocused(app)
    observe(app, retries: 20)
}
ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { n in
    guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
    observers[app.processIdentifier] = nil
    mainSettled.remove(app.processIdentifier)
    lastFocused[app.processIdentifier] = nil
}
ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { _ in spaceChanged = true }
trackRecency()
if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }

app.run()
