// ss-maxres — runs on the Mac being screen-shared INTO.
//
// When a Screen Sharing (High Performance) session creates its virtual display, set that
// display to the resolution chosen in `ss-maxres setup` (default: the largest it offers) and
// turn on Dynamic Resolution for it -- the same SkyLight call System Settings > Displays makes
// (SLSDisplaySetDynamicGeometryEnabled). When the session ends, put this Mac's own displays
// back the way setup says (default: the resolution they had before the session).
//
// Usage:
//   ss-maxres setup     choose the resolution and other options interactively
//   ss-maxres config    print the settings in effect
//   ss-maxres list      print every online display and its modes (diagnostics)
//   ss-maxres apply     apply the settings to a session display that is online now
//   ss-maxres restore   put this Mac's own displays back now, as after a disconnect
//   ss-maxres watch     stay running and act on connect/disconnect (what the LaunchAgent runs)
//
// Settings live in ~/Library/Application Support/ss-maxres/config.json and are re-read every
// time they are needed, so changes apply without restarting the agent. These environment
// variables override them (handy for testing): SS_DISPLAY_MATCH, SS_ENABLE_DYNAMIC=0 (leave
// dynamic resolution alone), SS_SETTLE_SECONDS, SS_GUARD_SECONDS, SS_RESTORE=0. SS_DIR moves the
// settings folder.

import AppKit
import CoreGraphics
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

let env = ProcessInfo.processInfo.environment
let supportDir = env["SS_DIR"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/ss-maxres")
let configURL = supportDir.appendingPathComponent("config.json")
let stateURL = supportDir.appendingPathComponent("state.json")
let guardInterval = 3.0
let defaultMatch = "Screen Sharing|Virtual"

let timestamp = ISO8601DateFormatter()
func log(_ s: String) { print("\(timestamp.string(from: Date())) \(s)") }

// MARK: - Settings and saved state

struct DisplayRestore: Codable, Equatable {
    var name: String
    var resolution: String  // "previous" or a size
}

struct Config: Codable {
    var enabled: Bool?
    var resolution: String?       // "max", "leave", or a size: "2560x1440", "2560x1440 HiDPI", "2560x1440 standard"
    var dynamic: String?          // "on", "off", "leave"
    var afterDisconnect: String?  // "previous", "none", "custom"
    var restoreDisplays: [String: DisplayRestore]?  // for "custom", keyed by displayKey()
    var settleSeconds: Double?
    var guardSeconds: Double?
    var displayMatch: String?
}

var configWarned = false
func loadConfig() -> Config {
    guard let data = try? Data(contentsOf: configURL) else { return Config() }
    do { return try JSONDecoder().decode(Config.self, from: data) } catch {
        if !configWarned { log("can't read \(configURL.path): \(error); using defaults"); configWarned = true }
        return Config()
    }
}

/// The settings in effect: an environment variable, else config.json, else the default.
struct Settings {
    let enabled: Bool, resolution: String, dynamic: String, afterDisconnect: String
    let restoreDisplays: [String: DisplayRestore]
    let settleSeconds: Double, guardSeconds: Double, displayMatch: String

    init(_ c: Config = loadConfig()) {
        enabled = c.enabled ?? true
        resolution = c.resolution ?? "max"
        dynamic = env["SS_ENABLE_DYNAMIC"] == "0" ? "leave" : (c.dynamic ?? "on")
        afterDisconnect = env["SS_RESTORE"] == "0" ? "none" : (c.afterDisconnect ?? "previous")
        restoreDisplays = c.restoreDisplays ?? [:]
        settleSeconds = Double(env["SS_SETTLE_SECONDS"] ?? "") ?? c.settleSeconds ?? 5
        guardSeconds = Double(env["SS_GUARD_SECONDS"] ?? "") ?? c.guardSeconds ?? 60
        displayMatch = env["SS_DISPLAY_MATCH"] ?? c.displayMatch ?? defaultMatch
    }
}

struct ModeSpec: Codable, Equatable {
    var width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, refresh: Double

    init(_ m: CGDisplayMode) {
        width = m.width; height = m.height; pixelWidth = m.pixelWidth; pixelHeight = m.pixelHeight
        refresh = m.refreshRate  // exact, so 59.94 Hz and 60 Hz stay distinct
    }
    var hidpi: Bool { pixelWidth > width }
    /// How setup stores this mode as a resolution choice.
    var setting: String { "\(width)x\(height) \(hidpi ? "HiDPI" : "standard")" }
    var text: String { "\(width)x\(height)\(hidpi ? " HiDPI" : "") (pixels \(pixelWidth)x\(pixelHeight))" }
    func matches(_ m: CGDisplayMode, refresh r: Bool = true) -> Bool {
        m.width == width && m.height == height && m.pixelWidth == pixelWidth &&
            m.pixelHeight == pixelHeight && (!r || abs(m.refreshRate - refresh) < 0.01)
    }
}

struct SavedDisplay: Codable, Equatable {
    var name: String
    var mode: ModeSpec
}

/// Written by the agent, read by the commands.
struct State: Codable {
    var baseline: [String: SavedDisplay]?  // this Mac's displays before the last session, by displayKey()
    var sessionModes: [ModeSpec]?          // what the last session display offered, for setup
    var sessionModesSeen: Date?
}

func loadState() -> State {
    guard let d = try? Data(contentsOf: stateURL), let s = try? JSONDecoder().decode(State.self, from: d)
    else { return State() }
    return s
}

func save<T: Encodable>(_ value: T, to url: URL) throws {
    try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
    let e = JSONEncoder()
    e.outputFormatting = [.prettyPrinted, .sortedKeys]
    try e.encode(value).write(to: url, options: .atomic)
}

// MARK: - Display helpers

func onlineDisplays() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    CGGetOnlineDisplayList(0, nil, &count)
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetOnlineDisplayList(count, &ids, &count)
    return Array(ids.prefix(Int(count)))
}

