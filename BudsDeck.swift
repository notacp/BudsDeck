// BudsDeck — menu bar control for OnePlus / OPPO earbuds that speak the
// HeyMelody ("enco link") protocol over Bluetooth Classic RFCOMM.
//
// Frame:  AA <len varint> 00 00 <cmd u16le> <seq u8> <paylen u16le> <payload>
// Reply:  same cmd with bit 15 set; payload[0] is a status byte (00 = ok).
// Verified on OnePlus Buds 3 (2026-10-31): battery 0x0106, noise mode get 0x010C / set 0x0404.
import AppKit
import SwiftUI
import IOBluetooth
import CoreBluetooth
import ServiceManagement
import CoreAudio
import IOKit

// MARK: - Noise modes (bit index in the 0x0404 / 0x010C bitmap)

let modeOff = 3
/// Bit 8 is Transparency in HeyMelody's model list for every model. Buds 3 also reports bit 9
/// after the on-bud gesture, and 9 sounds the same by ear (tested 2026-11-01); on OPPO Enco
/// X2/X3, 9 is "vocal" transparency. Send 8; read 9 back as Transparency.
let modeTransparency = 8

/// Noise-cancelling levels. Naming: one automatic mode called "Adaptive" (Apple / Samsung /
/// Nothing; OnePlus says "Smart Scene") plus OnePlus's Max / Moderate / Mild ladder.
/// Bit order matches a hands-on Buds 4 / Buds Pro 3 implementation (0x10 High, 0x20 Moderate,
/// 0x40 Low, 0x80 Auto) and our own data: Smart's auto-pick (0x010C type 4) reported bits 5
/// and 6, i.e. strengths, never 7.
let ancVariants: [(bit: Int, label: String)] = [
    (7, "Adaptive"),
    (4, "Max"),
    (5, "Moderate"),
    (6, "Mild"),
]

// MARK: - Protocol

enum Cmd: UInt16 {
    case battery = 0x0106, noiseGet = 0x010C, noiseSet = 0x0404
    case eqGet = 0x010F, eqListGet = 0x0122, eqPresetSet = 0x0406, eqCustomSet = 0x0418
    case wearGet = 0x0109, notify = 0x0204, productGet = 0x0103
}

/// Per-bud status pairs `(idx, flags)…` (idx 1 = L, 2 = R, 3 = case) → in-ear map.
/// In each flags byte, 0x02 set = in an ear (0x01 clear = in the case).
func parseWear(_ pairs: ArraySlice<UInt8>) -> [String: Bool] {
    var out: [String: Bool] = [:], i = pairs.startIndex
    while i + 1 < pairs.endIndex {
        if let n = [1: "L", 2: "R"][Int(pairs[i])] { out[n] = pairs[i + 1] & 0x02 != 0 }
        i += 2
    }
    return out
}

let notWornMessage = "Put an earbud in to change noise control"

/// Sound Master presets. IDs verified on Buds 3 (set + read back); names are OnePlus's,
/// matching the IDs the Buds Pro 3 uses (Balanced 0, Bold 1, Serenade 2, Bass 3).
let eqPresets: [(id: Int, name: String)] = [(0, "Balanced"), (1, "Bold"), (2, "Serenade"), (3, "Bass")]
let eqBands = [62, 250, 1000, 4000, 8000, 16000]

/// A user EQ slot as the buds report it (0x8122).
struct CustomEQ { var id: Int; var name: String; var min: Int; var max: Int; var db: [Int] }

/// 0x8122 payload: [status][count] then per slot
/// [selected][min s8][max s8][id][nameLen][name][n][(freq u16le, dB s8) × n].
func parseEQList(_ p: [UInt8]) -> [CustomEQ] {
    guard p.count >= 2, p[0] == 0 else { return [] }
    var out: [CustomEQ] = [], i = 2
    for _ in 0..<Int(p[1]) {
        guard i + 5 <= p.count else { break }
        let mn = Int(Int8(bitPattern: p[i + 1])), mx = Int(Int8(bitPattern: p[i + 2])), id = Int(p[i + 3])
        let nl = Int(p[i + 4]); i += 5
        guard i + nl < p.count else { break }
        let name = String(decoding: p[i..<(i + nl)], as: UTF8.self); i += nl
        let n = Int(p[i]); i += 1
        guard i + n * 3 <= p.count else { break }
        let db = (0..<n).map { Int(Int8(bitPattern: p[i + $0 * 3 + 2])) }; i += n * 3
        out.append(CustomEQ(id: id, name: name, min: mn, max: mx, db: db))
    }
    return out
}

/// 0x0418 payload. op: 1 create (id 0 = new slot), 2 save + select, 3 delete.
func customEQPayload(op: UInt8, id: Int, name: String, db: [Int], min: Int = -6, max: Int = 6) -> [UInt8] {
    let nb = Array(name.utf8)
    var p: [UInt8] = [op, UInt8(bitPattern: Int8(min)), UInt8(bitPattern: Int8(max)), UInt8(id), UInt8(nb.count)] + nb
    p.append(UInt8(eqBands.count))
    for (f, d) in zip(eqBands, db) {
        p += [UInt8(f & 0xFF), UInt8(f >> 8), UInt8(bitPattern: Int8(Swift.min(Swift.max(d, min), max)))]
    }
    return p
}

func varint(_ v: Int) -> [UInt8] {
    var v = v, out: [UInt8] = []
    repeat { var b = UInt8(v & 0x7F); v >>= 7; if v > 0 { b |= 0x80 }; out.append(b) } while v > 0
    return out
}

func frame(_ cmd: UInt16, seq: UInt8, _ payload: [UInt8] = []) -> [UInt8] {
    let inner = [UInt8(cmd & 0xFF), UInt8(cmd >> 8), seq,
                 UInt8(payload.count & 0xFF), UInt8(payload.count >> 8)] + payload
    return [0xAA] + varint(2 + inner.count) + [0x00, 0x00] + inner
}

/// Pull whole frames out of `buf`, leaving any partial tail in place.
func takeFrames(_ buf: inout [UInt8]) -> [(cmd: UInt16, seq: UInt8, payload: [UInt8])] {
    var out: [(UInt16, UInt8, [UInt8])] = [], i = 0
    while i < buf.count {
        guard buf[i] == 0xAA else { i += 1; continue }
        var p = i + 1, shift = 0, done = false
        while p < buf.count { let b = buf[p]; shift += 7; p += 1; if b & 0x80 == 0 { done = true; break } }
        guard done, p + 7 <= buf.count else { break }
        guard buf[p] == 0, buf[p + 1] == 0 else { i += 1; continue }
        let cmd = UInt16(buf[p + 2]) | UInt16(buf[p + 3]) << 8
        let len = Int(buf[p + 5]) | Int(buf[p + 6]) << 8
        let end = p + 7 + len
        guard end <= buf.count else { break }
        out.append((cmd, buf[p + 4], Array(buf[(p + 7)..<end])))
        i = end
    }
    buf.removeFirst(min(i, buf.count))
    return out
}

/// Answers to requests the buds send on connect, as HeyMelody gives them (QuickBuds docs, section 11).
/// Nord Buds 3 Pro asks for the time (0x0500) and resets the link 3–5 s after every connect when
/// nobody answers (QuickBuds issue #2, packet capture); BudsDeck answered nothing before 0.4.0.
/// Buds 3 never asks (tested 2026-12-11), which is why it was unaffected.
func replyPayload(to cmd: UInt16, now: Date = Date()) -> [UInt8]? {
    switch cmd {
    case 0x0500:   // time: status, Unix seconds u32 LE
        let t = UInt32(truncatingIfNeeded: Int(now.timeIntervalSince1970))
        return [0, UInt8(t & 0xFF), UInt8(t >> 8 & 0xFF), UInt8(t >> 16 & 0xFF), UInt8(t >> 24)]
    case 0x050C: return [0, 1, 0]   // foreground app on the buds' list: no
    case 0x051C: return [0, 0, 0]   // app capabilities: fast discovery off
    case 0x051D: return [1]         // phone spatial mode: none
    default: return nil
    }
}

func bitmap(_ bit: Int) -> [UInt8] { let v = 1 << bit; return [UInt8(v & 0xFF), UInt8(v >> 8)] }

// MARK: - Link to the buds

