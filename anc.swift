// Devialet Gemini II ANC control over BLE (Devialet GATT Audio service).
// Build: swiftc -O anc.swift -o anc      Usage: anc on|off|transparency|status
// `status` also reports per-bud + case battery levels.
import CoreBluetooth
import Foundation

let svc = CBUUID(string: "0000D805-0000-0000-6465-7669616C6574")   // Audio
let chr = CBUUID(string: "0000DA03-0000-0000-6465-7669616C6574")   // CurrentAncConfiguration (uint8)
let modes: [String: UInt8] = ["on": 0, "off": 1, "transparency": 2] // Cancellation / Neutral / Transparency
let names = ["ANC on", "off", "transparency"]

// Each device (two buds + case) exposes a standard Battery Level (0x2A19) in its own Devialet service.
let batChr = CBUUID(string: "2A19")
let batSvcs: [(uuid: CBUUID, label: String)] = [
    (CBUUID(string: "0000D801-0000-0000-6465-7669616C6574"), "left"),
    (CBUUID(string: "0000D802-0000-0000-6465-7669616C6574"), "right"),
    (CBUUID(string: "0000D803-0000-0000-6465-7669616C6574"), "case"),
]

let peerCache = NSHomeDirectory() + "/Library/Application Support/ANC/peer"  // cached peripheral UUID: skip the scan on later runs (dir created 0700 on demand)
let legacyPeerCache = NSHomeDirectory() + "/.anc-peer"  // old home-dotfile cache location: deleted as soon as it is read
let timeout: TimeInterval = 25  // ponytail: cold start (buds waking from case) can be slow; leave headroom over the ~5s stale-cache fallback plus a ~13s cold scan
let minRSSI = -70               // ponytail: proximity floor (dBm) to avoid a stranger's buds; tune per environment
let pickWindow: TimeInterval = 1.5  // collect advertisers this long before choosing, so the nearest can win
let sampleMaxAge: TimeInterval = 5  // ponytail: a sample older than this is a stranger who already left, not a device advertising now — tune per environment
let statusGrace: TimeInterval = 8   // a service whose callbacks never arrive must not stall the whole status read past this

// Cold-scan device selection (pure, so it's unit-testable): only a device above the proximity floor
// qualifies — even a lone one, which may be a stranger's — and the strongest wins (your own buds are closest).
func chooseCandidate(_ cs: [(id: UUID, rssi: Int)], floor: Int) -> UUID? {
    cs.filter { $0.rssi >= floor }.max(by: { $0.rssi < $1.rssi })?.id
}

