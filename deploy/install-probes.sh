#!/bin/bash
# Install (or update) the meat-thermometer listener. No sudo:
#   deploy/install-probes.sh
# The relay is a launchd daemon, and macOS doesn't let daemons use Bluetooth. So the
# Bluetooth half is a tiny app, "WashTower Probes", that runs in $SERVICE_USER's login
# session, hears a Govee H5198's advertisements and posts them to the relay on this Mac.
# The first run asks to use Bluetooth: click Allow. It is signed with your certificate
# so that permission survives updates (an unsigned build would ask again every time).
# The thermometer has to be in Bluetooth range of this Mac, and someone has to be
# logged in. Remove with: launchctl bootout gui/$UID/<prefix>.washtower-probes
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "$0")/lib.sh"

[[ $EUID -ne 0 ]] || die "run without sudo, as the user who is logged in on this Mac"

PROBES_PRODUCT=washtower-probes
PROBES_LABEL="$LABEL_PREFIX.washtower-probes"
PROBES_APP="$DATA_DIR/WashTower Probes.app"
PROBES_PLIST="$HOME/Library/LaunchAgents/$PROBES_LABEL.plist"
PROBES_LOG="$DATA_DIR/logs/probes.log"
SIGN_IDENTITY="${PROBES_SIGN_IDENTITY:-Developer ID Application}"

say "Building $PROBES_PRODUCT (release)"
swift build -c release --package-path "$RELAY_DIR" --product "$PROBES_PRODUCT"
built="$(swift build -c release --package-path "$RELAY_DIR" --show-bin-path)/$PROBES_PRODUCT"
[[ -x "$built" ]] || die "no binary at $built"

launchctl bootout "gui/$UID/$PROBES_LABEL" 2>/dev/null || true

mkdir -p "$PROBES_APP/Contents/MacOS" "$DATA_DIR/logs" "$(dirname "$PROBES_PLIST")"
cp "$built" "$PROBES_APP/Contents/MacOS/WashTowerProbes"
cat > "$PROBES_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>com.joshmiller83.WashTowerProbes</string>
  <key>CFBundleName</key>
  <string>WashTower Probes</string>
  <key>CFBundleExecutable</key>
  <string>WashTowerProbes</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSBluetoothAlwaysUsageDescription</key>
  <string>WashTower listens for your meat thermometer so it can show the probes on your iPhone.</string>
</dict>
</plist>
PLIST

if security find-identity -v -p codesigning | grep -q "$SIGN_IDENTITY"; then
  codesign --force --sign "$SIGN_IDENTITY" "$PROBES_APP"
else
  warn "No \"$SIGN_IDENTITY\" certificate; signing ad hoc. macOS will ask about Bluetooth again after every update."
  codesign --force --sign - "$PROBES_APP"
fi

cat > "$PROBES_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$PROBES_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$PROBES_APP/Contents/MacOS/WashTowerProbes</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>WT_PROBES_RELAY_URL</key>
    <string>$LOCAL_URL</string>
    <key>WT_PROBES_KEY_FILE</key>
    <string>$DATA_DIR/relay-key</string>
  </dict>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>10</integer>
  <key>StandardOutPath</key>
  <string>$PROBES_LOG</string>
  <key>StandardErrorPath</key>
  <string>$PROBES_LOG</string>
</dict>
</plist>
PLIST
plutil -lint "$PROBES_PLIST" >/dev/null || die "the LaunchAgent plist is invalid"

launchctl bootstrap "gui/$UID" "$PROBES_PLIST"
say "Loaded $PROBES_LABEL. If macOS asks whether WashTower Probes may use Bluetooth, click Allow."
say "Log: $PROBES_LOG"
