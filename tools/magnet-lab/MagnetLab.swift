// Magnet Lab — a throwaway probe, not part of the app.
//
// Question it answers: while a window is being dragged the ordinary way (the
// WindowServer is moving it), which public mechanism can hold one of its edges
// on a line without the window visibly fighting the hand?
//
// A person drags; the lab applies one mechanism (picked 1-6 on its panel),
// samples where the window actually was at 240 Hz, and reports how far it
// strayed from the line while it was supposed to be held.
//
//   1  off          nothing — baseline, shows macOS's own edge sticking
//   2  hold         warp the cursor back onto the line each event
//   3  hold+rewrite warp, and also rewrite the event's location
//   4  rewrite      rewrite the event's location only
//   5  ax live      write the window's position through Accessibility each event
//   6  on release   leave the drag alone, draw the line, one write at mouse-up
//
// Build:  swiftc -O tools/magnet-lab/MagnetLab.swift -o build/magnet-lab/MagnetLab
// Run:    build/magnet-lab/MagnetLab "$PWD"
// All geometry is CG global, top-left origin.

import AppKit
import ApplicationServices

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

enum Mode: Int {
    case off = 1, hold, holdRewrite, rewrite, axLive, onRelease
    var holdsCursor: Bool { self == .hold || self == .holdRewrite }
    var rewritesEvent: Bool { self == .holdRewrite || self == .rewrite }
}

/// How close an edge must come to a line to be pulled onto it, and how far the
/// hand must then push before it lets go.
private let pullIn: CGFloat = 10
private let letGo: CGFloat = 18

struct Axis {
    var line: CGFloat?          // the line this axis is held on
    var origin: CGFloat = 0     // window origin on this axis while held
    var cursor: CGFloat = 0     // cursor coordinate that puts it there
    var pull: CGFloat = 0       // how far the hand has pushed since sticking
    var blocked: CGFloat?       // just let go of this line; not until clear of it
    var stuckAt: Double = 0

    mutating func update(hand: CGFloat, delta: CGFloat, grab: CGFloat, length: CGFloat,
                         lines: [CGFloat], holds: Bool, now: Double) {
        if let held = line {
            pull = holds ? pull + delta : hand - cursor
            if abs(pull) > letGo {
                line = nil
                blocked = holds ? held : nil
            }
            return
        }
        let free = hand - grab
        if let b = blocked, min(abs(free - b), abs(free + length - b)) > pullIn + 2 {
            blocked = nil
        }
        var best: (d: CGFloat, line: CGFloat)?
        for l in lines where l != blocked {
            for edge in [free, free + length] {
                let d = l - edge
                if abs(d) <= pullIn, abs(d) < abs(best?.d ?? .infinity) { best = (d, l) }
            }
        }
        if let best {
            line = best.line
            origin = free + best.d
            cursor = hand + best.d
            pull = -best.d
            stuckAt = now
        }
    }
}

struct Sample {
    let t: Double
    let win: CGRect
    let cur: CGPoint
    let sx: CGFloat?
    let sy: CGFloat?
    let sxAt: Double
    let syAt: Double
}

final class DragSession {
    let windowID: CGWindowID
    let pid: pid_t
    let startCursor: CGPoint
    let startBounds: CGRect
    let mode: Mode
    var confirmed = false
    var dead = false
    var vLines: [CGFloat] = []
    var hLines: [CGFloat] = []
    var x = Axis()
    var y = Axis()
    var axWindow: AXUIElement?
    var lastAXWrite: Double = 0
    var warps = 0
    var samples: [Sample] = []
    var events: [String] = []

    init(windowID: CGWindowID, pid: pid_t, startCursor: CGPoint, startBounds: CGRect, mode: Mode) {
        self.windowID = windowID
        self.pid = pid
        self.startCursor = startCursor
        self.startBounds = startBounds
        self.mode = mode
    }
}

final class Lab: NSObject, NSApplicationDelegate {
    static let shared = Lab()

    var mode: Mode = .off
    var session: DragSession?
    var tap: CFMachPort?
    var sampler: Timer?
    var outDir = URL(fileURLWithPath: NSTemporaryDirectory())
    var debugLog: URL?
    let runID = Int(Date().timeIntervalSince1970)
    var dragCount = 0
    var policyCache: [pid_t: Bool] = [:]