/// The same control protocol over GATT, on the classic connection macOS already has open.
/// Fallback for buds whose RFCOMM channel never answers: the buds take a single RFCOMM control
/// connection (a phone app may hold it), while GATT answered in 0.1 s on Buds 3 even with
/// BudsDeck holding RFCOMM (tested 2026-12-11). Frames are identical: commands go to `0100079A`,
/// replies and pushes arrive on `0200079A`.
final class GATTLink: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let service = CBUUID(string: "0000079A-D102-11E1-9B23-00025B00A5A5")
    static let writeID = CBUUID(string: "0100079A-D102-11E1-9B23-00025B00A5A5")
    static let notifyID = CBUUID(string: "0200079A-D102-11E1-9B23-00025B00A5A5")
    var onData: ([UInt8]) -> Void = { _ in }
    /// Once per open: true when ready to write, false when it failed or closed.
    var onState: (Bool) -> Void = { _ in }
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var writer: CBCharacteristic?
    private var pending: [Data] = []
    private var name: String?
    /// Why the last open failed, for diagnostics ("no_service", "ambiguous", "error").
    private(set) var failure: String?
    var isOpen: Bool { writer != nil && peripheral?.state == .connected }

    func open(named: String) {
        close(); name = named; failure = nil
        if let central, central.state == .poweredOn { attach(central) }
        else if central == nil { central = CBCentralManager(delegate: self, queue: .main) }
    }

    func write(_ frame: [UInt8]) { pending.append(Data(frame)); flush() }

    /// Drops this app's GATT link only; the audio connection stays up. Never calls onState.
    func close() {
        if let peripheral { peripheral.delegate = nil; central?.cancelPeripheralConnection(peripheral) }
        peripheral = nil; writer = nil; pending.removeAll(); name = nil
    }

    private func fail(_ why: String) {
        guard name != nil else { return }
        failure = why; close(); onState(false)
    }

    private func attach(_ central: CBCentralManager) {
        // CoreBluetooth hides the address, so only an unambiguous name match is safe.
        let found = central.retrieveConnectedPeripherals(withServices: [Self.service]).filter { $0.name == name }
        guard found.count == 1, let p = found.first else { return fail(found.isEmpty ? "no_service" : "ambiguous") }
        peripheral = p; p.delegate = self
        central.connect(p)
    }

    private func flush() {
        guard let peripheral, let writer else { return }
        while !pending.isEmpty, peripheral.canSendWriteWithoutResponse {
            peripheral.writeValue(pending.removeFirst(), for: writer, type: .withoutResponse)
        }
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        guard name != nil, peripheral == nil else { return }
        if c.state == .poweredOn { attach(c) } else if c.state != .unknown && c.state != .resetting { fail("error") }
    }
    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) { p.discoverServices([Self.service]) }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) { fail("error") }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard p === peripheral else { return }
        fail("closed")
    }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first(where: { $0.uuid == Self.service }) else { return fail("no_service") }
        p.discoverCharacteristics([Self.writeID, Self.notifyID], for: s)
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        let chars = s.characteristics ?? []
        guard let w = chars.first(where: { $0.uuid == Self.writeID }),
              let n = chars.first(where: { $0.uuid == Self.notifyID }) else { return fail("no_service") }
        writer = w
        p.setNotifyValue(true, for: n)
    }
    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard c.uuid == Self.notifyID else { return }
        if error != nil || !c.isNotifying { return fail("error") }
        onState(true); flush()
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        if let v = c.value { onData([UInt8](v)) }
    }
    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) { flush() }
}

final class BudsLink: NSObject, IOBluetoothRFCOMMChannelDelegate {
    static let serviceUUID: IOBluetoothSDPUUID = {
        let hex = "0000079ad10211e19b2300025b00a5a5"
        let bytes = stride(from: 0, to: 32, by: 2).map { i -> UInt8 in
            let s = hex.index(hex.startIndex, offsetBy: i)
            return UInt8(hex[s..<hex.index(s, offsetBy: 2)], radix: 16)!
        }
        return IOBluetoothSDPUUID(bytes: bytes, length: 16)
    }()

    var device: IOBluetoothDevice?
    var channel: IOBluetoothRFCOMMChannel?
    var opening = false          // one open at a time; extra opens never complete and leak
    var ready = false            // false until the buds' on-open burst has passed
    /// Injectable for tests; default finds a connected HeyMelody device.
    var deviceProvider: () -> IOBluetoothDevice? = BudsLink.findConnected
    var seq: UInt8 = 0
    var rx: [UInt8] = []
    var queue: [[UInt8]] = []

    var battery: [String: (level: Int, charging: Bool)] = [:]
    var mode: Int?               // current bit index
    var eq: Int?                 // current EQ id (preset 0–3, or a custom slot id)
    var customEQs: [CustomEQ] = []
    /// Model code the buds report (0x8103), e.g. "063C14" on OnePlus Buds 3. Same for every
    /// unit of a model, so it identifies unknown models without anything personal.
    var productID: String?
    /// Reports why connecting failed (permission, no device, timeout) with diagnostic fields.
    var onFailure: (_ reason: String, _ extra: [String: Any]) -> Void = { _, _ in }
    let gatt = GATTLink()
    /// True while the control link runs over GATT instead of RFCOMM.
    private(set) var viaGATT = false
    /// Forces one transport ("rfcomm" / "gatt"); for `--probe`.
    var forcedTransport: String?
    /// The buds only report the case while docked / lid recently open, so keep the last reading.
    var store = UserDefaults.standard
    /// Keyed per device so a second pair of buds never shows the first pair's case.
    private var caseKey: String { "case-" + (device?.addressString ?? "") }
    /// Per device: the last model code read (diagnostics when a later connect fails) and
    /// "gatt" once RFCOMM timed out but GATT worked, so reconnects skip the 10 s wait.
    private var pidKey: String { "pid-" + (device?.addressString ?? "") }
    private var transportKey: String { "transport-" + (device?.addressString ?? "") }
    var lastCase: (level: Int, charging: Bool, at: Date)? {
        guard let d = store.dictionary(forKey: caseKey), let at = d["at"] as? Date,
              let level = d["level"] as? Int else { return nil }
        return (level, d["charging"] as? Bool ?? false, at)
    }
    var lastError: String?       // connection problems
    var noiseNotice: String?     // why the last noise-mode change didn't happen
    var inEar: [String: Bool] = [:]
    /// nil until the buds have reported wear status. The buds run noise control with one
    /// bud in, so only "no bud in" blocks a mode change.
    var anyWorn: Bool? { inEar.isEmpty ? nil : inEar.values.contains(true) }

    /// The custom EQ slot that is actually selected (falls back to the first one).
    var selectedCustom: CustomEQ? { customEQs.first { $0.id == eq } ?? customEQs.first }
    var onChange: () -> Void = {}

    /// Any paired device (connected or not) that advertises the HeyMelody service.
    static func hasPairedCompatible() -> Bool {
        ((IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []).contains { d in
            ((d.services as? [IOBluetoothSDPServiceRecord]) ?? []).contains { $0.matchesUUIDArray([serviceUUID]) }
        }
    }

    /// First paired + connected device that advertises the HeyMelody service.
    static func findConnected() -> IOBluetoothDevice? {
        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        return paired.first { d in
            d.isConnected() && ((d.services as? [IOBluetoothSDPServiceRecord]) ?? [])
                .contains { $0.matchesUUIDArray([BudsLink.serviceUUID]) }
        }
    }

    /// Forget everything about the last connection so the panel never shows stale data.
    func resetState() {
        device = nil; channel = nil; opening = false; ready = false
        gatt.close(); viaGATT = false
        queue.removeAll(); rx.removeAll()
        battery = [:]; mode = nil; eq = nil; customEQs = []; inEar = [:]; noiseNotice = nil; productID = nil
    }

    func ensureOpen() {
        if channel?.isOpen() == true || gatt.isOpen || opening { return }
        ready = false
        guard let dev = deviceProvider() else {
            resetState(); lastError = nil; onChange()  // the header already says "No buds connected"
            // Not a failure if compatible buds are paired but just not connected right now.
            if !BudsLink.hasPairedCompatible() { onFailure("no_compatible_device", [:]) }
            return
        }
        device = dev
        if (forcedTransport ?? store.string(forKey: transportKey)) == "gatt" { return openGATT(afterTimeout: false) }
        let rec = (dev.services as? [IOBluetoothSDPServiceRecord])?
            .first { $0.matchesUUIDArray([BudsLink.serviceUUID]) }
        var chID: BluetoothRFCOMMChannelID = 0
        guard rec?.getRFCOMMChannelID(&chID) == kIOReturnSuccess else {
            lastError = "No control channel"; onChange(); onFailure("no_control_channel", [:]); return
        }
        var ch: IOBluetoothRFCOMMChannel?
        let r = dev.openRFCOMMChannelAsync(&ch, withChannelID: chID, delegate: self)
        guard r == kIOReturnSuccess, let ch else {
            lastError = "Couldn't reach the earbuds"; channel = nil; queue.removeAll(); onChange()
            onFailure("open_failed", [:]); return
        }
        channel = ch; opening = true
        // If the open never completes, give up so the next refresh can retry.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.opening, self.channel === ch else { return }
            ch.close(); self.channel = nil; self.opening = false
            if self.forcedTransport == "rfcomm" { self.queue.removeAll(); self.lastError = "Couldn't reach the earbuds"; self.onChange(); return }
            self.openGATT(afterTimeout: true)   // queued commands wait for whichever link opens
        }
    }

