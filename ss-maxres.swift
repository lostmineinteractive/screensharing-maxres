// ss-maxres — runs on the Mac being screen-shared INTO.
//
// When a Screen Sharing (High Performance) session creates its virtual display,
// switch that display to its largest available mode, then turn on Dynamic
// Resolution for it -- the same SkyLight call System Settings > Displays makes
// (SLSDisplaySetDynamicGeometryEnabled). No UI scripting, no Accessibility permission.
//
// Usage:
//   ss-maxres list     print every online display and its modes (diagnostics)
//   ss-maxres apply    apply once to any matching display that is online now
//   ss-maxres watch    stay running and apply whenever a matching display appears (default)
//
// Environment:
//   SS_DISPLAY_MATCH   regex matched against display names (default "Screen Sharing|Virtual")
//   SS_ENABLE_DYNAMIC  "0" to skip the Dynamic Resolution step (default on)
//   SS_SETTLE_SECONDS  wait after the display appears before acting (default 5)
//   SS_GUARD_SECONDS   after acting, re-check every few seconds for this long and
//                      re-apply if macOS reverted it (default 60, 0 = off)
//   SS_RESTORE         "0" to leave the Mac's own displays alone after a disconnect
//                      (default: put them back to the modes they had before the session)

import AppKit
import CoreGraphics
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

let env = ProcessInfo.processInfo.environment
let matchPattern = env["SS_DISPLAY_MATCH"] ?? "Screen Sharing|Virtual"
let enableDynamic = env["SS_ENABLE_DYNAMIC"] != "0"
let settleSeconds = Double(env["SS_SETTLE_SECONDS"] ?? "") ?? 5.0
let guardSeconds = Double(env["SS_GUARD_SECONDS"] ?? "") ?? 60.0
let guardInterval = 3.0
let restoreAfter = env["SS_RESTORE"] != "0"
let matcher = try! NSRegularExpression(pattern: matchPattern, options: [.caseInsensitive])