func displayName(_ id: CGDirectDisplayID) -> String {
    for screen in NSScreen.screens {
        if let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
           n.uint32Value == id {
            return screen.localizedName
        }
    }
    return "Display \(id)"
}

/// Identifies a physical display across reboots and reconnects. Many displays report serial
/// number 0, so then the display ID is added to keep two identical monitors apart.
func displayKey(_ id: CGDirectDisplayID) -> String {
    let serial = CGDisplaySerialNumber(id)
    return "\(CGDisplayVendorNumber(id))-\(CGDisplayModelNumber(id))-\(serial)" + (serial == 0 ? "-\(id)" : "")
}

func isTarget(_ id: CGDirectDisplayID, _ pattern: String) -> Bool {
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return false }
    let name = displayName(id)
    return re.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
}

func allModes(_ id: CGDirectDisplayID) -> [CGDisplayMode] {
    let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
    return (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
}

func usableModes(_ id: CGDirectDisplayID) -> [CGDisplayMode] {
    allModes(id).filter { $0.isUsableForDesktopGUI() }
}

func sameMode(_ a: CGDisplayMode, _ b: CGDisplayMode, refresh: Bool = true) -> Bool {
    a.width == b.width && a.height == b.height && a.pixelWidth == b.pixelWidth &&
        a.pixelHeight == b.pixelHeight && (!refresh || abs(a.refreshRate - b.refreshRate) < 0.01)
}

func describe(_ m: CGDisplayMode) -> String {
    let hidpi = m.pixelWidth > m.width ? " HiDPI" : ""
    return "\(m.width)x\(m.height) (pixels \(m.pixelWidth)x\(m.pixelHeight))\(hidpi) @\(Int(m.refreshRate))Hz"
}

/// Ordering for "bigger": larger "looks like" size (what System Settings lists), then more
/// backing pixels, then higher refresh rate.
func modeLess(_ a: CGDisplayMode, _ b: CGDisplayMode) -> Bool {
    let pa = a.width * a.height, pb = b.width * b.height
    if pa != pb { return pa < pb }
    let xa = a.pixelWidth * a.pixelHeight, xb = b.pixelWidth * b.pixelHeight
    if xa != xb { return xa < xb }
    return a.refreshRate < b.refreshRate
}

func bestMode(_ id: CGDirectDisplayID) -> CGDisplayMode? { usableModes(id).max(by: modeLess) }

/// One entry per size and pixel density (best refresh rate kept), largest first.
func distinct(_ specs: [ModeSpec]) -> [ModeSpec] {
    var best = [String: ModeSpec]()
    for s in specs {
        let k = "\(s.width)x\(s.height)/\(s.pixelWidth)x\(s.pixelHeight)"
        if let b = best[k], b.refresh >= s.refresh { continue }
        best[k] = s
    }
    return best.values.sorted { a, b in
        let pa = a.width * a.height, pb = b.width * b.height
        return pa != pb ? pa > pb : a.pixelWidth * a.pixelHeight > b.pixelWidth * b.pixelHeight
    }
}

func distinctModes(_ id: CGDirectDisplayID) -> [ModeSpec] { distinct(usableModes(id).map { ModeSpec($0) }) }

/// "2560x1440", "2560x1440 HiDPI" or "2560x1440 standard". hidpi nil means either.
func parseSize(_ s: String) -> (width: Int, height: Int, hidpi: Bool?)? {
    var str = s.lowercased().replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "×", with: "x")
    var hidpi: Bool?
    if str.hasSuffix("hidpi") { hidpi = true; str.removeLast(5) }
    else if str.hasSuffix("standard") { hidpi = false; str.removeLast(8) }
    let wh = str.split(separator: "x")
    guard wh.count == 2, let w = Int(wh[0]), let h = Int(wh[1]), w > 0, h > 0 else { return nil }
    return (w, h, hidpi)
}