    /// Opens the GATT link. After an RFCOMM timeout, reports the timeout once GATT has an answer.
    private func openGATT(afterTimeout: Bool) {
        guard let name = device?.name else { return }
        opening = true
        let ever = store.string(forKey: pidKey)
        func report(_ gattResult: String) {
            guard afterTimeout else { return }
            var extra: [String: Any] = ["gatt": gattResult, "ever_connected": ever != nil]
            if let ever { extra["product_id"] = ever }
            onFailure("timeout", extra)
        }
        gatt.onData = { [weak self] bytes in self?.receive(bytes) }
        gatt.onState = { [weak self] ok in
            guard let self else { return }
            opening = false
            if ok {
                viaGATT = true; lastError = nil
                if afterTimeout { store.set("gatt", forKey: transportKey) }
                report("ok")
                // Same on-open burst as RFCOMM: give it a second before sending.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    guard let self, viaGATT else { return }
                    ready = true; flush()
                }
            } else {
                let why = gatt.failure ?? "error"
                // GATT was preferred but failed: retry RFCOMM next time. Not on "closed" (buds in the case).
                if why != "closed" && !afterTimeout { store.removeObject(forKey: transportKey) }
                viaGATT = false; ready = false
                if why == "closed" { resetState() } else { lastError = "Couldn't reach the earbuds"; queue.removeAll() }
                report(why)
                if !afterTimeout && why != "closed" { onFailure("gatt_failed", ["gatt": why]) }
            }
            onChange()
        }
        gatt.open(named: name)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, opening, !gatt.isOpen else { return }
            gatt.close(); opening = false; queue.removeAll()
            store.removeObject(forKey: transportKey)
            lastError = "Couldn't reach the earbuds"; onChange()
            report("timeout")
            if !afterTimeout { onFailure("gatt_failed", ["gatt": "timeout"]) }
        }
    }

    func send(_ cmd: Cmd, _ payload: [UInt8] = []) {
        ensureOpen()
        // No connection and none in progress: drop it. Queueing would replay stale
        // commands (including settings changes) whenever the buds reconnect.
        guard channel != nil || opening || gatt.isOpen else { return }   // GATT has no channel object
        seq = seq &+ 1; if seq == 0 { seq = 1 }
        queue.append(frame(cmd.rawValue, seq: seq, payload))
        flush()
    }

    /// light: just what changes often (battery, wear, mode); used while the panel is open.
    func refresh(light: Bool = false) {
        send(.battery); send(.wearGet); send(.noiseGet, [0x01, 0x01])
        if !light { send(.eqGet); send(.eqListGet); if productID == nil { send(.productGet) } }
    }

    func setPreset(_ id: Int) { send(.eqPresetSet, [UInt8(id)]); send(.eqGet) }

    /// Save gains into the first custom slot and select it (op 2); create one if none exists.
    func setCustom(_ db: [Int]) {
        if let slot = selectedCustom {
            send(.eqCustomSet, customEQPayload(op: 2, id: slot.id, name: slot.name, db: db, min: slot.min, max: slot.max))
        } else {
            send(.eqCustomSet, customEQPayload(op: 1, id: 0, name: "Custom", db: db))
        }
        send(.eqGet); send(.eqListGet)
    }

    func setMode(_ bit: Int) {
        // The firmware rejects mode changes with no bud worn; don't send a doomed command.
        // With one bud in, send it and let the firmware decide (0x0E → notice).
        if anyWorn == false { noiseNotice = notWornMessage; onChange(); return }
        send(.noiseSet, [0x01, 0x01] + bitmap(bit))
        send(.noiseGet, [0x01, 0x01])
    }

    private func flush() {
        guard ready else { return }
        if viaGATT {
            guard gatt.isOpen else { return }
            while !queue.isEmpty { gatt.write(queue.removeFirst()) }
            return
        }
        guard let ch = channel, ch.isOpen() else { return }
        while !queue.isEmpty {
            var f = queue.removeFirst()
            _ = ch.writeSync(&f, length: UInt16(f.count))
        }
    }

    private func writeNow(_ f: [UInt8]) {
        if viaGATT { gatt.write(f) } else if let ch = channel, ch.isOpen() { var f = f; _ = ch.writeSync(&f, length: UInt16(f.count)) }
    }

    private func receive(_ bytes: [UInt8]) {
        rx += bytes
        for f in takeFrames(&rx) {
            // Answer at once, before the post-open delay: the buds ask within ~0.4 s of connecting.
            if let r = replyPayload(to: f.cmd) { writeNow(frame(f.cmd | 0x8000, seq: f.seq, r)) }
            handle(f.cmd, f.payload)
        }
        onChange()
    }

    // MARK: IOBluetoothRFCOMMChannelDelegate

    func rfcommChannelOpenComplete(_ ch: IOBluetoothRFCOMMChannel!, status: IOReturn) {
        guard ch === channel else { return }   // a superseded/timed-out attempt
        opening = false
        guard status == kIOReturnSuccess else {
            lastError = "Couldn't reach the earbuds"; channel = nil; queue.removeAll(); onChange()
            onFailure("open_failed", [:]); return
        }
        lastError = nil
        // The buds push a host-list notification right after open and drop
        // commands sent during that burst; give it a second.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.channel === ch else { return }
            self.ready = true; self.flush()
        }
    }

    func rfcommChannelClosed(_ ch: IOBluetoothRFCOMMChannel!) {
        guard ch === channel else { return }
        resetState(); onChange()   // e.g. buds went into the case; next refresh reconnects
    }

    func rfcommChannelData(_ ch: IOBluetoothRFCOMMChannel!, data ptr: UnsafeMutableRawPointer!, length: Int) {
        receive(Array(UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: UInt8.self), count: length)))
    }

    private func handle(_ cmd: UInt16, _ p: [UInt8]) {
        switch cmd {
        case Cmd.battery.rawValue | 0x8000 where p.count >= 2 && p[0] == 0:
            let names = [1: "L", 2: "R", 3: "Case"]
            battery = [:]   // drop entries the buds no longer report (e.g. the case)
            var i = 2
            while i + 1 < p.count, i < 2 + Int(p[1]) * 2 {
                if let n = names[Int(p[i])], p[i + 1] != 0xFF { battery[n] = (Int(p[i + 1] & 0x7F), p[i + 1] & 0x80 != 0) }
                i += 2
            }
            if let c = battery["Case"] {
                store.set(["level": c.level, "charging": c.charging, "at": Date()], forKey: caseKey)
            }
        case Cmd.noiseGet.rawValue | 0x8000 where p.count >= 4 && p[0] == 0 && p[2] == 0x01:
            let bits = p[3...].enumerated().reduce(0) { $0 | Int($1.element) << ($1.offset * 8) }
            mode = (0..<16).first { bits & (1 << $0) != 0 }.map { $0 == 9 ? modeTransparency : $0 }
        case Cmd.noiseSet.rawValue | 0x8000:
            // 0x0E = buds refuse while not worn (observed on Buds 3).
            switch p.first {
            case 0?: noiseNotice = nil
            case 0x0E?: noiseNotice = notWornMessage
            case let s?: noiseNotice = "The earbuds didn't accept that mode (code \(s))"
            case nil: break
            }
        case Cmd.wearGet.rawValue | 0x8000 where p.count >= 2 && p[0] == 0:
            applyWear(parseWear(p[2...]))
        case Cmd.notify.rawValue where p.count >= 6 && p[0] == 0x02:
            applyWear(parseWear(p[2...]))   // live wear change: [02, ?, 01, L, 02, R, …]
        case Cmd.eqGet.rawValue | 0x8000 where p.count >= 2 && p[0] == 0:
            eq = Int(p[1])
        case Cmd.productGet.rawValue | 0x8000 where p.count >= 4 && p[0] == 0:
            productID = String(format: "%02X%02X%02X", p[3], p[2], p[1])
            if device != nil { store.set(productID, forKey: pidKey) }
        case Cmd.eqListGet.rawValue | 0x8000:
            customEQs = parseEQList(p)
        default: break  // other notifications (e.g. 0x0204 host list) ignored
        }
    }

    private func applyWear(_ w: [String: Bool]) {
        guard !w.isEmpty else { return }
        inEar.merge(w) { $1 }
        if anyWorn == true, noiseNotice == notWornMessage { noiseNotice = nil }
    }
}

// MARK: - Anonymous usage ping

/// One `app_active` event per day (on days the buds connect) so the maintainer can count active installs.
/// Sent: a random install ID (not derived from anything about the user or Mac), app version,
/// macOS version, CPU architecture and the buds model name. Not sent: names, emails,
/// Bluetooth addresses, listening data. IP addresses are discarded by the analytics project.
/// Users can turn it off in the panel's settings menu.
enum Telemetry {
    static let host = "https://us.i.posthog.com"
    /// PostHog project token: write-only, safe to ship in client code. Empty = disabled.
    static let token = "phc_CgEzRxuLFuHTpnpjSeNU8u54PDffGwPX64YvPaG2Rktf"
    static var store = UserDefaults.standard

    static var enabled: Bool {
        get { !store.bool(forKey: "telemetryOff") }
        set { store.set(!newValue, forKey: "telemetryOff") }
    }

    static var installID: String {
        if let id = store.string(forKey: "installID") { return id }
        let id = UUID().uuidString
        store.set(id, forKey: "installID")
        return id
    }

