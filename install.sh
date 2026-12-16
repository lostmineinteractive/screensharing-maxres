#!/bin/zsh
# Install ss-maxres as a per-user LaunchAgent on the Mac you screen-share INTO.
# Usage: ./install.sh            install / reinstall
#        ./install.sh uninstall  remove
set -euo pipefail

LABEL=local.ss-maxres
SRC=${0:A:h}
DEST="$HOME/Library/Application Support/ss-maxres"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/ss-maxres.log"
LINK=/usr/local/bin/ss-maxres

launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true

if [[ "${1:-}" == uninstall ]]; then
  rm -f "$PLIST"; rm -rf "$DEST"
  [[ -L $LINK && "$(readlink "$LINK")" == "$DEST/ss-maxres" ]] && rm -f "$LINK"
  echo "Uninstalled, settings included. (Log left at $LOG)"; exit 0
fi

mkdir -p "$DEST" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
if xcrun --find swiftc >/dev/null 2>&1; then
  echo "Compiling…"
  xcrun swiftc -O -o "$DEST/ss-maxres" "$SRC/ss-maxres.swift"
elif [[ -x "$SRC/ss-maxres" ]]; then
  echo "No compiler found; using prebuilt binary."
  cp "$SRC/ss-maxres" "$DEST/ss-maxres"
else
  echo "Need Xcode Command Line Tools (xcode-select --install) or a prebuilt ss-maxres next to this script." >&2
  exit 1
fi
xattr -cr "$DEST" 2>/dev/null || true
codesign -f -s - "$DEST/ss-maxres" 2>/dev/null || true

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>$DEST/ss-maxres</string><string>watch</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
EOF

launchctl bootstrap "gui/$UID" "$PLIST"
echo "Installed and running. Log: $LOG"

# Put `ss-maxres` on the PATH if /usr/local/bin is writable without sudo.
if [[ -d ${LINK:h} && -w ${LINK:h} ]] && { [[ ! -e $LINK ]] || [[ -L $LINK ]]; }; then
  ln -sf "$DEST/ss-maxres" "$LINK"
  echo "Choose a resolution and other options with: ss-maxres setup"
else
  echo "Choose a resolution and other options with: \"$DEST/ss-maxres\" setup"
  echo "(or ./ss-maxres setup from this folder; to shorten it: sudo ln -sf \"$DEST/ss-maxres\" $LINK)"
fi