func normalizedSize(_ s: String) -> String? {
    guard let p = parseSize(s) else { return nil }
    return "\(p.width)x\(p.height)" + (p.hidpi == true ? " HiDPI" : p.hidpi == false ? " standard" : "")
}

/// The mode for a resolution setting ("max" or a size): an exact match, else the same size at
/// the other density, else the largest mode that fits inside it, else the max. The note says
/// what was substituted, if anything.
func pickMode(_ id: CGDirectDisplayID, _ setting: String) -> (mode: CGDisplayMode, note: String?)? {
    let modes = usableModes(id)
    guard let max = modes.max(by: modeLess) else { return nil }
    if setting == "max" { return (max, nil) }
    guard let want = parseSize(setting) else { return (max, "can't read resolution \"\(setting)\"; using max") }
    let same = modes.filter { $0.width == want.width && $0.height == want.height }
    if let m = same.filter({ want.hidpi == nil || ($0.pixelWidth > $0.width) == want.hidpi }).max(by: modeLess) {
        return (m, nil)
    }
    if let m = same.max(by: modeLess) { return (m, "\(setting) not offered; using \(describe(m))") }
    if let m = modes.filter({ $0.width <= want.width && $0.height <= want.height }).max(by: modeLess) {
        return (m, "\(setting) not offered; using the largest that fits, \(describe(m))")
    }
    return (max, "nothing as small as \(setting) is offered; using max")
}

@discardableResult
func setMode(_ id: CGDirectDisplayID, _ mode: CGDisplayMode, label: String) -> Bool {
    let name = displayName(id)
    var cfg: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&cfg) == .success else { log("[\(name)] begin config failed"); return false }
    CGConfigureDisplayWithDisplayMode(cfg, id, mode, nil)
    let err = CGCompleteDisplayConfiguration(cfg, .permanently)
    log("[\(name)] \(label) \(describe(mode)) -> \(err == .success ? "ok" : "error \(err.rawValue)")")
    return err == .success
}

func applyResolution(_ id: CGDirectDisplayID, _ s: Settings) {
    guard s.resolution != "leave" else { return }
    let name = displayName(id)
    guard let pick = pickMode(id, s.resolution) else { log("[\(name)] no usable modes"); return }
    if let note = pick.note { log("[\(name)] \(note)") }
    if let cur = CGDisplayCopyDisplayMode(id) {
        log("[\(name)] current: \(describe(cur))")
        if sameMode(cur, pick.mode, refresh: false) { log("[\(name)] already at \(s.resolution)"); return }
    }
    setMode(id, pick.mode, label: "set")
}

// MARK: - Dynamic Resolution (private SkyLight API used by System Settings > Displays)