    /// Known model names (HeyMelody's model list, ASCII names, plus realme). The Bluetooth name
    /// is user-editable ("Alex's OnePlus Buds 3"), so it is never sent as-is: only a canonical
    /// name from this list, or "other". The longest match wins, so "Nord Buds 4 Pro" never
    /// reports as "Nord Buds" (it did before 0.4.0).
    static let knownModels = [
        "OPPO Enco Air", "OPPO Enco Air 3i", "OPPO Enco Air Lite", "OPPO Enco Air2", "OPPO Enco Air2 Pro",
        "OPPO Enco Air2i", "OPPO Enco Air3", "OPPO Enco Air3 Pro", "OPPO Enco Air3i", "OPPO Enco Air3s",
        "OPPO Enco Air4", "OPPO Enco Air4 Pro", "OPPO Enco Air4i", "OPPO Enco Air4s", "OPPO Enco Air5",
        "OPPO Enco Air5 Pro", "OPPO Enco Air5s", "OPPO Enco Buds", "OPPO Enco Buds2", "OPPO Enco Buds2 Pro",
        "OPPO Enco Buds3", "OPPO Enco Buds3 Pro", "OPPO Enco Buds3 Pro+", "OPPO Enco Buds3s", "OPPO Enco Clip",
        "OPPO Enco Clip2", "OPPO Enco Free", "OPPO Enco Free2", "OPPO Enco Free2i", "OPPO Enco Free3",
        "OPPO Enco Free4", "OPPO Enco M31", "OPPO Enco M33", "OPPO Enco Play", "OPPO Enco R", "OPPO Enco R Pro",
        "OPPO Enco R2", "OPPO Enco R3", "OPPO Enco R3 Pro", "OPPO Enco R4", "OPPO Enco R5", "OPPO Enco W31",
        "OPPO Enco W51", "OPPO Enco X", "OPPO Enco X2", "OPPO Enco X3", "OPPO Enco X3i", "OPPO Enco X3s",
        "OPPO Enco X4", "OnePlus Buds", "OnePlus Buds 3", "OnePlus Buds 3V", "OnePlus Buds 4", "OnePlus Buds Ace",
        "OnePlus Buds Ace 2", "OnePlus Buds Ace 3", "OnePlus Buds Clip", "OnePlus Buds N", "OnePlus Buds Pro",
        "OnePlus Buds Pro 2", "OnePlus Buds Pro 2R", "OnePlus Buds Pro 3", "OnePlus Buds Pro 4", "OnePlus Buds V",
        "OnePlus Buds Z", "OnePlus Buds Z2", "OnePlus Bullets Wireless Z3", "OnePlus BulletsWireless Z2 ANC",
        "OnePlus Flow Buds", "OnePlus Nord Buds", "OnePlus Nord Buds 2", "OnePlus Nord Buds 2r",
        "OnePlus Nord Buds 3", "OnePlus Nord Buds 3 Pro", "OnePlus Nord Buds 3r", "OnePlus Nord Buds 4",
        "OnePlus Nord Buds 4 Pro", "OnePlus Nord Buds CE", "realme Buds Air 7 Pro", "realme Buds Air 7",
        "realme Buds Air 6 Pro", "realme Buds Air 6", "realme Buds Air 5 Pro", "realme Buds Air 5",
        "realme Buds T310", "realme Buds T300",
    ]
    static func modelName(_ bluetoothName: String) -> String {
        let n = bluetoothName.lowercased()
        return knownModels.filter { n.contains($0.lowercased()) }.max { $0.count < $1.count } ?? "other"
    }
    /// Earbuds fields for an event: canonical model name (never the Bluetooth name) and model code.
    static func budsProps(name: String?, productID: String?) -> [String: Any] {
        var p: [String: Any] = [:]
        if let name { p["buds_model"] = modelName(name) }
        if let productID { p["product_id"] = productID }
        return p
    }

    static func payload(event: String = "app_active", extra: [String: Any] = [:]) -> [String: Any] {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var props: [String: Any] = [
            "app_version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
            "os_version": "\(os.majorVersion).\(os.minorVersion)",
            "arch": { var u = utsname(); uname(&u); return withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }(),
            "$process_person_profile": false,   // no person profiles
            "$geoip_disable": true,             // no location lookup
        ]
        props.merge(extra) { $1 }
        return ["api_key": token, "event": event, "distinct_id": installID, "properties": props]
    }

    /// Sends `event` at most once per UTC day per `key` (default: the event name), only when enabled.
    /// Events: app_launched (every day the app runs), app_active (days the buds connect),
    /// connect_failed with a reason code.
    static func captureDaily(_ event: String, key: String? = nil, extra: [String: Any] = [:]) {
        guard enabled, !token.isEmpty else { return }
        let day = ISO8601DateFormatter.string(from: Date(), timeZone: .gmt, formatOptions: [.withFullDate])
        let dedupe = "sent-" + (key ?? event)
        guard store.string(forKey: dedupe) != day else { return }
        // Claim the day before sending, so calls made while this request is in flight skip.
        // Release it on failure so a later call retries.
        store.set(day, forKey: dedupe)
        send(payload(event: event, extra: extra)) { ok in
            if !ok, store.string(forKey: dedupe) == day { store.removeObject(forKey: dedupe) }
        }
    }

    /// Network send; replaced by the selftest.
    static var send: ([String: Any], @escaping (Bool) -> Void) -> Void = post

    /// A crash from a previous run, as a PostHog Error Tracking `$exception`. Only the crash
    /// type, signal and BudsDeck's own function names are sent (no file paths, no memory).
    static func captureCrash(_ c: CrashReporter.Crash) {
        guard enabled, !token.isEmpty else { return }
        let frames: [[String: Any]] = c.frames.map {
            ["platform": "custom", "lang": "swift", "function": $0, "resolved": true, "in_app": true]
        }
        let exc: [String: Any] = [
            "type": c.type, "value": c.reason.isEmpty ? c.type : c.reason,
            "mechanism": ["handled": false, "synthetic": false, "type": "crash"],
            "stacktrace": ["type": "raw", "frames": frames],  // PostHog resolves raw frames itself
        ]
        send(payload(event: "$exception", extra: [
            "$exception_list": [exc],
            "$exception_fingerprint": ([c.type] + c.frames.prefix(3)).joined(separator: "|"),
            "$issue_name": "\(c.type) in \(c.frames.first ?? "BudsDeck")",
            "crashed_app_version": c.appVersion,
        ])) { _ in }
    }

    private static func post(_ payload: [String: Any], done: @escaping (Bool) -> Void) {
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return done(false) }
        var req = URLRequest(url: URL(string: host + "/i/v0/e/")!)
        req.httpMethod = "POST"; req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            let ok = (resp as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
            DispatchQueue.main.async { done(ok) }
        }.resume()
    }
}

// MARK: - Crash reports

/// macOS writes crash reports to ~/Library/Logs/DiagnosticReports and keeps them local.
/// On launch, BudsDeck reads its own new ones (BudsDeck-*.ips) and extracts a summary.
enum CrashReporter {
    struct Crash { var type: String; var reason: String; var frames: [String]; var appVersion: String; var date: Date }

    static var store = UserDefaults.standard
    static var directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/DiagnosticReports")

    /// .ips = one JSON header line, then a JSON body. Keeps only BudsDeck's own frames.
    static func parse(_ text: String, date: Date) -> Crash? {
        guard let nl = text.firstIndex(of: "\n"),
              let body = try? JSONSerialization.jsonObject(with: Data(text[text.index(after: nl)...].utf8)) as? [String: Any]
        else { return nil }
        let header = (try? JSONSerialization.jsonObject(with: Data(text[..<nl].utf8))) as? [String: Any]
        let exc = body["exception"] as? [String: Any]
        let term = (body["termination"] as? [String: Any])?["indicator"] as? String
        let images = (body["usedImages"] as? [[String: Any]]) ?? []
        let ours = Set(images.indices.filter { (images[$0]["name"] as? String) == "BudsDeck" })
        let threads = (body["threads"] as? [[String: Any]]) ?? []
        let faulting = body["faultingThread"] as? Int ?? 0
        let frames = (faulting < threads.count ? threads[faulting]["frames"] as? [[String: Any]] : nil) ?? []
        let symbols = frames.compactMap { f -> String? in
            guard let i = f["imageIndex"] as? Int, ours.contains(i), let sym = f["symbol"] as? String else { return nil }
            let clean = sanitize(sym)
            return clean.isEmpty ? nil : clean
        }
        return Crash(type: exc?["type"] as? String ?? "Crash",
                     reason: [exc?["signal"] as? String, term].compactMap { $0 }.joined(separator: " · "),
                     frames: Array(symbols.prefix(8)),
                     appVersion: header?["app_version"] as? String ?? "?", date: date)
    }

    /// Function names only: drop any token that looks like a path (paths can contain the username).
    static func sanitize(_ symbol: String) -> String {
        symbol.split(separator: " ").filter { !$0.contains("/") && !$0.contains("~") }.joined(separator: " ")
    }

    /// Crash reports newer than the last check. The first run only sets the checkpoint.
    static func newCrashes() -> [Crash] {
        let last = store.object(forKey: "crashCheckedAt") as? Date
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var newest = last ?? Date()
        var found: [Crash] = []
        for url in urls where url.lastPathComponent.hasPrefix("BudsDeck") && url.pathExtension == "ips" {
            guard let last, let d = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  d > last, let text = try? String(contentsOf: url, encoding: .utf8), let c = parse(text, date: d) else { continue }
            newest = max(newest, d); found.append(c)
        }
        store.set(newest, forKey: "crashCheckedAt")
        if let c = found.max(by: { $0.date < $1.date }) { store.set(summary(c), forKey: "lastCrashSummary") }
        return found.sorted { $0.date > $1.date }
    }

    static func summary(_ c: Crash) -> String {
        let when = c.date.formatted(date: .abbreviated, time: .shortened)
        return "\(c.type)\(c.reason.isEmpty ? "" : " (\(c.reason))") in BudsDeck \(c.appVersion) on \(when)"
            + (c.frames.isEmpty ? "" : "\n" + c.frames.map { "  at \($0)" }.joined(separator: "\n"))
    }
}

/// "Report a Problem…": a GitHub issue pre-filled with non-personal context. The user sees
/// everything in the browser and decides whether to submit it.
enum ProblemReport {
    static func url(budsName: String?, productID: String?, lastFailure: String?, lastCrash: String?) -> URL {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let buds = budsName.map { Telemetry.modelName($0) + (productID.map { " (\($0))" } ?? "") } ?? "not connected"
        let body = """
        **What happened?**
        <!-- Describe the problem. Screenshots help. -->


        ---
        BudsDeck \(Updater.current) · macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)
        Earbuds: \(buds)
        Last connection problem: \(lastFailure ?? "none")
        Last crash: \(lastCrash.map { "\n```\n\($0)\n```" } ?? "none")
        """
        var c = URLComponents(string: "https://github.com/notacp/BudsDeck/issues/new")!
        c.queryItems = [URLQueryItem(name: "title", value: "Problem: "), URLQueryItem(name: "body", value: body)]
        return c.url!
    }
}

// MARK: - Update check

