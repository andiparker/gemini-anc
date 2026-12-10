// Menu-bar front end for the `anc` CLI (Devialet Gemini II ANC control).
// Build: swiftc -O ancbar.swift -o ancbar    Run: ./ancbar   (lives in the menu bar)
import AppKit
import ServiceManagement

let modes = [("Noise Cancellation", "on", "ANC on"),
             ("Transparency", "transparency", "transparency"),
             ("Off (Neutral)", "off", "off")]
let modeIcon = ["on": "waveform.slash", "transparency": "ear", "off": "headphones"]  // current mode at a glance
let lowBattery = 20  // percent threshold for the ⚠️ warning
let minRefreshGap: TimeInterval = 30  // ponytail: a refresh is a full BLE reconnect (~1.5–2.5s of radio), so menu opens closer than this keep the last known state instead of hammering the radio

func ancBinary() -> String {
    // $ANC_BIN override, else the `anc` sibling next to this executable (the bundled case). The real
    // executable path, not argv[0] — argv[0] can be relative or spoofed depending on how we were launched.
    // No $PATH search: Process would resolve a bare name relative to cwd, not PATH, so return the
    // sibling path even if absent — Process then fails cleanly rather than doing a surprising cwd lookup.
    if let e = ProcessInfo.processInfo.environment["ANC_BIN"], !e.isEmpty { return e }
    let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
    return URL(fileURLWithPath: exe).deletingLastPathComponent().appendingPathComponent("anc").path
}

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var item: NSStatusItem!
    var batteryItem: NSMenuItem!
    var loginItem: NSMenuItem!
    let bin = ancBinary()
    var busy = false
    var running: Process?     // in-flight child op, so quitting can reap it (it holds the BLE connection)
    var quitting = false      // set before terminate: async completions landing mid-teardown must not touch the UI
    var pending: String?      // a mode clicked while busy, run when the current op finishes
    var lastStatus = Date.distantPast  // last completed status refresh; gates the menu-open refresh (never within minRefreshGap)
    var current: String?      // the CLI mode string, e.g. "on"
    var lastBattery = "🔋  …"  // last confirmed levels, restored when an op yields no fresh battery lines

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setIcon("headphones", dim: true)
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (label, mode, _) in modes {
            let mi = NSMenuItem(title: label, action: #selector(pick(_:)), keyEquivalent: "")
            mi.target = self; mi.representedObject = mode; menu.addItem(mi)
        }
        menu.addItem(.separator())
        batteryItem = NSMenuItem(title: "", action: nil, keyEquivalent: ""); menu.addItem(batteryItem)
        setBattery("🔋  …")
        menu.addItem(.separator())
        let r = NSMenuItem(title: "Refresh", action: #selector(refresh), keyEquivalent: "r"); r.target = self; menu.addItem(r)
        loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: ""); loginItem.target = self; menu.addItem(loginItem)
        let a = NSMenuItem(title: "About ANC", action: #selector(about), keyEquivalent: ""); a.target = self; menu.addItem(a)
        let q = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q"); q.target = self; menu.addItem(q)
        menu.delegate = self
        item.menu = menu
        updateLoginState()
        refresh()  // seed mode + battery from the buds
    }

    func applicationWillTerminate(_ n: Notification) {
        quitting = true
        running?.terminate()  // a running op can hold the BLE connection for up to 25s; don't wait it out
    }

    func menuWillOpen(_ menu: NSMenu) { updateLoginState(); doRefresh() }  // throttled inside doRefresh

    // Run `anc <arg>` off the main thread; deliver (stdout, humanError) back on main. On success
    // stdout is non-nil and the error is nil; on failure stdout holds only salvageable partial
    // output (see `salvage`), nil for a total failure.
    func anc(_ arg: String, _ done: @escaping (String?, String?) -> Void) {
        guard FileManager.default.isExecutableFile(atPath: bin) else {
            // Missing/broken `anc` (or a bad $ANC_BIN): report it directly, before busy is set —
            // running it and letting p.run()'s throw funnel through humanError's stderr heuristics
            // would flatten this to a generic "Unavailable" indistinguishable from a BLE problem.
            done(nil, "ANC helper binary not found — reinstall the app")
            return
        }
        busy = true; item.button?.appearsDisabled = true
        let p = Process(); p.executableURL = URL(fileURLWithPath: bin); p.arguments = [arg]
        running = p  // kept so applicationWillTerminate can reap the child if the user quits mid-op
        DispatchQueue.global().async {
            let out = Pipe(); let err = Pipe(); p.standardOutput = out; p.standardError = err
            var stdout = "", stderr = "", ok = false
            do {
                try p.run()
                // `anc` output is a few short lines, so draining both pipes before waitUntilExit is safe.
                stdout = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                stderr = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                p.waitUntilExit(); ok = p.terminationStatus == 0
            } catch { stderr = "\(error)" }
            DispatchQueue.main.async {
                guard !self.quitting else { return }  // quit mid-op: nothing left to update, and the UI is going away
                self.running = nil; self.busy = false
                if ok { done(stdout.trimmingCharacters(in: .whitespacesAndNewlines), nil) }
                else  { done(self.salvage(stdout), self.humanError(stderr)) }
                if let pm = self.pending { self.pending = nil; self.performMode(pm) }  // run a queued click
            }
        }
    }

    // `anc status` exits 1 when it couldn't read the mode, but battery lines already printed to
    // stdout are still good data; keep them so the menu shows what did land. No battery line —
    // e.g. a failed mode write — means nothing to salvage: the op fails whole, as before.
    func salvage(_ stdout: String) -> String? {
        let lines = stdout.split(separator: "\n").map(String.init)
        return batteryLines(lines).isEmpty ? nil : stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Map the CLI's stderr to one actionable line for the menu.
    func humanError(_ stderr: String) -> String {
        let e = stderr.lowercased()
        if e.contains("permission") || e.contains("privacy") { return "Bluetooth access needed (System Settings)" }
        if e.contains("bluetooth is off") { return "Bluetooth is off" }
        if e.contains("not supported") { return "Bluetooth not supported" }
        if e.contains("could not read") { return "Couldn't read the ANC mode — take the buds out of the case and retry" }
        if e.contains("write failed") || e.contains("discovery failed") { return "Earbud read/write failed — try again" }
        if e.contains("timed out") || e.contains("not found") || e.contains("disconnected") || e.contains("connect failed") { return "Earbuds not found — take them out of the case" }
        return "Unavailable"
    }

    func performMode(_ mode: String) {
        setBattery("⋯  Switching…")
        anc(mode) { out, err in
            if let err = err { self.showError(err, partial: out) } else if let out = out { self.apply(out) }
        }
    }

    @objc func pick(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String else { return }
        if busy { pending = mode; setBattery("⋯  Switching…"); return }  // queue instead of silently dropping
        performMode(mode)
    }
    @objc func refresh() { doRefresh(force: true) }  // explicit menu item: always hit the radio

    func doRefresh(force: Bool = false) {
        guard !busy else { return }
        if !force && Date().timeIntervalSince(lastStatus) < minRefreshGap { return }  // menu-open throttled; "Refresh" and the launch seed bypass
        anc("status") { out, err in
            self.lastStatus = Date()  // completed op — success or failure — starts the throttle window
            if let err = err { self.showError(err, partial: out) } else if let out = out { self.apply(out) }
        }
    }

    func apply(_ output: String) {
        // `status` prints the mode on line 1 and one battery line per device below it; a mode write
        // prints just the mode. Line 1 drives the checkmark + icon either way.
        let lines = output.split(separator: "\n").map(String.init)
        current = lines.first.flatMap { l in modes.first { $0.2 == l }?.1 }
        item.button?.toolTip = lines.first.map { "ANC: \($0)" } ?? "ANC: unknown"
        for mi in item.menu?.items ?? [] {
            if let m = mi.representedObject as? String { mi.state = (m == current) ? .on : .off }
        }
        setIcon(current.flatMap { modeIcon[$0] } ?? "headphones", dim: current == nil)
        // Only status carries battery lines; leave the last value after a plain mode write.
        let parts = batteryLines(lines)
        if !parts.isEmpty { setBattery("🔋  " + parts.joined(separator: "     ")) }
        else { setBattery(lastBattery) }  // a mode write carries no battery lines: keep the last known, not "Switching…"
    }

    // Battery lines like "left  34%" → "Left 34%", ⚠️ when low. Everything below the mode line;
    // the case level is dropped. Shared with `salvage` so partial output renders the same way.
    func batteryLines(_ lines: [String]) -> [String] {
        lines.dropFirst().filter { !$0.hasPrefix("case") }.map { l -> String in
            let t = l.split(separator: " ").filter { !$0.isEmpty }
            let name = t.first.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? ""
            let pctStr = t.count > 1 ? String(t[1]) : ""
            let warn = (Int(pctStr.filter(\.isNumber)) ?? 100) < lowBattery ? "⚠️ " : ""
            return "\(warn)\(name) \(pctStr)"
        }
    }

    // A failed op must never look like success: show the reason and clear the checkmarks — after a
    // failure we can't confirm which mode the buds are actually in. Salvaged partial output (status
    // printed battery lines before failing to read the mode) still fills the battery row, but the
    // checkmarks stay cleared: salvaged lines never carry a confirmed mode, so none may be implied.
    func showError(_ msg: String?, partial: String? = nil) {
        item.button?.toolTip = "ANC: \(msg ?? "Unavailable")"
        let parts = partial.flatMap { batteryLines($0.split(separator: "\n").map(String.init)) } ?? []
        setBattery(parts.isEmpty ? "⚠︎  \(msg ?? "Unavailable")" : "🔋  " + parts.joined(separator: "     "))
        setIcon("headphones", dim: true)
        for mi in item.menu?.items ?? [] { if mi.representedObject is String { mi.state = .off } }
    }

    func setBattery(_ s: String) {
        if s.hasPrefix("🔋") { lastBattery = s }  // remember confirmed levels; placeholders/errors don't overwrite
        batteryItem.attributedTitle = NSAttributedString(string: s, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.labelColor])
    }
    func setIcon(_ symbol: String, dim: Bool) {
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "ANC") {
            img.isTemplate = true; item.button?.image = img
        }
        item.button?.appearsDisabled = dim || busy
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { NSSound.beep() }  // e.g. running the bare binary rather than the installed .app
        updateLoginState()
    }
    func updateLoginState() { loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off }

    @objc func about() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "ANC",
            .applicationVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev",
            .credits: NSAttributedString(string: "Devialet Gemini II noise-cancellation control"),
            .init(rawValue: "Copyright"): "© 2026 Andi Parker",
        ])
    }
    @objc func quit() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
let d = App(); app.delegate = d
app.setActivationPolicy(.accessory)  // menu-bar only, no Dock icon
app.run()