typealias DGQuery = @convention(c) (UInt32) -> Bool
typealias DGSet = @convention(c) (UInt32, Bool) -> Int32

let skylight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
func sym<T>(_ name: String, _: T.Type) -> T? {
    dlsym(skylight, name).map { unsafeBitCast($0, to: T.self) }
}
let dgSupported = sym("SLSDisplaySupportsDynamicGeometry", DGQuery.self)
let dgEnabled = sym("SLSDisplayIsDynamicGeometryEnabled", DGQuery.self)
let dgSetEnabled = sym("SLSDisplaySetDynamicGeometryEnabled", DGSet.self)

func dynamicStatus(_ id: CGDirectDisplayID) -> String {
    guard let sup = dgSupported, let ena = dgEnabled else { return "dynamic: API unavailable" }
    return sup(id) ? "dynamic: supported, \(ena(id) ? "ON" : "off")" : "dynamic: not supported"
}

/// Whether dynamic resolution can be read and switched for this display.
func dynamicWorks(_ id: CGDirectDisplayID) -> Bool {
    guard let sup = dgSupported, dgEnabled != nil, dgSetEnabled != nil else { return false }
    return sup(id)
}

func applyDynamic(_ id: CGDirectDisplayID, _ s: Settings) {
    guard s.dynamic != "leave" else { return }
    let name = displayName(id), want = s.dynamic == "on"
    guard let sup = dgSupported, let ena = dgEnabled, let set = dgSetEnabled else {
        log("[\(name)] dynamic resolution API not found in SkyLight on this macOS")
        return
    }
    guard sup(id) else { log("[\(name)] display does not support dynamic resolution"); return }
    if ena(id) == want { log("[\(name)] dynamic resolution already \(want ? "on" : "off")"); return }
    let rc = set(id, want)
    log("[\(name)] dynamic resolution \(want ? "on" : "off") -> rc \(rc), now \(ena(id) ? "ON" : "off")")
    if let cur = CGDisplayCopyDisplayMode(id) { log("[\(name)] mode after: \(describe(cur))") }
}

func handle(_ id: CGDirectDisplayID, _ s: Settings) {
    // Turning dynamic resolution on resizes the display, so set the mode first; turning it
    // off first keeps it from overriding the mode just set.
    if s.dynamic == "off" {
        applyDynamic(id, s); applyResolution(id, s)
    } else {
        applyResolution(id, s); applyDynamic(id, s)
    }
}

/// Why the session display is no longer how handle() left it, or nil if it still is. While
/// dynamic resolution is on the mode follows the client window, so the mode is not checked.
func drift(_ id: CGDirectDisplayID, _ s: Settings) -> String? {
    let dynOn = dynamicWorks(id) && dgEnabled!(id)
    if s.dynamic != "leave" && dynamicWorks(id) && dynOn != (s.dynamic == "on") {
        return "dynamic resolution is \(dynOn ? "on" : "off")"
    }
    if dynOn { return nil }
    guard s.resolution != "leave", let pick = pickMode(id, s.resolution),
          let cur = CGDisplayCopyDisplayMode(id) else { return nil }
    return sameMode(cur, pick.mode, refresh: false) ? nil : "mode is \(describe(cur)), not \(describe(pick.mode))"
}

/// What to set on this Mac's own displays after a session ends.
func restorePlan(_ s: Settings, after: String, saved: State) -> [(CGDirectDisplayID, CGDisplayMode)] {
    guard after != "none" else { return [] }
    var plan: [(CGDirectDisplayID, CGDisplayMode)] = []
    for id in onlineDisplays() where !isTarget(id, s.displayMatch) {
        let key = displayKey(id)
        var setting = "previous"
        if after == "custom", let r = s.restoreDisplays[key] { setting = r.resolution }
        let mode: CGDisplayMode?
        if setting == "previous" {
            guard let want = saved.baseline?[key]?.mode else { continue }
            if let cur = CGDisplayCopyDisplayMode(id), want.matches(cur) { continue }
            let usable = usableModes(id)
            mode = usable.first { want.matches($0) } ?? usable.first { want.matches($0, refresh: false) }
        } else {
            mode = pickMode(id, setting)?.mode
        }
        if let mode, let cur = CGDisplayCopyDisplayMode(id),
           !sameMode(cur, mode, refresh: setting == "previous") {
            plan.append((id, mode))
        }
    }
    return plan
}