/// Once a day, asks GitHub for the latest release. Sends nothing about the user (a plain
/// public API request); works even with usage stats turned off.
enum Updater {
    static let api = URL(string: "https://api.github.com/repos/notacp/BudsDeck/releases/latest")!
    static var store = UserDefaults.standard
    static var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    /// Numeric compare of dotted versions ("0.10.0" > "0.9.2"); a leading "v" is ignored.
    static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ v: String) -> [Int] { v.trimmingCharacters(in: CharacterSet(charactersIn: "vV")).split(separator: ".").map { Int($0) ?? 0 } }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    /// Newer release than the running one, if the last check found one.
    static var available: (version: String, url: URL)? {
        guard let v = store.string(forKey: "latestVersion"), isNewer(v, than: current),
              let u = store.string(forKey: "latestURL").flatMap(URL.init(string:)) else { return nil }
        return (v, u)
    }

    static func checkIfDue(_ done: @escaping () -> Void) {
        let day = ISO8601DateFormatter.string(from: Date(), timeZone: .gmt, formatOptions: [.withFullDate])
        guard store.string(forKey: "updateCheckedDay") != day else { return }
        var req = URLRequest(url: api)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            guard (resp as? HTTPURLResponse)?.statusCode == 200, let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String, let url = json["html_url"] as? String else { return }
            DispatchQueue.main.async {
                store.set(tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV")), forKey: "latestVersion")
                store.set(url, forKey: "latestURL"); store.set(day, forKey: "updateCheckedDay")
                done()
            }
        }.resume()
    }
}

// MARK: - Mic routing

/// Opening a Bluetooth headset's mic switches it from A2DP (stereo, 44.1/48 kHz) to HFP (mono,
/// 16 kHz), so music drops to call quality whenever an app listens. OnePlus buds offer macOS no
/// better call codec (bluetoothd "Stereo: 0" on Buds 3, 2026-12-11). Auto keeps the default input
/// on the Mac's mic, and hands it to the buds while a call app records: on calls the buds' mic is
/// far clearer (voice-band SNR ~50 dB vs ~7 dB for the raw MacBook mic at a desk).
enum MicRouter {
    enum Mode: String, CaseIterable { case auto = "Auto", mac = "Mac", buds = "Buds" }
    struct Device: Equatable { var id: AudioObjectID; var transport: UInt32; var hasInput: Bool }
    struct State { var mode: Mode; var inCall: Bool; var lidClosed: Bool; var userPickedBuds: Bool }

    static func isBluetooth(_ d: Device) -> Bool {
        [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE].contains(d.transport)
    }

    /// The input to switch to, or nil to leave the default alone.
    static func target(current: Device?, devices: [Device], preferred: AudioObjectID?, _ s: State) -> AudioObjectID? {
        guard let current else { return nil }
        if s.mode == .buds || (s.mode == .auto && (s.inCall || s.userPickedBuds)) {
            return isBluetooth(current) ? nil : devices.first { isBluetooth($0) && $0.hasInput }?.id
        }
        guard isBluetooth(current) else { return nil }
        var inputs = devices.filter { $0.hasInput && !isBluetooth($0) }
        // Apple disconnects the built-in mic in hardware while the lid is closed.
        if s.lidClosed { inputs.removeAll { $0.transport == kAudioDeviceTransportTypeBuiltIn } }
        return inputs.first { $0.id == preferred }?.id ?? inputs.first { $0.transport == kAudioDeviceTransportTypeBuiltIn }?.id
    }

    /// Apps whose recording means a call; prefix match covers their helper processes.
    /// avconferenced carries FaceTime and iPhone calls. Browsers are left out: a Meet tab and
    /// browser dictation look the same, so browser calls need the Buds setting.
    static let callApps = ["com.apple.FaceTime", "com.apple.avconferenced", "us.zoom.", "com.microsoft.teams",
                           "com.tinyspeck.slackmacgap", "net.whatsapp.", "desktop.WhatsApp", "com.hnc.Discord",
                           "com.skype.", "Cisco-Systems.Spark", "com.cisco.webex"]
    static func isCallApp(_ bundleID: String) -> Bool { callApps.contains { bundleID.hasPrefix($0) } }

    static var mode: Mode {
        get { Mode(rawValue: UserDefaults.standard.string(forKey: "micMode") ?? "") ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "micMode"); userPickedBuds = false; enforce() }
    }
    static var onChange: () -> Void = {}
    private(set) static var inCall = false
    private static var userPickedBuds = false
    private static var lastSet: AudioObjectID?
    private static var devicesChangedAt = Date.distantPast
    private static var lastCallAt = Date.distantPast
    private static let callGrace: TimeInterval = 3
    private static var watched = Set<AudioObjectID>()

    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private static func address(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    /// A UInt32 property (device IDs, transport types, flags); 0 on error.
    private static func read(_ obj: AudioObjectID, _ s: AudioObjectPropertySelector) -> UInt32 {
        var a = address(s), v: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr ? v : 0
    }
    private static func string(_ obj: AudioObjectID, _ s: AudioObjectPropertySelector) -> String? {
        var a = address(s), v: Unmanaged<CFString>?, size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr else { return nil }
        return v?.takeRetainedValue() as String?
    }
    private static func objects(_ obj: AudioObjectID, _ s: AudioObjectPropertySelector) -> [AudioObjectID] {
        var a = address(s), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &ids)
        return ids
    }
    private static func device(_ id: AudioObjectID) -> Device {
        var a = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput), size: UInt32 = 0
        AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size)
        return Device(id: id, transport: read(id, kAudioDevicePropertyTransportType), hasInput: size > 0)
    }
    private static func deviceID(uid: String) -> AudioObjectID {
        objects(system, kAudioHardwarePropertyDevices).first { string($0, kAudioDevicePropertyDeviceUID) == uid } ?? 0
    }
    private static var lidClosed: Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool ?? false
    }

    /// Apply the mode to the current default input.
    static func enforce() {
        watchDevices()
        let recording = objects(system, kAudioHardwarePropertyProcessObjectList).contains { p in
            read(p, kAudioProcessPropertyIsRunningInput) != 0 && string(p, kAudioProcessPropertyBundleID).map(isCallApp) == true
        }
        // A call app stops IO for a moment while it moves to the buds' mic; without this grace
        // period the mic flipped back and forth 4 times in 1.2 s (measured).
        if recording { lastCallAt = Date() }
        inCall = Date().timeIntervalSince(lastCallAt) < callGrace
        if inCall && !recording { DispatchQueue.main.asyncAfter(deadline: .now() + callGrace) { enforce() } }
        let current = read(system, kAudioHardwarePropertyDefaultInputDevice)
        let preferred = UserDefaults.standard.string(forKey: "micPreferredUID").map { deviceID(uid: $0) }
        let state = State(mode: mode, inCall: inCall, lidClosed: lidClosed, userPickedBuds: userPickedBuds)
        if current != 0, var t = target(current: device(current), devices: objects(system, kAudioHardwarePropertyDevices).map(device),
                                        preferred: preferred, state) {
            lastSet = t
            var a = address(kAudioHardwarePropertyDefaultInputDevice)
            AudioObjectSetPropertyData(system, &a, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &t)
        }
        onChange()
    }

    /// A process starting to record sends no notification of its own (measured 2026-12-11), but the
    /// device it records from does: re-check the processes whenever any device starts or stops IO.
    // shortcut: listeners on removed devices are never released (a few bytes each); prune if it ever matters.
    private static func watchDevices() {
        for d in objects(system, kAudioHardwarePropertyDevices) where watched.insert(d).inserted {
            var a = address(kAudioDevicePropertyDeviceIsRunningSomewhere)
            AudioObjectAddPropertyListenerBlock(d, &a, .main) { _, _ in enforce() }
        }
    }

    /// Who changed the default input? macOS does it together with a device appearing or leaving
    /// (measured: same callback batch on connect); otherwise the user picked it in Sound settings.
    private static func defaultInputChanged() {
        let now = read(system, kAudioHardwarePropertyDefaultInputDevice)
        if now == lastSet { lastSet = nil; return onChange() }
        // Deferred: the device-list callback of a connect can arrive after this one.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            let picked = device(now)
            if Date().timeIntervalSince(devicesChangedAt) < 2 {
                if isBluetooth(picked) { userPickedBuds = false }   // buds just connected: route by mode
            } else if isBluetooth(picked) {
                userPickedBuds = true                               // the user chose the buds: keep them until reconnect
            } else if let uid = string(now, kAudioDevicePropertyDeviceUID) {
                userPickedBuds = false
                UserDefaults.standard.set(uid, forKey: "micPreferredUID")
            }
            enforce()
        }
    }

    static func start() {
        var d = address(kAudioHardwarePropertyDevices), i = address(kAudioHardwarePropertyDefaultInputDevice)
        var p = address(kAudioHardwarePropertyProcessObjectList)
        AudioObjectAddPropertyListenerBlock(system, &d, .main) { _, _ in devicesChangedAt = Date(); enforce() }
        AudioObjectAddPropertyListenerBlock(system, &i, .main) { _, _ in defaultInputChanged() }
        AudioObjectAddPropertyListenerBlock(system, &p, .main) { _, _ in enforce() }
        // Closing the lid on an external display changes the screens and kills the built-in mic.
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in enforce() }
        enforce()
    }

    /// One line for the panel: which mic is live and what it does to the music.
    static var status: String {
        let current = device(read(system, kAudioHardwarePropertyDefaultInputDevice))
        guard isBluetooth(current) else {
            return "\(string(current.id, kAudioObjectPropertyName) ?? "Mac mic") in use · music stays hi-fi"
        }
        if inCall { return "On a call · using the buds' mic" }
        if mode != .buds && lidClosed { return "Lid closed · using the buds' mic" }
        return "Buds' mic · music drops to call quality while it records"
    }
}