final class ANC: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    let want: UInt8?; var c: CBCentralManager!; var dev: CBPeripheral?; var scanning = false; var cachePath = false; var done = false; var started = false; var resetSeen = false; var statusEpoch = 0
    var candidates: [UUID: (p: CBPeripheral, rssi: Int, at: Date)] = [:]  // cold-scan advertisers, latest sample per device
    var expected = 0; var received = 0; var mode: UInt8?; var bat: [CBUUID: UInt8] = [:]  // status reads
    init(want: UInt8?) { self.want = want; super.init(); c = CBCentralManager(delegate: self, queue: nil) }
    func die(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(1) }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        switch c.state {
        case .poweredOff:    die("Bluetooth is off")
        case .unauthorized:  die("Bluetooth permission denied — grant access in System Settings > Privacy & Security > Bluetooth")
        case .unsupported:   die("Bluetooth LE not supported on this Mac")
        case .resetting:     resetSeen = true; return  // a reset drops in-flight connects/scans — restart from the next poweredOn
        case .unknown:       return  // transient — wait for the next state update (the timeout guards us)
        case .poweredOn:
            // Act once — but a reset re-arms: ignoring the redelivered poweredOn would stall to the timeout.
            let first = !started
            guard first || resetSeen else { return }
            resetSeen = false; started = true
            if !first {  // post-reset: drop the state the reset killed, then start over
                statusEpoch += 1  // disarm any status watchdog and reconnect check armed before the reset
                dev = nil; scanning = false; cachePath = false
                expected = 0; received = 0; mode = nil; bat = [:]; candidates = [:]
            }
        @unknown default: return
        }
        beginConnection()
    }

    // Cached UUID from a file, or nil when absent/torn/invalid.
    func cachedPeer(_ path: String) -> UUID? {
        guard let s = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        return UUID(uuidString: s.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // Fast path: reconnect the last-known device directly, no ad-wait. Connect to an
    // already-active bud returns near-instantly; scan is only the cold/stale fallback.
    func beginConnection() {
        var id = cachedPeer(peerCache)
        if id == nil, let legacyId = cachedPeer(legacyPeerCache) {
            // Migration: the legacy dotfile is deleted on read — the UUID is worthless after one read,
            // and gating deletion on the connect would orphan the file once saveCache writes the new path.
            id = legacyId
            try? FileManager.default.removeItem(atPath: legacyPeerCache)
        }
        if let id = id, let p = c.retrievePeripherals(withIdentifiers: [id]).first {
            cachePath = true; dev = p; p.delegate = self; c.connect(p)
            let epoch = statusEpoch
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.connectWatchdog(p, epoch: epoch, attempt: 1) }
        } else { scan() }
    }
    func scan() {
        // `scanning` is cleared only on a BT reset-restart, deliberately: cache→scan falls back at most
        // once per run, so a second rescanOrDie on the scan path hits this guard and dies instead of
        // scanning again. Don't "fix" the missing reset without that semantics in mind.
        guard !scanning else { return }; scanning = true
        c.scanForPeripherals(withServices: nil)
        let epoch = statusEpoch  // epoch-scope the pick loop: a reset mid-scan disarms it (see pickNearest)
        DispatchQueue.main.asyncAfter(deadline: .now() + pickWindow) { self.pickNearest(epoch: epoch) }
    }
    // Live samples only: an entry whose ad is older than sampleMaxAge belongs to a device that has
    // already left — it must not outrank the user's buds advertising right now.
    func liveCandidates() -> [(id: UUID, rssi: Int)] {
        candidates.filter { Date().timeIntervalSince($0.value.at) <= sampleMaxAge }.map { (id: $0.key, rssi: $0.value.rssi) }
    }

    // Choose from the advertisers collected so far; if none qualifies yet, wait and re-check (timeout caps it).
    // The epoch stops a stale loop from the pre-reset scan from racing the post-reset scan's own loop.
    func pickNearest(epoch: Int) {
        guard dev == nil, statusEpoch == epoch else { return }
        let list = liveCandidates()
        if let id = chooseCandidate(list, floor: minRSSI), let cand = candidates[id] {
            c.stopScan(); dev = cand.p; cand.p.delegate = self; c.connect(cand.p)
            let epoch = statusEpoch  // cold-path connect: a hung connect must rotate like a failed one (connectWatchdog)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.connectWatchdog(cand.p, epoch: epoch, attempt: 1) }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.pickNearest(epoch: epoch) }
        }
    }

    // A cached peripheral can be gone or be a different device with no Devialet audio service. Rather than
    // fail, drop it and fall back to a fresh scan — but only once (a real scan failing then does die).
    func rescanOrDie(_ msg: String) {
        statusEpoch += 1  // invalidate any pending status watchdog for the outgoing device
        guard cachePath, !scanning else { die(msg) }
        cachePath = false
        if let d = dev { c.cancelPeripheralConnection(d) }
        dev = nil; expected = 0; received = 0; mode = nil; bat = [:]; candidates = [:]
        scan()
    }

    // Connect watchdog, both origins. A connect attempt to an absent device never fails on macOS — it
    // just stays .connecting — so a pending connect can't be told apart from a slow-but-working one
    // (cold buds take a few seconds). Give it one short extra window, then act per path: cache → cancel
    // and rescan (stale cache); cold scan → rotate, since a connect that never completes is a connect
    // that failed (tryNext's fallthrough dies or rescans once when no candidate remains). Worst case
    // (~5s + cold scan or rotation) stays inside the overall timeout. The epoch disarms checks armed
    // before a device swap or a reset-restart, which would otherwise fire against the new attempt to
    // the same peripheral object.
    func connectWatchdog(_ p: CBPeripheral, epoch: Int, attempt: Int) {
        guard statusEpoch == epoch, dev === p, p.state != .connected else { return }
        if p.state == .connecting, attempt == 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.connectWatchdog(p, epoch: epoch, attempt: 2) }
            return
        }
        if cachePath { rescanOrDie("timed out reconnecting to the cached device") }
        else { tryNext(after: p, "timed out connecting to the device") }
    }

    // The chosen advertiser turned out to be unusable (connect failed, service discovery errored, or no
    // audio/ANC service on it — any Devialet device carries company id 0x0258): drop it and try the
    // next-strongest candidate. With none left, fall back to the old path (fresh scan on the cached path,
    // die on the scan path).
    func tryNext(after bad: CBPeripheral, _ msg: String) {
        statusEpoch += 1  // invalidate any pending status watchdog for the outgoing device
        candidates[bad.identifier] = nil
        if dev === bad { c.cancelPeripheralConnection(bad) }
        dev = nil; expected = 0; received = 0; mode = nil; bat = [:]
        let list = liveCandidates()
        guard let id = chooseCandidate(list, floor: minRSSI), let cand = candidates[id] else { return rescanOrDie(msg) }
        dev = cand.p; cand.p.delegate = self; c.connect(cand.p)
        let epoch = statusEpoch  // the rotation's connect gets its own watchdog window
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.connectWatchdog(cand.p, epoch: epoch, attempt: 1) }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData ad: [String: Any], rssi: NSNumber) {
        // Devialet company id 0x0258 in manufacturer data; the buds don't advertise a name or service UUID.
        guard dev == nil, let m = ad[CBAdvertisementDataManufacturerDataKey] as? Data, m.count >= 2, m[0] == 0x58, m[1] == 0x02 else { return }
        let r = rssi.intValue
        guard r != 127 else { return }  // 127 = RSSI unavailable
        candidates[p.identifier] = (p, r, Date())  // stamped on arrival — "nearest wins" should reflect right now, not a peak from earlier in the scan (or a stranger who left)
    }
    // Remember the device only once it has proven to be a Gemini (ANC write/read succeeded), never on bare connect.
    func saveCache(_ p: CBPeripheral) {
        // Create the dir 0700 and the file already at 0600 with its contents in one step — no window
        // where the peripheral UUID is world-readable. A torn write only yields an invalid UUID, which
        // beginConnection rejects and falls back to a scan, so no atomic temp-file dance is needed. The
        // chmods repair a pre-existing cache the old write-then-chmod code left world-readable; all
        // steps are best-effort (if they fail, the file still has correct contents).
        let dir = (peerCache as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = FileManager.default.createFile(atPath: peerCache, contents: Data(p.identifier.uuidString.utf8), attributes: [.posixPermissions: 0o600])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: peerCache)
    }
    // Straggler guard: a callback whose peripheral is no longer the current device (swapped out by
    // cache fallback, tryNext, or a reset-restart) must not touch the new attempt's state.
    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        guard !done, p === dev else { return }  // no service discovery for a device that isn't current
        p.discoverServices(want != nil ? [svc] : [svc] + batSvcs.map { $0.uuid })
    }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard !done, p === dev else { return }  // a stale fail from a dropped device must not trigger tryNext against the current one
        let msg = "connect failed: \(error.map { "\($0)" } ?? "")"
        if cachePath { rescanOrDie(msg) } else { tryNext(after: p, msg) }  // stale cache → fresh scan; cold scan → next candidate
    }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard !done, p === dev else { return }  // our own teardown (post-success, or a dropped cached device), ignore
        rescanOrDie("disconnected: \(error.map { "\($0)" } ?? "")")
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices e: Error?) {
        guard !done, p === dev else { return }  // stale discovery/error must not rescan or steer the current device's discovery
        if let e = e { return tryNext(after: p, "service discovery failed: \(e)") }  // a wrong device that errors during discovery rotates like one without the service
        if want != nil {  // write path: just the ANC characteristic
            guard let s = p.services?.first(where: { $0.uuid == svc }) else { return tryNext(after: p, "audio service not found") }
            return p.discoverCharacteristics([chr], for: s)
        }
        // status path: ANC mode + one battery read per present service. expected fixed up front so a
        // fast first read can't make us print before the rest arrive.
        let found = p.services ?? []
        // A battery-only device (e.g. the case) can't answer a status — it has no ANC service; move on.
        guard found.contains(where: { $0.uuid == svc }) else { return tryNext(after: p, "audio service not found") }
        expected = found.filter { s in s.uuid == svc || batSvcs.contains { $0.uuid == s.uuid } }.count
        for s in found {
            if s.uuid == svc { p.discoverCharacteristics([chr], for: s) }
            else if batSvcs.contains(where: { $0.uuid == s.uuid }) { p.discoverCharacteristics([batChr], for: s) }
        }
        // One silent service (neither an error nor any callback) must not stall the read to the timeout:
        // after a grace period, finish with whatever has landed. Scoped to this device and this read —
        // swapping devices bumps statusEpoch and disarms the timer.
        statusEpoch += 1; let epoch = statusEpoch; let watcher = p
        DispatchQueue.main.asyncAfter(deadline: .now() + statusGrace) {
            guard self.statusEpoch == epoch, self.dev === watcher, !self.done else { return }
            if self.received < self.expected {  // slots genuinely missing — say so (matches no humanError bucket, and exit-0 runs ignore stderr anyway)
                FileHandle.standardError.write("status: incomplete after grace period\n".data(using: .utf8)!)
            }
            self.received = max(self.received, self.expected)
            self.finish()
        }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard !done, p === dev else { return }  // stale callback must not read/write under the current attempt
        if want != nil {  // write path
            guard let ch = s.characteristics?.first else { return tryNext(after: p, "anc characteristic not found") }
            return p.writeValue(Data([want!]), for: ch, type: .withResponse)
        }
        // status path: a missing/errored characteristic counts as a completed (empty) slot so one bad
        // service can't wedge the whole read to the timeout.
        guard let ch = s.characteristics?.first else { received += 1; return finish() }
        p.readValue(for: ch)
    }
    func peripheral(_ p: CBPeripheral, didWriteValueFor ch: CBCharacteristic, error: Error?) {
        guard !done, p === dev else { return }  // a late write-error from a stale device must not die() a healthy retry
        // .withResponse: a successful callback means the GATT write landed; now confirm the buds
        // actually switched by reading the value back (see didUpdateValueFor / readbackCheck).
        if let e = error { die("write failed: \(e)") }
        let epoch = statusEpoch
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.readbackCheck(p, epoch: epoch) }
        p.readValue(for: ch)
    }
    // Read-back watchdog: a write the buds never answer for is GATT-confirmed only — some firmware may
    // not support reading the characteristic, and a failed read-back must not break mode-setting.
    func readbackCheck(_ p: CBPeripheral, epoch: Int) {
        guard statusEpoch == epoch, dev === p, !done else { return }
        confirmWrite(p, verified: false)
    }
    // Write-path success: remember the device, report the mode, tear down. The unverified warning goes
    // to stderr only — the menu bar ignores stderr on exit 0, and no humanError bucket matches it.
    func confirmWrite(_ p: CBPeripheral, verified: Bool) {
        if !verified { FileHandle.standardError.write("write confirmed by GATT only; buds did not report back\n".data(using: .utf8)!) }
        done = true; saveCache(p); print(names[Int(want!)]); c.cancelPeripheralConnection(p); exit(0)
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard !done, p === dev else { return }  // stale reads must not corrupt mode/bat/received of the current attempt
        if want != nil, ch.uuid == chr {  // write-path read-back — never touches status accounting or finish()
            if error == nil, let v = ch.value?.first {
                if v == want { confirmWrite(p, verified: true) }
                else { die("write failed: buds report mode \(v) after setting \(want!)") }  // "write failed" prefix keeps the menu-bar mapping
            } else { confirmWrite(p, verified: false) }  // read error or empty value: GATT-confirmed only
            return
        }
        if error == nil, let v = ch.value?.first {  // status path only; a failed read just leaves that slot out
            if ch.uuid == chr { mode = v } else if let u = ch.service?.uuid { bat[u] = v }
        }
        received += 1; finish()
    }
    func finish() {
        guard received >= expected else { return }
        done = true
        if mode != nil, let d = dev { saveCache(d) }
        print(mode.map { $0 < 3 ? names[Int($0)] : "unknown mode \($0)" } ?? "unknown")
        for b in batSvcs { if let lvl = bat[b.uuid] { print("\(b.label.padding(toLength: 6, withPad: " ", startingAt: 0))\(lvl)%") } }
        if let d = dev { c.cancelPeripheralConnection(d) }
        if mode == nil {  // a status without its mode is a failure, not a silent success; partial lines stay on stdout
            FileHandle.standardError.write("could not read anc mode\n".data(using: .utf8)!)
            exit(1)
        }
        exit(0)
    }
}

let arg = CommandLine.arguments.dropFirst().first ?? ""
if arg == "selftest" {  // precondition, not assert: assert is compiled out under -O
    precondition(modes["on"] == 0 && modes["off"] == 1 && modes["transparency"] == 2 && names.count == 3 && batSvcs.count == 3)
    let a = UUID(), b = UUID()
    precondition(chooseCandidate([(a, -90)], floor: -70) == nil)            // lone but weak → could be a stranger's, rejected
    precondition(chooseCandidate([(a, -60)], floor: -70) == a)              // lone and near → accepted
    precondition(chooseCandidate([(a, -50), (b, -80)], floor: -70) == a)    // ambiguous → strongest above the floor
    precondition(chooseCandidate([(a, -80), (b, -85)], floor: -70) == nil)  // all too far → none
    precondition(chooseCandidate([], floor: -70) == nil)
    print("ok"); exit(0)
}
guard arg == "status" || modes[arg] != nil else { print("usage: anc on|off|transparency|status"); exit(2) }
let anc = ANC(want: modes[arg])
RunLoop.main.run(until: Date().addingTimeInterval(timeout))
anc.die("timed out (earbuds not found or not responding)")