// MARK: - Commands

func cmdList() {
    let s = Settings()
    for id in onlineDisplays() {
        let mark = isTarget(id, s.displayMatch) ? "  <-- matches \"\(s.displayMatch)\"" : ""
        print("Display \(id): \(displayName(id))\(mark)")
        print("  \(dynamicStatus(id))")
        if let cur = CGDisplayCopyDisplayMode(id) { print("  current: \(describe(cur))") }
        if let b = bestMode(id) { print("  max:     \(describe(b))") }
        for m in usableModes(id) { print("    \(describe(m))") }
    }
}

func cmdApply() {
    let s = Settings()
    let targets = onlineDisplays().filter { isTarget($0, s.displayMatch) }
    if targets.isEmpty { log("no display matching \"\(s.displayMatch)\" is online") }
    targets.forEach { handle($0, s) }
}

func cmdRestore() {
    let s = Settings()
    // "none" means "don't do it automatically"; asking for it by hand means restore the previous.
    let plan = restorePlan(s, after: s.afterDisconnect == "none" ? "previous" : s.afterDisconnect, saved: loadState())
    if plan.isEmpty { print("Nothing to change: this Mac's displays already match, or no earlier resolution is saved.") }
    for (id, mode) in plan { setMode(id, mode, label: "restore") }
}

func fmt(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(v) }

func resolutionLabel(_ r: String) -> String {
    switch r {
    case "max": return "max (largest available)"
    case "leave": return "leave unchanged"
    default: return r
    }
}

func dynamicLabel(_ d: String) -> String {
    switch d {
    case "on": return "on (follows the viewer window)"
    case "off": return "off (fixed resolution)"
    default: return "leave unchanged"
    }
}

func afterLabel(_ after: String, _ displays: [String: DisplayRestore]) -> String {
    switch after {
    case "previous": return "restore the resolution from before the session"
    case "none": return "leave it as the session left it"
    default:
        let parts = displays.values.sorted { $0.name < $1.name }.map {
            "\($0.name) -> \($0.resolution == "previous" ? "previous" : $0.resolution)"
        }
        return parts.isEmpty ? "custom (no displays picked; acts like previous)" : "custom: " + parts.joined(separator: ", ")
    }
}

func cmdConfig() {
    let s = Settings()
    let exists = FileManager.default.fileExists(atPath: configURL.path)
    print("Settings file: \(configURL.path)\(exists ? "" : " (not created; all defaults)")")
    print("  Agent:               \(s.enabled ? "on" : "off (paused)")")
    print("  Session resolution:  \(resolutionLabel(s.resolution))")
    print("  Dynamic resolution:  \(dynamicLabel(s.dynamic))")
    print("  After disconnect:    \(afterLabel(s.afterDisconnect, s.restoreDisplays))")
    print("  Wait before acting:  \(fmt(s.settleSeconds)) s")
    print("  Re-check window:     \(fmt(s.guardSeconds)) s")
    print("  Display name match:  \(s.displayMatch)")
    let saved = loadState()
    if let b = saved.baseline, !b.isEmpty {
        print("Resolution of this Mac's displays before a session (used to restore):")
        for d in b.values.sorted(by: { $0.name < $1.name }) { print("  \(d.name): \(d.mode.text) @\(fmt(d.mode.refresh))Hz") }
    }
}

// Interactive setup.

func prompt(_ q: String) -> String? {
    print(q, terminator: "")
    fflush(stdout)
    return readLine()?.trimmingCharacters(in: .whitespaces)
}