func log(_ s: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    print("\(ts) \(s)")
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

func isTarget(_ id: CGDirectDisplayID) -> Bool {
    let name = displayName(id)
    return matcher.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
}

func allModes(_ id: CGDirectDisplayID) -> [CGDisplayMode] {
    let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
    return (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
}

func sameMode(_ a: CGDisplayMode, _ b: CGDisplayMode, refresh: Bool = true) -> Bool {
    a.width == b.width && a.height == b.height && a.pixelWidth == b.pixelWidth &&
        a.pixelHeight == b.pixelHeight && (!refresh || Int(a.refreshRate) == Int(b.refreshRate))
}

func describe(_ m: CGDisplayMode) -> String {
    let hidpi = m.pixelWidth > m.width ? " HiDPI" : ""
    return "\(m.width)x\(m.height) (pixels \(m.pixelWidth)x\(m.pixelHeight))\(hidpi) @\(Int(m.refreshRate))Hz"
}

/// "Maximum resolution" = largest "looks like" size (what System Settings lists),
/// tie-broken by more backing pixels, then higher refresh rate.
func bestMode(_ id: CGDirectDisplayID) -> CGDisplayMode? {
    allModes(id).filter { $0.isUsableForDesktopGUI() }.max { a, b in
        let pa = a.width * a.height, pb = b.width * b.height
        if pa != pb { return pa < pb }
        let xa = a.pixelWidth * a.pixelHeight, xb = b.pixelWidth * b.pixelHeight
        if xa != xb { return xa < xb }
        return a.refreshRate < b.refreshRate
    }
}

func setMaxMode(_ id: CGDirectDisplayID) {
    let name = displayName(id)
    guard let best = bestMode(id) else { log("[\(name)] no usable modes"); return }
    if let cur = CGDisplayCopyDisplayMode(id) {
        log("[\(name)] current: \(describe(cur))")
        if cur.width == best.width && cur.height == best.height && cur.pixelWidth == best.pixelWidth {
            log("[\(name)] already at max")
            return
        }
    }
    var cfg: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&cfg) == .success else { log("[\(name)] begin config failed"); return }
    CGConfigureDisplayWithDisplayMode(cfg, id, best, nil)
    let err = CGCompleteDisplayConfiguration(cfg, .permanently)
    log("[\(name)] set \(describe(best)) -> \(err == .success ? "ok" : "error \(err.rawValue)")")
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

func enableDynamicResolution(_ id: CGDirectDisplayID) {
    guard enableDynamic else { return }
    let name = displayName(id)
    guard let sup = dgSupported, let ena = dgEnabled, let set = dgSetEnabled else {
        log("[\(name)] dynamic resolution API not found in SkyLight on this macOS")
        return
    }
    guard sup(id) else { log("[\(name)] display does not support dynamic resolution"); return }
    if ena(id) { log("[\(name)] dynamic resolution already on"); return }
    let rc = set(id, true)
    log("[\(name)] enable dynamic resolution -> rc \(rc), now \(ena(id) ? "ON" : "still off")")
    if let cur = CGDisplayCopyDisplayMode(id) { log("[\(name)] mode after: \(describe(cur))") }
}

func handle(_ id: CGDirectDisplayID) {
    setMaxMode(id)
    enableDynamicResolution(id)
}

/// Why the display is no longer in the state handle() leaves it in, or nil if it still is.
/// Once dynamic resolution is on the mode follows the client window, so the mode is only
/// checked when dynamic resolution is off or unavailable.
func drift(_ id: CGDirectDisplayID) -> String? {
    if enableDynamic, let sup = dgSupported, let ena = dgEnabled, dgSetEnabled != nil, sup(id) {
        return ena(id) ? nil : "dynamic resolution is off"
    }
    guard let best = bestMode(id), let cur = CGDisplayCopyDisplayMode(id) else { return nil }
    if cur.width == best.width && cur.height == best.height && cur.pixelWidth == best.pixelWidth { return nil }
    return "mode is \(describe(cur)), not max"
}

// MARK: - Commands

func cmdList() {
    for id in onlineDisplays() {
        let mark = isTarget(id) ? "  <-- matches \"\(matchPattern)\"" : ""
        print("Display \(id): \(displayName(id))\(mark)")
        print("  \(dynamicStatus(id))")
        if let cur = CGDisplayCopyDisplayMode(id) { print("  current: \(describe(cur))") }
        if let b = bestMode(id) { print("  max:     \(describe(b))") }
        for m in allModes(id) where m.isUsableForDesktopGUI() { print("    \(describe(m))") }
    }
}

func cmdApply() {
    let targets = onlineDisplays().filter(isTarget)
    if targets.isEmpty { log("no display matching \"\(matchPattern)\" is online") }
    targets.forEach(handle)
}

// Watch mode: react to display reconfiguration, with a slow poll as a backstop.
// A matching display is acted on once it has been online for settleSeconds, whichever
// path (callback or poll) notices it, then guarded for guardSeconds.
var handled = Set<CGDirectDisplayID>()
var firstSeen = [CGDirectDisplayID: Date]()
var session = [CGDirectDisplayID: Int]()  // bumped per connection; stops a stale guard loop
var sessionCounter = 0

// The Mac's own displays' modes from before a session, restored after it ends. Only
// recorded while no session display is online and the configuration has been quiet for a
// few seconds, so the changes macOS makes while a session connects are not captured.
var baseline = [CGDirectDisplayID: CGDisplayMode]()
var lastReconfig = Date.distantPast
var restoreToken = 0
var restoreUntil = Date.distantPast

func updateBaseline(_ online: Set<CGDirectDisplayID>) {
    guard restoreAfter, firstSeen.isEmpty, Date() > restoreUntil,
          Date().timeIntervalSince(lastReconfig) >= 5, !online.contains(where: isTarget) else { return }
    for id in online { if let m = CGDisplayCopyDisplayMode(id) { baseline[id] = m } }
}

func scheduleRestore() {
    restoreToken += 1
    let token = restoreToken
    let until = Date().addingTimeInterval(settleSeconds + guardSeconds)
    restoreUntil = until
    log("session display gone; restoring this Mac's display modes in \(Int(settleSeconds))s")
    DispatchQueue.main.asyncAfter(deadline: .now() + settleSeconds) { restoreBaseline(token, until: until) }
}

func restoreBaseline(_ token: Int, until: Date) {
    let online = onlineDisplays()
    guard token == restoreToken, !online.contains(where: isTarget) else { restoreUntil = .distantPast; return }
    for id in online {
        guard let want = baseline[id], let cur = CGDisplayCopyDisplayMode(id), !sameMode(cur, want) else { continue }
        let usable = allModes(id).filter { $0.isUsableForDesktopGUI() }
        guard let mode = usable.first(where: { sameMode($0, want) }) ?? usable.first(where: { sameMode($0, want, refresh: false) })
        else { continue }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { continue }
        CGConfigureDisplayWithDisplayMode(cfg, id, mode, nil)
        let err = CGCompleteDisplayConfiguration(cfg, .permanently)
        log("[\(displayName(id))] restore \(describe(cur)) -> \(describe(mode)): \(err == .success ? "ok" : "error \(err.rawValue)")")
    }
    if Date() < until {
        DispatchQueue.main.asyncAfter(deadline: .now() + guardInterval) { restoreBaseline(token, until: until) }
    } else {
        restoreUntil = .distantPast
    }
}

func scan() {
    let online = Set(onlineDisplays())
    handled.formIntersection(online)  // forget displays that went away so a reconnect re-triggers
    let ended = firstSeen.keys.contains { !online.contains($0) }
    firstSeen = firstSeen.filter { online.contains($0.key) }
    if ended && firstSeen.isEmpty && restoreAfter && !baseline.isEmpty { scheduleRestore() }
    updateBaseline(online)
    session = session.filter { online.contains($0.key) }
    for id in online where !handled.contains(id) && isTarget(id) {
        let now = Date()
        if firstSeen[id] == nil {
            firstSeen[id] = now
            log("screen sharing display appeared: \(displayName(id)) (\(id)); acting in \(Int(settleSeconds))s")
        }
        let wait = settleSeconds - now.timeIntervalSince(firstSeen[id]!)
        if wait > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { scan() }
            continue
        }
        handled.insert(id)
        handle(id)
        sessionCounter += 1
        session[id] = sessionCounter
        if guardSeconds > 0 {
            log("[\(displayName(id))] guarding for \(Int(guardSeconds))s")
            guardDisplay(id, session: sessionCounter, until: Date().addingTimeInterval(guardSeconds))
        }
    }
}

func guardDisplay(_ id: CGDirectDisplayID, session token: Int, until: Date) {
    DispatchQueue.main.asyncAfter(deadline: .now() + guardInterval) {
        guard session[id] == token, onlineDisplays().contains(id) else { return }
        let name = displayName(id)
        if let why = drift(id) {
            log("[\(name)] \(why); re-applying")
            handle(id)
        }
        if Date() < until {
            guardDisplay(id, session: token, until: until)
        } else {
            log("[\(name)] guard window over\(drift(id).map { "; still not applied: \($0)" } ?? ", settings held")")
        }
    }
}

func cmdWatch() {
    log("watching for displays matching \"\(matchPattern)\" (dynamic step: \(enableDynamic ? "on" : "off"), settle \(Int(settleSeconds))s, guard \(Int(guardSeconds))s, restore after disconnect: \(restoreAfter ? "on" : "off"))")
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
case "list": cmdList()
case "apply": cmdApply()
case "watch": cmdWatch()
default:
    print("usage: ss-maxres [list|apply|watch]")
    exit(2)
}
