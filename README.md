# screensharing-maxres

A small macOS agent for the Mac you **screen-share into**. When a High Performance
Screen Sharing session connects, it:

1. switches the **Screen Sharing Virtual Display** to its largest available mode, or to a
   resolution you pick with `ss-maxres setup`, then
2. turns on **Dynamic resolution** for that display.

When the session ends, it puts this Mac's own displays back to the resolution they had before.
`setup` can change all of this; see [Settings](#settings).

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

Uninstall: `./install.sh uninstall` (removes your settings too)

## Settings

```zsh
ss-maxres setup
```

An interactive menu. Run it on the host. If a session is connected, it lists the resolutions that
session's display offers. Otherwise it uses the list saved from the last session. You can also type
a size. Settings are saved to `~/Library/Application Support/ss-maxres/config.json`, which the agent
re-reads on every connect and disconnect, so no restart is needed. If you never run setup, the
defaults below apply.

| Setting | Choices | Default |
| --- | --- | --- |
| Session resolution | max, a size from the list or typed (`2560x1440`, `2560x1440 HiDPI`), or leave unchanged | max |
| Dynamic resolution | on (follows the viewer window), off (keeps the chosen size fixed), leave unchanged | on |
| After disconnect | restore the resolution from before the session, leave it as is, or a resolution you pick for each of this Mac's displays | restore |
| Wait before acting | seconds after the session display appears | 5 |
| Re-check window | seconds to keep re-applying if macOS undoes the change (0 = off) | 60 |
| Display name match | regex for the session display's name | `Screen Sharing\|Virtual` |
| Agent | on, or off to pause it without uninstalling | on |

Notes:
- With dynamic resolution on, macOS resizes the display to fit the viewer window, so a chosen size
  only lasts until it does. Turn dynamic resolution off to keep a size fixed.
- The sizes on offer depend on the viewing Mac. If the chosen size isn't offered, it uses the same
  size at the other density, then the largest size that fits inside it, then max.

## How it works

- Listens for display reconfiguration events, and also polls every 10 s as a backup.
- When a display whose name matches the display name match appears, it waits until the display has
  been online for the "wait before acting" time. It then sets the chosen resolution, where max means
  the largest "looks like" size (ties go to more pixels, then the higher refresh rate), and sets
  dynamic resolution as configured.
- For the re-check window afterwards it checks every 3 s and applies the settings again if macOS
  reverted them. While dynamic resolution is on, the mode follows the client window and is left alone.
  After the window, manual changes during the session stick.
- While no session is connected, it records each of this Mac's own displays' resolution in
  `state.json`, so the record survives a restart. When the session display goes away, it waits, then
  applies the "after disconnect" choice, re-checking for the re-check window.
- Only High Performance sessions create a virtual display. Standard connections are ignored.

## Commands

```zsh
ss-maxres setup     # choose the resolution and other options
ss-maxres config    # show the settings in effect and the saved pre-session resolutions
ss-maxres list      # every display: name, current mode, max mode, dynamic support/state
ss-maxres apply     # apply the settings once to a session display that is online now
ss-maxres restore   # put this Mac's displays back now, as after a disconnect
ss-maxres watch     # run continuously (what the LaunchAgent does)
```

If `ss-maxres` isn't on your PATH, see the last lines `install.sh` printed, or run
`./ss-maxres` from this folder.

Environment variables override the settings for testing: `SS_DISPLAY_MATCH`,
`SS_ENABLE_DYNAMIC=0`, `SS_SETTLE_SECONDS`, `SS_GUARD_SECONDS`, `SS_RESTORE=0`, and `SS_DIR` (settings
folder).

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