/// Numbered menu. With sizes: true, a typed size such as 2560x1440 is accepted too.
func choose(_ title: String, _ options: [(value: String, label: String)], current: String?, sizes: Bool = false) -> String? {
    print("\n\(title):")
    for (i, o) in options.enumerated() {
        print("  \(String(i + 1).leftPad(2))) \(o.label)\(o.value == current ? "   <- current" : "")")
    }
    if sizes { print("  …or type a size, e.g. 2560x1440, 2560x1440 HiDPI or 2560x1440 standard") }
    while true {
        guard let a = prompt("Choose (Enter to go back): "), !a.isEmpty else { return nil }
        if let n = Int(a), (1...options.count).contains(n) { return options[n - 1].value }
        if sizes, let size = normalizedSize(a) { return size }
        print(sizes ? "Pick a number from the list or type WIDTHxHEIGHT." : "Pick a number from the list.")
    }
}

extension String {
    func leftPad(_ n: Int) -> String { count >= n ? self : String(repeating: " ", count: n - count) + self }
}

func chooseSessionResolution(_ c: Config) -> String? {
    let s = Settings(c)
    var modes: [ModeSpec] = []
    if let id = onlineDisplays().first(where: { isTarget($0, s.displayMatch) }) {
        modes = distinctModes(id)
        print("\nResolutions offered by the session display connected now (\(displayName(id))).")
    } else if let saved = loadState().sessionModes, !saved.isEmpty {
        modes = saved
        let when = loadState().sessionModesSeen.map {
            DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short)
        } ?? "earlier"
        print("\nResolutions the session display offered last time (\(when)). They depend on the viewing")
        print("Mac, so a different one may offer others; if yours isn't offered, the closest smaller one is used.")
    } else {
        print("\nNo session has been seen yet, so there is no list to pick from. Connect with High Performance")
        print("Screen Sharing and run setup again to see the real list, or type a size.")
    }
    var options: [(value: String, label: String)] = [("max", "max: the largest available (default)")]
    options += modes.map { ($0.setting, $0.text) }
    options.append(("leave", "leave: don't change the resolution"))
    return choose("Session resolution", options, current: c.resolution ?? "max", sizes: true)
}

func chooseAfterDisconnect(_ c: inout Config) {
    guard let v = choose("After the session disconnects, this Mac's own displays should", [
        ("previous", "go back to the resolution they had before the session (default)"),
        ("none", "stay as they are"),
        ("custom", "switch to a resolution I pick for each display"),
    ], current: c.afterDisconnect ?? "previous") else { return }
    c.afterDisconnect = v
    guard v == "custom" else { return }

    let s = Settings(c)
    var displays = [String: (name: String, id: CGDirectDisplayID?)]()
    for (k, d) in loadState().baseline ?? [:] { displays[k] = (d.name, nil) }
    for id in onlineDisplays() where !isTarget(id, s.displayMatch) { displays[displayKey(id)] = (displayName(id), id) }
    if displays.isEmpty { print("No displays of this Mac are online or remembered yet."); return }

    var map = c.restoreDisplays ?? [:]
    for (key, d) in displays.sorted(by: { $0.value.name < $1.value.name }) {
        if d.id == nil { print("\n\(d.name) is not connected now, so only typed sizes are possible.") }
        var options: [(value: String, label: String)] = [("previous", "previous: the resolution it had before the session")]
        options += (d.id.map { distinctModes($0) } ?? []).map { ($0.setting, $0.text) }
        if let r = choose("After disconnect, \(d.name) should use", options,
                          current: map[key]?.resolution ?? "previous", sizes: true) {
            map[key] = DisplayRestore(name: d.name, resolution: r)
        }
    }
    c.restoreDisplays = map
}

func askSeconds(_ q: String, _ current: Double) -> Double? {
    while true {
        guard let a = prompt("\(q) [\(fmt(current))]: "), !a.isEmpty else { return nil }
        if let v = Double(a), v >= 0, v <= 3600 { return v }
        print("Enter a number of seconds (0–3600).")
    }
}