// MARK: - Glass panel UI (macOS 26+ Liquid Glass)

/// Bridges BudsLink's callbacks into SwiftUI.
final class BudsModel: ObservableObject {
    let link = BudsLink()
    /// ANC variant the big "Noise Cancelling" button returns to; remembered across launches.
    @Published var ancBit: Int = UserDefaults.standard.object(forKey: "ancLevelBit") as? Int ?? 7 {
        didSet { UserDefaults.standard.set(ancBit, forKey: "ancLevelBit") }
    }
    private var timer: Timer?

    init() {
        link.onChange = { [weak self] in
            guard let self else { return }
            if let m = link.mode, ancVariants.contains(where: { $0.bit == m }) { ancBit = m }
            objectWillChange.send()
        }
        link.onFailure = { [weak self] reason, extra in
            UserDefaults.standard.set(reason, forKey: "lastFailureReason")
            let buds = Telemetry.budsProps(name: self?.link.device?.name, productID: self?.link.productID)
            Telemetry.captureDaily("connect_failed", key: "connect_failed-" + reason,
                                   extra: buds.merging(extra) { $1 }.merging(["reason": reason]) { $1 })
        }
        MicRouter.onChange = { [weak self] in self?.objectWillChange.send() }
        MicRouter.start()
        // Defer the first refresh: publishing during @StateObject init is not allowed.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            link.refresh()
            Telemetry.captureDaily("app_launched")
            for crash in CrashReporter.newCrashes().prefix(3) { Telemetry.captureCrash(crash) }
            if bluetoothDenied { Telemetry.captureDaily("connect_failed", key: "connect_failed-permission_denied", extra: ["reason": "permission_denied"]) }
            Updater.checkIfDue { [weak self] in self?.objectWillChange.send() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            link.refresh()
            // Once a day at most, and only on days the buds actually connect (and the model
            // code has been read), so "active" means used with earbuds.
            if let name = link.device?.name, let pid = link.productID {
                Telemetry.captureDaily("app_active", extra: Telemetry.budsProps(name: name, productID: pid)
                    .merging(["transport": link.viaGATT ? "gatt" : "rfcomm"]) { $1 })
            }
            Updater.checkIfDue { [weak self] in self?.objectWillChange.send() }
        }
    }

    func reportProblem() {
        NSWorkspace.shared.open(ProblemReport.url(
            budsName: link.device?.name, productID: link.productID,
            lastFailure: UserDefaults.standard.string(forKey: "lastFailureReason"),
            lastCrash: UserDefaults.standard.string(forKey: "lastCrashSummary")))
    }

    var shareUsage: Bool {
        get { Telemetry.enabled }
        set { Telemetry.enabled = newValue; objectWillChange.send() }
    }

    /// Bluetooth permission for this app (IOBluetooth is gated by the same TCC grant).
    var bluetoothDenied: Bool { [.denied, .restricted].contains(CBManager.authorization) }

    var openAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            try? newValue ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
            objectWillChange.send()
        }
    }

    var isANC: Bool { link.mode.map { m in ancVariants.contains { $0.bit == m } } ?? false }
    /// Same symbols as the panel's mode buttons, so the menu bar shows the mode at a glance.
    var menuSymbol: String {
        switch link.mode {
        case modeTransparency?: "ear.badge.waveform"
        case let m? where ancVariants.contains(where: { $0.bit == m }): "waveform.slash"
        default: "earbuds"
        }
    }
}

struct ModeButton: View {
    let title: String, symbol: String, active: Bool, enabled: Bool, action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 48, height: 48)
                    .foregroundStyle(active ? .white : .primary)
                    .glassEffect(active ? .regular.tint(.accentColor).interactive() : .regular.interactive(),
                                 in: .circle)
                Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }
}

struct BatteryPill: View {
    let label: String, level: Int, charging: Bool
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: charging ? "battery.100percent.bolt"
                  : level > 60 ? "battery.100percent" : level > 25 ? "battery.50percent" : "battery.25percent")
                .foregroundStyle(level <= 20 && !charging ? .red : .primary)
            Text("\(label) \(level)%").font(.caption.monospacedDigit())
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .glassEffect(.regular, in: .capsule)
    }
}

struct EQSection: View {
    @ObservedObject var model: BudsModel
    @State private var open = false
    @State private var draft: [Double] = Array(repeating: 0, count: 6)
    @State private var dragging: Int?   // band being dragged; don't overwrite it from the buds
    var link: BudsLink { model.link }
    var isCustom: Bool { link.eq.map { id in !eqPresets.contains { $0.id == id } } ?? false }
    var currentName: String {
        guard let id = link.eq else { return "—" }
        return eqPresets.first { $0.id == id }?.name ?? "Custom"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.snappy) { open.toggle() }
            } label: {
                HStack {
                    Image(systemName: "slider.vertical.3")
                    Text("Equalizer").font(.subheadline.weight(.medium))
                    Spacer()
                    Text(currentName).font(.caption).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .contentShape(Rectangle())
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .disabled(link.device == nil)

            if open {
                GlassEffectContainer(spacing: 6) {
                    HStack(spacing: 6) {
                        ForEach(eqPresets, id: \.id) { p in chip(p.name, active: link.eq == p.id) { link.setPreset(p.id) } }
                        chip("Custom", active: isCustom) { link.setCustom(draft.map { Int($0) }) }
                    }
                }
                if isCustom {
                    VStack(spacing: 4) {
                        ForEach(0..<eqBands.count, id: \.self) { i in
                            HStack(spacing: 8) {
                                Text(bandLabel(eqBands[i])).font(.caption.monospacedDigit())
                                    .frame(width: 34, alignment: .trailing).foregroundStyle(.secondary)
                                Slider(value: $draft[i], in: -6...6, step: 1) { editing in
                                    dragging = editing ? i : nil
                                    if !editing { link.setCustom(draft.map { Int($0) }) }
                                }
                                Text(String(format: "%+d", Int(draft[i]))).font(.caption.monospacedDigit())
                                    .frame(width: 26, alignment: .trailing)
                            }
                        }
                        HStack {
                            Spacer()
                            Button("Flat") { draft = Array(repeating: 0, count: 6); link.setCustom(Array(repeating: 0, count: 6)) }
                                .buttonStyle(.borderless).font(.caption)
                        }
                    }
                    .padding(10)
                    .glassEffect(.regular, in: .rect(cornerRadius: 12))
                }
            }
        }
        .onAppear(perform: syncDraft)
        .onChange(of: link.selectedCustom?.db ?? []) { syncDraft() }
        .onChange(of: link.selectedCustom?.id) { syncDraft() }
    }

    private func syncDraft() {
        guard dragging == nil, let db = link.selectedCustom?.db, db.count == 6 else { return }
        draft = db.map(Double.init)
    }

    private func bandLabel(_ f: Int) -> String { f >= 1000 ? "\(f / 1000)k" : "\(f)" }

    private func chip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.caption.weight(.medium)).lineLimit(1)
                .padding(.horizontal, 9).padding(.vertical, 6)
                .foregroundStyle(active ? .white : .primary)
                .glassEffect(active ? .regular.tint(.accentColor).interactive() : .regular.interactive(), in: .capsule)
        }
        .buttonStyle(.plain)
    }
}

/// Calm, glass-styled status row (replaces a bare orange warning label).
struct Notice: View {
    let text: String, symbol: String
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(.orange)
            Text(text).font(.caption).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .glassEffect(.regular.tint(.orange.opacity(0.18)), in: .rect(cornerRadius: 12))
    }
}

struct Panel: View {
    @ObservedObject var model: BudsModel
    @State private var panelOpen = false
    var link: BudsLink { model.link }

    var body: some View {
        let connected = link.device != nil
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "earbuds").font(.title2)
                VStack(alignment: .leading, spacing: 1) {
                    Text(link.device?.name ?? "No buds connected").font(.headline)
                    Text(!connected ? "OnePlus or OPPO earbuds"
                         : link.anyWorn == false ? "Not in your ears" : "Listening Mode")
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }

            if let update = Updater.available {
                Button { NSWorkspace.shared.open(update.url) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
                        Text("BudsDeck \(update.version) is available").font(.caption.weight(.medium))
                        Spacer(minLength: 0)
                        Text("Download").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .contentShape(Rectangle())
                    .glassEffect(.regular.tint(Color.accentColor.opacity(0.18)).interactive(), in: .rect(cornerRadius: 12))
                }
                .buttonStyle(.plain)
            }

            if !link.battery.isEmpty {
                GlassEffectContainer(spacing: 6) {
                    HStack(spacing: 6) {
                        ForEach(["L", "R"], id: \.self) { k in
                            if let b = link.battery[k] { BatteryPill(label: k, level: b.level, charging: b.charging) }
                        }
                        // Live when docked; otherwise the most recent reading (the buds stop reporting the case).
                        if let c = link.battery["Case"] ?? link.lastCase.map({ ($0.level, $0.charging) }) {
                            BatteryPill(label: "Case", level: c.level, charging: c.charging)
                        }
                    }
                }
            }

