# screensharing-maxres

A small macOS agent for the Mac you **screen-share into**. When a High Performance
Screen Sharing session connects, it:

1. switches the **Screen Sharing Virtual Display** to its largest available mode, then
2. turns on **Dynamic resolution** for that display.

It does both directly, with no clicking in System Settings and no Accessibility permission. Dynamic
resolution is toggled with `SLSDisplaySetDynamicGeometryEnabled`, the private SkyLight
call that System Settings › Displays uses for its "Dynamic resolution" switch.

> Uses a private macOS API. Apple may change or remove it in a future release. If it
> goes away, the agent logs `API unavailable` and only sets the resolution.

## Install (on the host Mac)

```zsh
git clone https://github.com/lostmineinteractive/screensharing-maxres.git
cd screensharing-maxres
./install.sh
```

`install.sh` compiles `ss-maxres.swift` if Xcode Command Line Tools are installed. If they aren't,
it uses the prebuilt universal (Intel + Apple Silicon) `ss-maxres` binary. It installs a per-user
LaunchAgent (`local.ss-maxres`) that runs whenever you are logged in.

Uninstall: `./install.sh uninstall`

## How it works

- Listens for display reconfiguration events, and also polls every 10 s as a backup.
- When a display whose name matches `Screen Sharing|Virtual` appears, it waits 2 s, then picks
  the mode with the largest "looks like" size. Ties go to more pixels, then the higher refresh rate.
  It applies that mode and enables dynamic resolution.
- It acts once per connection, so manual changes during a session are left alone. Reconnecting
  applies it again.
- Only High Performance sessions create a virtual display. Standard connections are ignored.

## Commands

```zsh
ss-maxres list    # every display: name, current mode, max mode, dynamic support/state
ss-maxres apply   # apply once to a matching display that is online now
ss-maxres watch   # run continuously (what the LaunchAgent does)
```

Environment variables: `SS_DISPLAY_MATCH` (name regex), `SS_ENABLE_DYNAMIC=0` (skip the
dynamic step), `SS_SETTLE_SECONDS` (delay before acting).

Log: `~/Library/Logs/ss-maxres.log`

## Checking it without installing

Run this in Terminal on the host during a session:

```zsh
osascript -l JavaScript <<'EOF'
ObjC.import('AppKit');
ObjC.bindFunction('SLSDisplaySupportsDynamicGeometry', ['bool', ['unsigned int']]);
ObjC.bindFunction('SLSDisplayIsDynamicGeometryEnabled', ['bool', ['unsigned int']]);
$.NSScreen.screens.js.map(function (s) {
  var id = s.deviceDescription.objectForKey('NSScreenNumber').unsignedIntValue;
  var m = $.CGDisplayCopyDisplayMode(id);
  return id + '  ' + s.localizedName.js +
    '  | ' + $.CGDisplayModeGetWidth(m) + 'x' + $.CGDisplayModeGetHeight(m) +
    ' (px ' + $.CGDisplayModeGetPixelWidth(m) + 'x' + $.CGDisplayModeGetPixelHeight(m) + ')' +
    '  | dynamic supported=' + $.SLSDisplaySupportsDynamicGeometry(id) +
    ' enabled=' + $.SLSDisplayIsDynamicGeometryEnabled(id);
}).join('\n');
EOF
```

The virtual display should show `dynamic supported=true`. Its `enabled=` value follows the
Dynamic resolution switch in System Settings › Displays.