    var panel: NSPanel!
    var readout: NSTextField!
    var vGuide: NSPanel!
    var hGuide: NSPanel!

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.count > 1 {
            let root = URL(fileURLWithPath: CommandLine.arguments[1])
            outDir = root.appendingPathComponent("build/magnet-lab")
            debugLog = root.appendingPathComponent("debug.txt")
        }
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        buildPanel()
        vGuide = makeGuide()
        hGuide = makeGuide()
        startTap()
    }

    private func buildPanel() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 78),
            styleMask: [.titled, .closable, .nonactivatingPanel, .utilityWindow],
            backing: .buffered, defer: false
        )
        panel.title = "Magnet Lab"
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = NSColor(white: 0x17 / 255.0, alpha: 1)

        let picker = NSSegmentedControl(
            labels: ["1", "2", "3", "4", "5", "6"], trackingMode: .selectOne,
            target: self, action: #selector(pickMode(_:))
        )
        picker.frame = NSRect(x: 16, y: 40, width: 268, height: 24)
        picker.selectedSegment = 0
        panel.contentView?.addSubview(picker)

        readout = NSTextField(labelWithString: "")
        readout.frame = NSRect(x: 16, y: 12, width: 268, height: 18)
        readout.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        readout.textColor = NSColor(white: 0xED / 255.0, alpha: 1)
        panel.contentView?.addSubview(readout)

        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            panel.setFrameTopLeftPoint(NSPoint(x: f.maxX - 320, y: f.maxY - 20))
        }
        panel.orderFrontRegardless()
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: panel, queue: .main
        ) { _ in NSApp.terminate(nil) }
    }

    private func makeGuide() -> NSPanel {
        let guide = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        guide.isOpaque = false
        guide.backgroundColor = NSColor(red: 0, green: 0xD4 / 255.0, blue: 1, alpha: 1)
        guide.hasShadow = false
        guide.level = .floating
        guide.ignoresMouseEvents = true
        guide.collectionBehavior = [.canJoinAllSpaces, .stationary]
        return guide
    }

    @objc private func pickMode(_ sender: NSSegmentedControl) {
        mode = Mode(rawValue: sender.selectedSegment + 1) ?? .off
        readout.stringValue = ""
    }

    private func startTap() {
        let mask = (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.leftMouseUp.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, _ in
            Lab.shared.handle(type: type, event: event)
            return Unmanaged.passUnretained(event)
        }
        var where_ = "hid"
        var port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                     eventsOfInterest: CGEventMask(mask), callback: callback, userInfo: nil)
        if port == nil {
            where_ = "session"
            port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                     eventsOfInterest: CGEventMask(mask), callback: callback, userInfo: nil)
        }
        guard let port else {
            print("tap=FAILED")
            readout.stringValue = "no event tap"
            return
        }
        tap = port
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        print("tap=\(where_) ok")
        fflush(stdout)
    }

    // MARK: The gesture

    func handle(type: CGEventType, event: CGEvent) {
        switch type {
        case .leftMouseDown: begin(at: event.location)
        case .leftMouseDragged: dragged(event)
        case .leftMouseUp: end(at: event.location)
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        default: break
        }
    }

    private func begin(at point: CGPoint) {
        session = nil
        guard let hit = topmostWindow(at: point) else { return }
        session = DragSession(windowID: hit.id, pid: hit.pid, startCursor: point,
                              startBounds: hit.bounds, mode: mode)
    }

    private func dragged(_ event: CGEvent) {
        guard let s = session, !s.dead else { return }
        let loc = event.location
        let now = ProcessInfo.processInfo.systemUptime

        if !s.confirmed {
            let cdx = loc.x - s.startCursor.x, cdy = loc.y - s.startCursor.y
            let travel = hypot(cdx, cdy)
            guard travel > 4 else { return }
            guard let b = windowBounds(s.windowID) else { s.dead = true; return }
            if abs(b.width - s.startBounds.width) > 2 || abs(b.height - s.startBounds.height) > 2 {
                s.dead = true   // a resize, not a move
                return
            }
            let odx = b.minX - s.startBounds.minX, ody = b.minY - s.startBounds.minY
            guard hypot(odx, ody) > 2, abs(odx - cdx) < 14, abs(ody - cdy) < 14 else {
                if travel > 80 { s.dead = true }
                return
            }
            s.confirmed = true
            (s.vLines, s.hLines) = lines(excluding: s.windowID)
            s.axWindow = axWindow(pid: s.pid, id: s.windowID)
            startSampling()
        }

        let dx = CGFloat(event.getIntegerValueField(.mouseEventDeltaX))
        let dy = CGFloat(event.getIntegerValueField(.mouseEventDeltaY))
        var action = ""

        if s.mode != .off {
            let holds = s.mode.holdsCursor
            s.x.update(hand: loc.x, delta: dx, grab: s.startCursor.x - s.startBounds.minX,
                       length: s.startBounds.width, lines: s.vLines, holds: holds, now: now)
            s.y.update(hand: loc.y, delta: dy, grab: s.startCursor.y - s.startBounds.minY,
                       length: s.startBounds.height, lines: s.hLines, holds: holds, now: now)

            let stuck = s.x.line != nil || s.y.line != nil
            let target = CGPoint(x: s.x.line != nil ? s.x.cursor : loc.x,
                                 y: s.y.line != nil ? s.y.cursor : loc.y)

            if stuck, holds, abs(target.x - loc.x) > 0.5 || abs(target.y - loc.y) > 0.5 {
                CGWarpMouseCursorPosition(target)
                // Cancels the pause the system otherwise puts after a warp.
                CGAssociateMouseAndMouseCursorPosition(1)
                s.warps += 1
                action += "warp "
            }
            if stuck, s.mode.rewritesEvent {
                event.location = target
                action += "rewrite "
            }
            if stuck, s.mode == .axLive, let win = s.axWindow, now - s.lastAXWrite > 0.008 {
                let gx = s.startCursor.x - s.startBounds.minX, gy = s.startCursor.y - s.startBounds.minY
                setPosition(win, CGPoint(x: s.x.line != nil ? s.x.origin : loc.x - gx,
                                         y: s.y.line != nil ? s.y.origin : loc.y - gy))
                s.lastAXWrite = now
                action += "ax "
            }
            if s.mode == .onRelease { showGuides(for: s) }
        }

        s.events.append(String(
            format: "%.4f,%.1f,%.1f,%.0f,%.0f,%@,%@,%@", now, loc.x, loc.y, dx, dy,
            s.x.line.map { String(format: "%.0f", $0) } ?? "",
            s.y.line.map { String(format: "%.0f", $0) } ?? "", action
        ))
    }

    private func end(at point: CGPoint) {
        guard let s = session else { return }
        session = nil
        sampler?.invalidate()
        sampler = nil
        hideGuides()
        guard s.confirmed else { return }

        if s.mode == .onRelease, s.x.line != nil || s.y.line != nil, let win = s.axWindow,
           let b = windowBounds(s.windowID) {
            setPosition(win, CGPoint(x: s.x.line != nil ? s.x.origin : b.minX,
                                     y: s.y.line != nil ? s.y.origin : b.minY))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [self] in report(s) }
    }

    // MARK: Measuring

    private func startSampling() {
        sampler?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 240.0, repeats: true) { [weak self] _ in
            guard let self, let s = self.session, s.confirmed,
                  let b = self.windowBounds(s.windowID) else { return }
            s.samples.append(Sample(
                t: ProcessInfo.processInfo.systemUptime, win: b,
                cur: CGEvent(source: nil)?.location ?? .zero,
                sx: s.x.line != nil ? s.x.origin : nil, sy: s.y.line != nil ? s.y.origin : nil,
                sxAt: s.x.stuckAt, syAt: s.y.stuckAt
            ))
        }
        timer.tolerance = 0
        RunLoop.main.add(timer, forMode: .common)
        sampler = timer
    }

    private func report(_ s: DragSession) {
        dragCount += 1
        let final = windowBounds(s.windowID) ?? .zero

        // Wobble: how far the window sat from the line while held, skipping the
        // first 40 ms after each stick (the window is still travelling to it).
        // In mode 6 nothing is held during the drag, so only the gap counts.
        var maxX: CGFloat = 0, maxY: CGFloat = 0, offX = 0, offY = 0, nX = 0, nY = 0
        if s.mode != .onRelease {
            for sample in s.samples {
                if let sx = sample.sx, sample.t - sample.sxAt >= 0.04 {
                    let d = abs(sample.win.minX - sx)
                    nX += 1; maxX = max(maxX, d); if d > 0.5 { offX += 1 }
                }
                if let sy = sample.sy, sample.t - sample.syAt >= 0.04 {
                    let d = abs(sample.win.minY - sy)
                    nY += 1; maxY = max(maxY, d); if d > 0.5 { offY += 1 }
                }
            }
        }
        let gapX = s.x.line != nil ? abs(final.minX - s.x.origin) : 0
        let gapY = s.y.line != nil ? abs(final.minY - s.y.origin) : 0
        let held = s.x.line != nil || s.y.line != nil

        readout.stringValue = s.mode == .off
            ? "mode 1"
            : String(format: "mode %d   wobble %.0f px   gap %@", s.mode.rawValue, max(maxX, maxY),
                     held ? String(format: "%.0f px", max(gapX, gapY)) : "–")

        let app = NSRunningApplication(processIdentifier: s.pid)?.localizedName ?? "?"
        let summary = String(
            format: "magnet-lab run=%d drag=%d mode=%d app=%@ events=%d samples=%d warps=%d "
                + "heldX=%d offX=%d maxDevX=%.1f heldY=%d offY=%d maxDevY=%.1f endHeld=%@ gapX=%.1f gapY=%.1f ax=%@",
            runID, dragCount, s.mode.rawValue, app, s.events.count, s.samples.count, s.warps,
            nX, offX, maxX, nY, offY, maxY, held ? "yes" : "no", gapX, gapY, s.axWindow != nil ? "yes" : "no"
        )
        print(summary)
        fflush(stdout)
        if let debugLog { append(summary + "\n", to: debugLog) }

        let stem = String(format: "%d-drag%03d-mode%d", runID, dragCount, s.mode.rawValue)
        let events = "t,curX,curY,dx,dy,lineX,lineY,action\n" + s.events.joined(separator: "\n") + "\n"
        try? events.write(to: outDir.appendingPathComponent(stem + "-events.csv"), atomically: true, encoding: .utf8)
        var rows = "t,winX,winY,curX,curY,heldX,heldY\n"
        for sample in s.samples {
            rows += String(format: "%.4f,%.1f,%.1f,%.1f,%.1f,%@,%@\n", sample.t, sample.win.minX, sample.win.minY,
                           sample.cur.x, sample.cur.y,
                           sample.sx.map { String(format: "%.1f", $0) } ?? "",
                           sample.sy.map { String(format: "%.1f", $0) } ?? "")
        }
        try? rows.write(to: outDir.appendingPathComponent(stem + "-samples.csv"), atomically: true, encoding: .utf8)
    }

    private func append(_ text: String, to url: URL) {
        guard let data = text.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    // MARK: Guides (mode 6)

    private func showGuides(for s: DragSession) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let all = NSScreen.screens.reduce(CGRect.null) { $0.union($1.frame) }
        if let line = s.x.line {
            vGuide.setFrame(NSRect(x: line - 1, y: all.minY, width: 2, height: all.height), display: true)
            vGuide.orderFrontRegardless()
        } else {
            vGuide.orderOut(nil)
        }
        if let line = s.y.line {
            hGuide.setFrame(NSRect(x: all.minX, y: primaryHeight - line - 1, width: all.width, height: 2), display: true)
            hGuide.orderFrontRegardless()
        } else {
            hGuide.orderOut(nil)
        }
    }

    private func hideGuides() {
        vGuide.orderOut(nil)
        hGuide.orderOut(nil)
    }

    // MARK: Window server and Accessibility

    private func isRegularApp(_ pid: pid_t) -> Bool {
        if let cached = policyCache[pid] { return cached }
        let regular = NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular
        policyCache[pid] = regular
        return regular
    }

    private func ordinaryWindows() -> [(id: CGWindowID, pid: pid_t, bounds: CGRect)] {
        guard let entries = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        var result: [(CGWindowID, pid_t, CGRect)] = []
        for entry in entries {
            guard let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue, layer == 0,
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let number = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid != me,
                  let dict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict),
                  bounds.width >= 80, bounds.height >= 80, isRegularApp(pid)
            else { continue }
            result.append((number, pid, bounds))
        }
        return result
    }

    private func topmostWindow(at point: CGPoint) -> (id: CGWindowID, pid: pid_t, bounds: CGRect)? {
        ordinaryWindows().first { $0.bounds.contains(point) }
    }

    private func windowBounds(_ id: CGWindowID) -> CGRect? {
        guard let entries = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let dict = entries.first?[kCGWindowBounds as String] as? NSDictionary
        else { return nil }
        return CGRect(dictionaryRepresentation: dict)
    }

    /// Every edge the dragged window could stick to: the usable area of each
    /// screen, and each window that is not completely hidden behind another.
    private func lines(excluding id: CGWindowID) -> (v: [CGFloat], h: [CGFloat]) {
        var v = Set<CGFloat>(), h = Set<CGFloat>()
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        for screen in NSScreen.screens {
            let f = screen.visibleFrame
            v.insert(f.minX); v.insert(f.maxX)
            h.insert(primaryHeight - f.maxY); h.insert(primaryHeight - f.minY)
        }
        var above: [CGRect] = []
        for window in ordinaryWindows() where window.id != id {
            if !above.contains(where: { $0.contains(window.bounds) }) {
                v.insert(window.bounds.minX); v.insert(window.bounds.maxX)
                h.insert(window.bounds.minY); h.insert(window.bounds.maxY)
            }
            above.append(window.bounds)
        }
        return (v.sorted(), h.sorted())
    }

    private func axWindow(pid: pid_t, id: CGWindowID) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        for window in windows {
            var wid: CGWindowID = 0
            if _AXUIElementGetWindow(window, &wid) == .success, wid == id { return window }
        }
        return nil
    }

    private func setPosition(_ window: AXUIElement, _ point: CGPoint) {
        var point = point
        guard let value = AXValueCreate(.cgPoint, &point) else { return }
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.delegate = Lab.shared
app.run()