            if !connected {
                // Empty state: no dead controls, just the way to connect.
                Button {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Bluetooth-Settings.extension")!)
                } label: {
                    Label("Open Bluetooth Settings", systemImage: "gearshape")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity).padding(.vertical, 9)
                        .contentShape(Rectangle())
                        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 12))
                }
                .buttonStyle(.plain)
            } else {
                GlassEffectContainer(spacing: 12) {
                    HStack(spacing: 12) {
                        ModeButton(title: "Off", symbol: "circle.slash", active: link.mode == modeOff,
                                   enabled: connected) { link.setMode(modeOff) }
                        ModeButton(title: "Noise Cancelling", symbol: "waveform.slash", active: model.isANC,
                                   enabled: connected) { link.setMode(model.ancBit) }
                        ModeButton(title: "Transparency", symbol: "ear.badge.waveform", active: link.mode == modeTransparency,
                                   enabled: connected) { link.setMode(modeTransparency) }
                    }
                }

                if model.isANC && ancVariants.count > 1 {
                    Picker("Level", selection: Binding(get: { model.ancBit }, set: { model.ancBit = $0; link.setMode($0) })) {
                        ForEach(ancVariants, id: \.bit) { Text($0.label).tag($0.bit) }
                    }
                    .pickerStyle(.menu)
                }

                EQSection(model: model)

                VStack(alignment: .leading, spacing: 4) {
                    Picker("Mic", selection: Binding(get: { MicRouter.mode }, set: { MicRouter.mode = $0 })) {
                        ForEach(MicRouter.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .help("Auto: the Mac's mic keeps music hi-fi; the buds' mic takes over during calls.")
                    Text(MicRouter.status).font(.caption).foregroundStyle(.secondary)
                }
            }

            if model.bluetoothDenied {
                Notice(text: "BudsDeck needs Bluetooth access. Turn it on in System Settings › Privacy & Security › Bluetooth.",
                       symbol: "lock.shield")
                Button("Open Bluetooth Privacy Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth")!)
                }
                .buttonStyle(.borderless).font(.caption)
            }

            if connected, let notice = link.noiseNotice ?? (link.anyWorn == false ? notWornMessage : nil) {
                Notice(text: notice, symbol: notice == notWornMessage ? "earbuds" : "exclamationmark.circle")
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            if let e = link.lastError {
                Notice(text: e, symbol: "exclamationmark.triangle")
            }

            Divider()
            HStack {
                Button("Refresh") { link.refresh() }
                Spacer()
                Menu {
                    Toggle("Open at Login", isOn: Binding(get: { model.openAtLogin }, set: { model.openAtLogin = $0 }))
                    Toggle("Share Anonymous Usage Stats", isOn: Binding(get: { model.shareUsage }, set: { model.shareUsage = $0 }))
                    Divider()
                    Button("Report a Problem…") { model.reportProblem() }
                    Button("What's Shared…") {
                        NSWorkspace.shared.open(URL(string: "https://github.com/notacp/BudsDeck#privacy")!)
                    }
                } label: {
                    Image(systemName: "gearshape")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.borderless).font(.caption)
        }
        .padding(16)
        .frame(width: 320)
        .animation(.snappy, value: link.noiseNotice)
        .animation(.snappy, value: link.anyWorn)
        // Refresh when the panel comes forward, then every 3 s while it stays open:
        // the buds don't announce wear changes, so polling is the only way to stay current.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            panelOpen = true; link.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in panelOpen = false }
        .onReceive(Timer.publish(every: 3, on: .main, in: .common).autoconnect()) { _ in
            if panelOpen { link.refresh(light: true) }
        }
    }
}

struct BudsDeckApp: App {
    @StateObject private var model = BudsModel()
    var body: some Scene {
        MenuBarExtra {
            Panel(model: model)
        } label: {
            Image(systemName: model.menuSymbol)
        }
        .menuBarExtraStyle(.window)
    }
}

func feed2(_ l: BudsLink, _ bytes: [UInt8]) {
    var b = bytes; b.withUnsafeMutableBytes { l.rfcommChannelData(nil, data: $0.baseAddress, length: $0.count) }
}