func cmdSetup() {
    var c = loadConfig()
    while true {
        let s = Settings(c)
        print("""

        ss-maxres setup

          1) Session resolution    \(resolutionLabel(c.resolution ?? "max"))
          2) Dynamic resolution    \(dynamicLabel(c.dynamic ?? "on"))
          3) After disconnect      \(afterLabel(c.afterDisconnect ?? "previous", c.restoreDisplays ?? [:]))
          4) Wait before acting    \(fmt(c.settleSeconds ?? 5)) s after the session display appears
          5) Re-check window       \(fmt(c.guardSeconds ?? 60)) s (re-apply if macOS undoes it; 0 = off)
          6) Display name match    \(c.displayMatch ?? defaultMatch)
          7) Agent                 \(s.enabled ? "on" : "off (paused: does nothing on connect or disconnect)")

          s) save and exit    q) exit without saving    d) reset everything to defaults
        """)
        guard let a = prompt("Choose: ") else { print(""); return }
        switch a.lowercased() {
        case "1":
            if let r = chooseSessionResolution(c) {
                c.resolution = r
                if r != "max" && r != "leave" && (c.dynamic ?? "on") == "on" {
                    print("Note: with dynamic resolution on, macOS resizes the display to fit the viewer window, so")
                    print("this size only holds until it does. Set 2) to off to keep it fixed.")
                }
            }
        case "2":
            if let v = choose("Dynamic resolution for the session display", [
                ("on", "on: the display follows the viewer window's size (default)"),
                ("off", "off: keep the chosen resolution fixed"),
                ("leave", "leave: don't change the setting"),
            ], current: c.dynamic ?? "on") { c.dynamic = v }
        case "3": chooseAfterDisconnect(&c)
        case "4": if let v = askSeconds("Seconds to wait after the session display appears", c.settleSeconds ?? 5) { c.settleSeconds = v }
        case "5": if let v = askSeconds("Seconds to keep re-checking after acting", c.guardSeconds ?? 60) { c.guardSeconds = v }
        case "6":
            if let p = prompt("Regex matched against display names [\(c.displayMatch ?? defaultMatch)]: "), !p.isEmpty {
                if (try? NSRegularExpression(pattern: p)) != nil { c.displayMatch = p } else { print("Not a valid regex.") }
            }
        case "7": c.enabled = !s.enabled
        case "d":
            c = Config()
            print("Back to defaults (press s to save).")
        case "q": return
        case "s":
            do { try save(c, to: configURL) } catch { print("Couldn't save: \(error)"); continue }
            print("Saved to \(configURL.path). The agent uses it from the next connect; no restart needed.")
            let now = Settings(c)
            if now.enabled, let id = onlineDisplays().first(where: { isTarget($0, now.displayMatch) }),
               prompt("Apply it to the session connected now? [y/N]: ")?.lowercased() == "y" {
                handle(id, now)
            }
            return
        default: print("Pick 1–7, s, q or d.")
        }
    }
}

// MARK: - Watch mode
// React to display reconfiguration, with a slow poll as a backstop. A matching display is acted
// on once it has been online for settleSeconds, whichever path notices it, then re-checked for
// guardSeconds. When the last one goes away, this Mac's own displays are restored.

var handled = Set<CGDirectDisplayID>()
var firstSeen = [CGDirectDisplayID: Date]()
var session = [CGDirectDisplayID: Int]()  // bumped per connection; stops a stale guard loop
var sessionCounter = 0
var saved = loadState()
var lastReconfig = Date.distantPast
var restoreToken = 0
var restoreUntil = Date.distantPast

/// Remember this Mac's display modes, but only while no session display is online and the
/// configuration has been quiet for a few seconds, so changes macOS makes while a session
/// connects are not captured.
func updateBaseline(_ online: Set<CGDirectDisplayID>, _ s: Settings) {
    guard firstSeen.isEmpty, Date() > restoreUntil, Date().timeIntervalSince(lastReconfig) >= 5,
          !online.contains(where: { isTarget($0, s.displayMatch) }) else { return }
    var b = saved.baseline ?? [:]
    for id in online {
        if let m = CGDisplayCopyDisplayMode(id) { b[displayKey(id)] = SavedDisplay(name: displayName(id), mode: ModeSpec(m)) }
    }
    if b != saved.baseline {
        saved.baseline = b
        try? save(saved, to: stateURL)
    }
}

func recordSessionModes(_ id: CGDirectDisplayID) {
    saved.sessionModes = distinctModes(id)
    saved.sessionModesSeen = Date()
    try? save(saved, to: stateURL)
}

