// A plain AppKit app whose windows the test runner controls. It reads one command per line from the
// FIFO in argv[1] and answers each with one line on the FIFO in argv[2]. It quits when the runner goes away.
import AppKit

let args = CommandLine.arguments
let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Fixture"
var windows: [Int: NSWindow] = [:]
var reply: FileHandle!

func makeWindow(_ title: String) -> NSWindow {
    let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 150),
                     styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    w.title = title
    w.isReleasedWhenClosed = false
    w.tabbingMode = .disallowed
    w.animationBehavior = .none
    windows[w.windowNumber] = w
    return w
}

func run(_ line: String) -> String {
    let p = line.split(separator: " ").map(String.init)
    let n = p.count > 1 ? Int(p[1]) ?? 0 : 0
    switch p.first {
    case "window":  // window <x> <y from top>: opens a window in front, as Cmd+N would
        let w = makeWindow("\(name) \(windows.count + 1)")
        w.setFrameTopLeftPoint(NSPoint(x: CGFloat(n), y: NSScreen.screens[0].frame.maxY - CGFloat(Int(p[2])!)))
        w.makeKeyAndOrderFront(nil)
        w.orderFrontRegardless()
        return "\(w.windowNumber)"
    case "tab":  // tab <window>: opens a tab next to it and selects it, as Cmd+T would
        guard let host = windows[n] else { return "error" }
        let w = makeWindow("\(name) tab \(windows.count + 1)")
        host.tabbingMode = .preferred
        w.tabbingMode = .preferred
        host.addTabbedWindow(w, ordered: .above)
        w.makeKeyAndOrderFront(nil)
        return "\(w.windowNumber)"
    case "select":  // select <window>: shows that tab
        windows[n]?.makeKeyAndOrderFront(nil)
        return "ok"
    case "close":
        windows.removeValue(forKey: n)?.close()
        return "ok"
    case "minimize":
        windows[n]?.miniaturize(nil)
        return "ok"
    case "dialog":  // a floating panel, which the switcher does not list
        let d = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled, .closable, .utilityWindow],
                        backing: .buffered, defer: false)
        d.isReleasedWhenClosed = false
        d.title = "\(name) dialog"
        d.center()
        windows[d.windowNumber] = d
        d.makeKeyAndOrderFront(nil)
        return "\(d.windowNumber)"
    case "freeze":  // freeze <ms>: stops answering, like a busy app
        DispatchQueue.main.async { usleep(UInt32(n) * 1000) }
        return "ok"
    default:
        return "error"
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    // A slow launch: the process exists, but does not answer Accessibility yet.
    func applicationWillFinishLaunching(_: Notification) {
        if args.count > 3, let ms = UInt32(args[3]) { usleep(ms * 1000) }
    }
    func applicationDidFinishLaunching(_: Notification) {
        Thread.detachNewThread {
            // Opening a FIFO waits for the other end, so the order matches the runner's.
            guard let input = fopen(args[1], "r"), let out = FileHandle(forWritingAtPath: args[2]) else { exit(1) }
            reply = out
            while let line = readLine(from: input) {
                let answer = DispatchQueue.main.sync { run(line) }
                reply.write(Data((answer + "\n").utf8))
            }
            exit(0)
        }
    }
}

func readLine(from f: UnsafeMutablePointer<FILE>) -> String? {
    var buf = [CChar](repeating: 0, count: 256)
    guard fgets(&buf, 256, f) != nil else { return nil }
    return String(cString: buf).trimmingCharacters(in: .newlines)
}

guard args.count > 2 else { print("Started by the test runner only."); exit(1) }
signal(SIGPIPE, SIG_IGN)
let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