// `BudsDeck --selftest`: frame codec against bytes captured from real Buds 3.
if CommandLine.arguments.contains("--selftest") {
    precondition(frame(0x010C, seq: 1, [0x01, 0x01]) == [0xAA, 0x09, 0, 0, 0x0C, 0x01, 0x01, 0x02, 0x00, 0x01, 0x01])
    var buf: [UInt8] = [0xAA, 0x0F, 0, 0, 0x06, 0x81, 0x01, 0x08, 0x00, 0x00, 0x03, 0x01, 0x64, 0x02, 0x64, 0x03, 0x28,
                        0xAA, 0x0C, 0, 0, 0x0C, 0x81, 0x02, 0x05, 0x00, 0x00, 0x01, 0x01, 0x00, 0x02, 0xAA, 0x0C]
    let fs = takeFrames(&buf)
    precondition(fs.count == 2 && fs[0].cmd == 0x8106 && fs[1].payload == [0, 1, 1, 0x00, 0x02])
    precondition(buf == [0xAA, 0x0C])  // partial tail kept
    // Time request from a Nord Buds 3 Pro capture (QuickBuds issue #2): seq 0x14, answered with Unix time.
    var tr: [UInt8] = [0xAA, 0x0B, 0, 0, 0x00, 0x05, 0x14, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00]
    let req = takeFrames(&tr)
    precondition(req.count == 1 && req[0].cmd == 0x0500 && req[0].seq == 0x14)
    let ans = replyPayload(to: req[0].cmd, now: Date(timeIntervalSince1970: 0x6750_1234))!
    precondition(frame(req[0].cmd | 0x8000, seq: req[0].seq, ans) == [0xAA, 0x0C, 0, 0, 0x00, 0x85, 0x14, 0x05, 0x00, 0x00, 0x34, 0x12, 0x50, 0x67])
    precondition(replyPayload(to: 0x0106) == nil)   // never answer replies or ordinary pushes
    let l = BudsLink()
    l.store = UserDefaults(suiteName: "budsdeck.selftest")!
    l.store.removePersistentDomain(forName: "budsdeck.selftest")
    func feed(_ bytes: [UInt8]) { var b = bytes; b.withUnsafeMutableBytes { l.rfcommChannelData(nil, data: $0.baseAddress, length: $0.count) } }
    feed([0xAA, 0x0F, 0, 0, 0x06, 0x81, 0x01, 0x08, 0x00, 0x00, 0x03, 0x01, 0xE4, 0x02, 0x64, 0x03, 0x28])
    precondition(l.battery["L"]! == (100, true) && l.battery["Case"]!.level == 40)
    feed([0xAA, 0x0C, 0, 0, 0x0C, 0x81, 0x02, 0x05, 0x00, 0x00, 0x01, 0x01, 0x00, 0x02])
    precondition(l.mode == modeTransparency)
    let eqReply: [UInt8] = [0x00, 0x01, 0x01, 0xFA, 0x06, 0x04, 0x06] + Array("Custom".utf8) +
        [0x06, 0x3E, 0x00, 0x03, 0xFA, 0x00, 0x00, 0xE8, 0x03, 0x00, 0xA0, 0x0F, 0x00, 0x40, 0x1F, 0x00, 0x80, 0x3E, 0xFE]
    let eqs = parseEQList(eqReply)
    precondition(eqs.count == 1 && eqs[0].id == 4 && eqs[0].min == -6 && eqs[0].db == [3, 0, 0, 0, 0, -2])
    // Exactly the op-2 bytes that were sent to the buds and confirmed by read-back.
    precondition(customEQPayload(op: 2, id: 4, name: "Custom", db: [3, 0, 0, 0, 0, -2]) == [0x02] + Array(eqReply[3...]))
    // Wear: real 0x8109 payload (both worn), and a live notification with both out.
    precondition(parseWear([0x00, 0x03, 0x01, 0x07, 0x02, 0x07, 0x03, 0x04][2...]) == ["L": true, "R": true])
    precondition(parseWear([0x02, 0x00, 0x01, 0x05, 0x02, 0x05, 0x03, 0x04][2...]) == ["L": false, "R": false])
    let w = BudsLink()
    feed2(w, [0xAA, 0x08, 0, 0, 0x04, 0x84, 0x01, 0x01, 0x00, 0x0E])          // SET rejected → notice
    precondition(w.noiseNotice == notWornMessage)
    feed2(w, [0xAA, 0x0C, 0, 0, 0x0C, 0x81, 0x02, 0x05, 0x00, 0x00, 0x01, 0x01, 0x08, 0x00])  // mode poll
    precondition(w.noiseNotice == notWornMessage)                                 // must not flicker away
    feed2(w, [0xAA, 0x0F, 0, 0, 0x09, 0x81, 0x03, 0x08, 0x00, 0x00, 0x03, 0x01, 0x07, 0x02, 0x07, 0x03, 0x04])
    precondition(w.anyWorn == true && w.noiseNotice == nil)                      // worn → cleared
    // Case battery: live reading is remembered; a later report without the case keeps it as lastCase.
    feed2(l, [0xAA, 0x0D, 0, 0, 0x06, 0x81, 0x09, 0x06, 0x00, 0x00, 0x02, 0x01, 0x5A, 0x02, 0x5A])  // real: L 90, R 90
    precondition(l.battery["Case"] == nil && l.battery["L"]!.level == 90 && l.lastCase?.level == 40)
    // Disconnected: commands are dropped, not queued for a later replay.
    let d = BudsLink(); d.deviceProvider = { nil }
    d.battery = ["L": (90, false)]; d.mode = 4
    d.setMode(modeTransparency); d.refresh()
    precondition(d.queue.isEmpty && d.device == nil && d.battery.isEmpty && d.mode == nil)
    // Channel closed (buds into the case): stale state cleared.
    let c = BudsLink(); c.battery = ["L": (90, false)]; c.inEar = ["L": true]; c.queue = [[0xAA]]
    c.rfcommChannelClosed(nil)
    precondition(c.battery.isEmpty && c.inEar.isEmpty && c.queue.isEmpty)
    // One bud in: allowed (anyWorn). Both out: blocked with the notice.
    let o = BudsLink(); o.deviceProvider = { nil }
    o.inEar = ["L": true, "R": false]; precondition(o.anyWorn == true)
    o.inEar = ["L": false, "R": false]; o.setMode(4); precondition(o.noiseNotice == notWornMessage)
    // EQ edits target the selected custom slot, not the first one.
    let e = BudsLink()
    e.customEQs = [CustomEQ(id: 4, name: "Custom", min: -6, max: 6, db: [0, 0, 0, 0, 0, 0]),
                   CustomEQ(id: 6, name: "Mine", min: -6, max: 6, db: [2, 2, 2, 2, 2, 2])]
    e.eq = 6; precondition(e.selectedCustom?.name == "Mine")
    e.eq = 1; precondition(e.selectedCustom?.id == 4)   // preset active → first slot
    // Telemetry payload carries only the documented, non-identifying fields.
    Telemetry.store = UserDefaults(suiteName: "budsdeck.selftest")!
    let tp = Telemetry.payload(extra: Telemetry.budsProps(name: "OnePlus Buds 3", productID: "063C14"))
    let props = tp["properties"] as! [String: Any]
    precondition(Set(props.keys) == ["app_version", "os_version", "arch", "buds_model", "product_id", "$process_person_profile", "$geoip_disable"])
    precondition(tp["event"] as? String == "app_active" && UUID(uuidString: tp["distinct_id"] as! String) != nil)
    precondition(props["$process_person_profile"] as? Bool == false)
    // A renamed device never leaks the user's chosen name.
    precondition(Telemetry.modelName("Pradyumn’s OnePlus Buds 3") == "OnePlus Buds 3")
    precondition(Telemetry.modelName("OnePlus Buds Pro 3") == "OnePlus Buds Pro 3")
    precondition(Telemetry.modelName("Alex's earbuds") == "other")
    precondition(Telemetry.budsProps(name: "Sam's Nord Buds", productID: nil)["buds_model"] as? String == "other")
    precondition(Telemetry.modelName("OnePlus Nord Buds 4 Pro") == "OnePlus Nord Buds 4 Pro")   // was "OnePlus Nord Buds"
    precondition(Telemetry.modelName("Alex's OnePlus Buds Pro 3") == "OnePlus Buds Pro 3")
    precondition(Telemetry.modelName("OPPO Enco Air4 Pro") == "OPPO Enco Air4 Pro")
    let launched = Telemetry.payload(event: "app_launched")["properties"] as! [String: Any]
    precondition(launched["buds_model"] == nil && launched["product_id"] == nil)   // launch carries no buds data
    // Daily dedupe holds while a send is in flight (v0.3.2 sent connect_failed 6× in 1 ms); a failed send retries.
    var pending: [(Bool) -> Void] = []
    Telemetry.send = { _, done in pending.append(done) }
    Telemetry.store.removeObject(forKey: "sent-dedupe_test")
    for _ in 0..<3 { Telemetry.captureDaily("dedupe_test") }
    precondition(pending.count == 1)
    pending[0](false); Telemetry.captureDaily("dedupe_test")
    precondition(pending.count == 2)
    pending[1](true); Telemetry.captureDaily("dedupe_test")
    precondition(pending.count == 2)
    Telemetry.store.removeObject(forKey: "sent-dedupe_test")
    // Product ID: real 0x8103 reply from Buds 3 ("00 14 3C 06").
    feed2(l, [0xAA, 0x0B, 0, 0, 0x03, 0x81, 0x04, 0x04, 0x00, 0x00, 0x14, 0x3C, 0x06])
    precondition(l.productID == "063C14")
    // Failure reporting: no device paired → reason sent once; update compare.
    var reasons: [String] = []
    let f = BudsLink(); f.deviceProvider = { nil }; f.onFailure = { r, _ in reasons.append(r) }
    f.ensureOpen()
    precondition(reasons.allSatisfy { $0 == "no_compatible_device" })
    precondition(Updater.isNewer("0.3.1", than: "0.3.0") && Updater.isNewer("v0.10.0", than: "0.9.9"))
    precondition(!Updater.isNewer("0.3.0", than: "0.3.0") && !Updater.isNewer("0.2.9", than: "0.3"))
    // Crash parsing keeps only BudsDeck frames and drops path-like tokens.
    let ips = #"{"app_name":"BudsDeck","app_version":"0.3.0","bug_type":"309"}"# + "\n" + #"""
    {"exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP"},"termination":{"indicator":"Trace/BPT trap: 5"},
     "faultingThread":0,"usedImages":[{"name":"libswiftCore.dylib"},{"name":"BudsDeck"}],
     "threads":[{"frames":[{"imageIndex":0,"symbol":"swift_fatalError"},
                           {"imageIndex":1,"symbol":"BudsLink.handle(_:_:) /Users/alex/BudsDeck.swift"},
                           {"imageIndex":1,"symbol":"main"}]}]}
    """#
    let crash = CrashReporter.parse(ips, date: Date())!
    precondition(crash.type == "EXC_BREAKPOINT" && crash.appVersion == "0.3.0")
    precondition(crash.frames == ["BudsLink.handle(_:_:)", "main"])
    precondition(!CrashReporter.summary(crash).contains("/Users"))
    let report = ProblemReport.url(budsName: "Alex's OnePlus Buds 3", productID: "063C14", lastFailure: "timeout", lastCrash: nil).absoluteString
    precondition(!report.contains("Alex") && report.contains("063C14"))
    // Mic routing: Auto = Mac mic, buds on calls; lid closed never picks the dead built-in mic.
    let bt = MicRouter.Device(id: 7, transport: kAudioDeviceTransportTypeBluetooth, hasInput: true)
    let mac = MicRouter.Device(id: 2, transport: kAudioDeviceTransportTypeBuiltIn, hasInput: true)
    let speaker = MicRouter.Device(id: 3, transport: kAudioDeviceTransportTypeBuiltIn, hasInput: false)
    let usb = MicRouter.Device(id: 4, transport: kAudioDeviceTransportTypeUSB, hasInput: true)
    let all = [speaker, bt, mac, usb]
    func st(_ m: MicRouter.Mode, call: Bool = false, lid: Bool = false, picked: Bool = false) -> MicRouter.State {
        .init(mode: m, inCall: call, lidClosed: lid, userPickedBuds: picked)
    }
    precondition(MicRouter.target(current: bt, devices: all, preferred: nil, st(.auto)) == 2)
    precondition(MicRouter.target(current: bt, devices: all, preferred: 4, st(.auto)) == 4)          // previous USB mic wins
    precondition(MicRouter.target(current: mac, devices: all, preferred: nil, st(.auto, call: true)) == 7)
    precondition(MicRouter.target(current: bt, devices: all, preferred: nil, st(.auto, call: true)) == nil)
    precondition(MicRouter.target(current: bt, devices: all, preferred: nil, st(.auto, picked: true)) == nil)
    precondition(MicRouter.target(current: bt, devices: all, preferred: nil, st(.auto, lid: true)) == nil)
    precondition(MicRouter.target(current: bt, devices: all, preferred: 4, st(.auto, lid: true)) == 4)
    precondition(MicRouter.target(current: bt, devices: all, preferred: nil, st(.mac, call: true)) == 2)
    precondition(MicRouter.target(current: mac, devices: all, preferred: nil, st(.buds)) == 7)
    precondition(MicRouter.target(current: usb, devices: all, preferred: nil, st(.auto)) == nil)
    precondition(MicRouter.target(current: bt, devices: [speaker, bt], preferred: nil, st(.auto)) == nil)  // Mac mini
    precondition(MicRouter.isCallApp("us.zoom.xos") && MicRouter.isCallApp("com.microsoft.teams2"))
    precondition(!MicRouter.isCallApp("com.electron.wispr-flow.helper") && !MicRouter.isCallApp("com.google.Chrome.helper"))
    Telemetry.enabled = false; precondition(!Telemetry.enabled)
    l.store.removePersistentDomain(forName: "budsdeck.selftest")
    print("selftest ok"); exit(0)
}

// `BudsDeck --probe [auto|gatt|rfcomm]`: connect, print what the buds report, exit. Diagnostics for
// a model that fails to connect. `auto` is the app's own path: RFCOMM, then GATT after a 10 s timeout.
// Launch it through LaunchServices: an RFCOMM open from a Terminal-launched process never reaches
// bluetoothd (measured), so use `open -n -W --stdout out.txt BudsDeck.app --args --probe auto`.
if let i = CommandLine.arguments.firstIndex(of: "--probe") {
    let mode = CommandLine.arguments.dropFirst(i + 1).first ?? "auto"
    let l = BudsLink()
    l.store = UserDefaults(suiteName: "budsdeck.probe")!   // never touch the app's own transport memory
    l.store.removePersistentDomain(forName: "budsdeck.probe")
    l.forcedTransport = mode == "auto" ? nil : mode
    l.onFailure = { r, x in print("failure:", r, x) }
    l.refresh()
    RunLoop.main.run(until: Date().addingTimeInterval(mode == "auto" ? 17 : 6))
    print("transport:", l.viaGATT ? "gatt" : (l.channel?.isOpen() == true ? "rfcomm" : "none"),
          "| product:", l.productID ?? "-", "| battery:", l.battery.mapValues(\.level), "| mode bit:", l.mode.map(String.init) ?? "-",
          "| error:", l.lastError ?? "-")
    exit(l.productID == nil ? 1 : 0)
}

// `BudsDeck --crash-test`: crash on purpose, to exercise crash reporting end to end.
if CommandLine.arguments.contains("--crash-test") { fatalError("BudsDeck crash test") }

BudsDeckApp.main()