func scheduleRestore(_ s: Settings) {
    guard s.enabled, s.afterDisconnect != "none" else { return }
    restoreToken += 1
    let token = restoreToken
    let until = Date().addingTimeInterval(s.settleSeconds + s.guardSeconds)
    restoreUntil = until
    log("session display gone; restoring this Mac's displays in \(fmt(s.settleSeconds))s")
    DispatchQueue.main.asyncAfter(deadline: .now() + s.settleSeconds) { restore(token, until: until) }
}

func restore(_ token: Int, until: Date) {
    let s = Settings()
    guard token == restoreToken, s.enabled, !onlineDisplays().contains(where: { isTarget($0, s.displayMatch) })
    else { restoreUntil = .distantPast; return }
    for (id, mode) in restorePlan(s, after: s.afterDisconnect, saved: saved) { setMode(id, mode, label: "restore") }
    if Date() < until {
        DispatchQueue.main.asyncAfter(deadline: .now() + guardInterval) { restore(token, until: until) }
    } else {
        restoreUntil = .distantPast
    }
}

func scan() {
    let s = Settings()
    let online = Set(onlineDisplays())
    handled.formIntersection(online)  // forget displays that went away so a reconnect re-triggers
    let ended = firstSeen.keys.contains { !online.contains($0) }
    firstSeen = firstSeen.filter { online.contains($0.key) }
    session = session.filter { online.contains($0.key) }
    if ended && firstSeen.isEmpty { scheduleRestore(s) }
    updateBaseline(online, s)

    for id in online where !handled.contains(id) && isTarget(id, s.displayMatch) {
        let now = Date()
        if firstSeen[id] == nil {
            firstSeen[id] = now
            log("screen sharing display appeared: \(displayName(id)) (\(id)); acting in \(fmt(s.settleSeconds))s")
        }
        let wait = s.settleSeconds - now.timeIntervalSince(firstSeen[id]!)
        if wait > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { scan() }
            continue
        }
        handled.insert(id)
        recordSessionModes(id)
        guard s.enabled else { log("[\(displayName(id))] agent is off in setup; leaving it alone"); continue }
        handle(id, s)
        sessionCounter += 1
        session[id] = sessionCounter
        if s.guardSeconds > 0 {
            log("[\(displayName(id))] re-checking for \(fmt(s.guardSeconds))s")
            guardDisplay(id, session: sessionCounter, until: Date().addingTimeInterval(s.guardSeconds))
        }
    }
}

func guardDisplay(_ id: CGDirectDisplayID, session token: Int, until: Date) {
    DispatchQueue.main.asyncAfter(deadline: .now() + guardInterval) {
        let s = Settings()
        guard session[id] == token, s.enabled, onlineDisplays().contains(id) else { return }
        let name = displayName(id)
        if let why = drift(id, s) {
            log("[\(name)] \(why); re-applying")
            handle(id, s)
        }
        if Date() < until {
            guardDisplay(id, session: token, until: until)
        } else {
            log("[\(name)] re-check window over\(drift(id, s).map { "; still not applied: \($0)" } ?? ", settings held")")
        }
    }
}

func cmdWatch() {
    let s = Settings()
    log("watching for displays matching \"\(s.displayMatch)\" (resolution: \(s.resolution), dynamic: \(s.dynamic), "
        + "after disconnect: \(s.afterDisconnect), settle \(fmt(s.settleSeconds))s, re-check \(fmt(s.guardSeconds))s"
        + "\(s.enabled ? "" : ", AGENT OFF")); settings are re-read on every event")
    CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
        if flags.contains(.beginConfigurationFlag) { return }
        DispatchQueue.main.async { lastReconfig = Date(); scan() }
    }, nil)
    Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in scan() }
    scan()
    NSApplication.shared.run()
}

// NSApplication keeps NSScreen (display names) up to date; never show a Dock icon.
NSApplication.shared.setActivationPolicy(.prohibited)

switch CommandLine.arguments.dropFirst().first ?? "watch" {
case "setup": cmdSetup()
case "config": cmdConfig()
case "list": cmdList()
case "apply": cmdApply()
case "restore": cmdRestore()
case "watch": cmdWatch()
default:
    print("usage: ss-maxres [setup|config|list|apply|restore|watch]")
    exit(2)
}
