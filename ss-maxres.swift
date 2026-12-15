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
//   SS_SETTLE_SECONDS  wait after the display appears before acting (default 2)

import AppKit
import CoreGraphics
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

let env = ProcessInfo.processInfo.environment
let matchPattern = env["SS_DISPLAY_MATCH"] ?? "Screen Sharing|Virtual"
let enableDynamic = env["SS_ENABLE_DYNAMIC"] != "0"
let settleSeconds = Double(env["SS_SETTLE_SECONDS"] ?? "") ?? 2.0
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
var handled = Set<CGDirectDisplayID>()
var pendingScan: DispatchWorkItem?

func scan() {
    let online = Set(onlineDisplays())
    handled.formIntersection(online)  // forget displays that went away so a reconnect re-triggers
    for id in online where !handled.contains(id) && isTarget(id) {
        handled.insert(id)
        log("screen sharing display appeared: \(displayName(id)) (\(id))")
        handle(id)
    }
}

func scheduleScan() {
    pendingScan?.cancel()
    let work = DispatchWorkItem { scan() }
    pendingScan = work
    DispatchQueue.main.asyncAfter(deadline: .now() + settleSeconds, execute: work)
}

func cmdWatch() {
    log("watching for displays matching \"\(matchPattern)\" (dynamic step: \(enableDynamic ? "on" : "off"))")
    CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
        if flags.contains(.beginConfigurationFlag) { return }
        DispatchQueue.main.async { scheduleScan() }
    }, nil)
    Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in scan() }
    scheduleScan()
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
