# WashTower Widget

A macOS desktop widget (and menu bar countdown) for LG ThinQ washers and dryers. It was built for an LG WashTower but works with any washer or dryer on your ThinQ account.

- Live countdowns that tick every second, plus a progress bar and the expected finish time for each drum
- Small, medium and large desktop widgets; show everything, the washer and dryer, or one appliance
- Optional menu bar countdown (an icon and time for each running appliance) with a dropdown for details
- Paired with a [WashTower relay](#iphone-live-activity), also shows a dishwasher and meat-thermometer probes
- Works anywhere your Mac has internet, at home or not
- Universal app for Apple silicon and Intel Macs on macOS 14 Sonoma or later
- Optional [iPhone app](#iphone-live-activity) with a Live Activity on the Lock Screen, Dynamic Island and Apple Watch, started automatically when a cycle begins
- The iPhone app can also show a Bosch or Siemens [dishwasher](#dishwasher-home-connect) through Home Connect
- It can also show the probes of a Govee H5198 [meat thermometer](#meat-thermometer-govee-h5198), with a finish time for each

## How it works

LG appliances don't offer a local API. A WashTower has no open ports on your network and only talks over encrypted MQTT to LG's cloud. So this app uses LG's official [ThinQ Connect API](https://thinq.developer.lge.com/en/cloud/docs/thinq-connect/), authenticated with a personal access token you create for your own LG account.

- **The app** runs in the menu bar. It checks ThinQ every minute while a cycle is running (every two minutes otherwise) and tells the widget to refresh when something changes.
- **The widget** shows the latest state. Its countdown and progress bar animate on their own between updates. It can also fetch state by itself if the app isn't running, but macOS limits how often widgets refresh, so updates will be slower.

The app talks only to LG's API (`api-{aic,eic,kic}.lgthinq.com`). Nothing else is collected or sent.

## Setup

### 1. Create a ThinQ token

1. Sign in at [connect-pat.lgthinq.com](https://connect-pat.lgthinq.com) with the account your ThinQ app uses.
2. Choose **ADD NEW TOKEN** and give it a name.
3. Select only **Permission to view all devices** and **Permission to view all device statuses**. The app never controls your appliances.
4. Choose **CREATE TOKEN** and copy it.

### 2. Download or build

The quickest option is to download `WashTower-Widget.zip` from the [latest release](https://github.com/joshmiller83/washtower-widget/releases/latest) and skip to step 3.

To build it yourself, you'll need Xcode 26 or later and an Apple ID signed in to Xcode. The free Personal Team works.

```bash
git clone https://github.com/joshmiller83/washtower-widget.git
cd washtower-widget
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

Edit `Config/Local.xcconfig`:

- `DEVELOPMENT_TEAM` is your Team ID. Find it in Xcode › Settings › Accounts › your team, or in the `OU=` field of `security find-identity -v -p codesigning`.
- `BUNDLE_ID_PREFIX` is any reverse-DNS prefix you own, e.g. `com.yourname`.

Then either open `WashTowerWidget.xcodeproj` and run, or build a universal release:

```bash
./scripts/build-release.sh
```

This writes `build/Release/WashTower Widget.app` and `dist/WashTower-Widget.zip`.

### 3. Install

Move **WashTower Widget.app** to `/Applications` and open it. The Settings window opens on first launch:

1. Paste your token, check the country code, and choose **Save and Test**. Your washer and dryer should be listed.
2. Turn on **Open at login** so the widget stays up to date.
3. Right-click the desktop, choose **Edit Widgets…**, search for **WashTower**, and drag a widget onto the desktop.

### Installing on another Mac

Copy `dist/WashTower-Widget.zip` to the other Mac (AirDrop works), unzip it, and move the app to `/Applications`. The build isn't notarized, so macOS blocks the first launch. Either right-click the app and choose **Open**, or run:

```bash
xattr -dr com.apple.quarantine "/Applications/WashTower Widget.app"
```

Then paste the same token into Settings on that Mac (or pair it with your relay, below). Each Mac talks to LG on its own.

### Updating

Quit the app from its menu bar dropdown, replace **WashTower Widget.app** in `/Applications` with the new one, clear the quarantine flag as above, and open it. Your token, relay pairing and widgets carry over; if a widget still looks old, remove it and add it again.

## iPhone Live Activity

The iPhone app shows the countdowns as a Live Activity: on the Lock Screen, in the Dynamic Island, in the Apple Watch Smart Stack, and in the menu bar of a Mac on macOS 26 with iPhone Mirroring. It starts by itself when a cycle begins and ends when the laundry's done, even if the app isn't open.

An iPhone can't poll LG in the background, so a small **relay** does it. It's a Swift server (`Relay/`) that runs on an always-on Mac. It polls ThinQ every minute and sends Live Activity pushes through Apple's push service (APNs). The phone reaches it over HTTPS, through a [Cloudflare Tunnel](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/) in this setup.

You'll need:

- A **paid Apple Developer Program** membership. Push notifications don't work with the free Personal Team.
- An APNs auth key, the `.p8` file. Create it at developer.apple.com › Certificates, IDs & Profiles › Keys › **+**, and tick **Apple Push Notifications service (APNs)**. Apple lets you download it only once. Keep it out of the repo (`*.p8` is git-ignored).
- A Mac that stays on to run the relay, and a public HTTPS hostname that points at it.

### Relay

```bash
cp deploy/config.env.example deploy/config.env   # then fill it in: token file, hostname, APNs key
deploy/build.sh                                  # runs the tests, builds, stages the binary
sudo deploy/install-service.sh                   # installs a LaunchDaemon; rerun after editing config.env
deploy/tunnel-add-hostname.sh                    # optional: adds the hostname to an existing Cloudflare Tunnel
deploy/status.sh                                 # daemon, health, APNs, paired phones, last poll
```

The relay listens only on `127.0.0.1`. Every API call needs the relay key, which is created on first run and handed to the phone when you pair. For builds you install from Xcode, `APNS_ENV=development` is correct.

### Mac

A Mac can read the relay too, which adds whatever the relay watches beyond LG (a dishwasher, meat probes) to the menu bar and widget. On the relay's Mac run `deploy/pair.sh --copy`, then on each Mac open WashTower Widget's **Settings** and choose **Paste Pairing Link** within a couple of minutes (Universal Clipboard carries it across). While paired, everything comes from the relay and the LG token isn't used; **Unpair** goes back to reading LG directly.

### Phone

1. Put your phone's ids in `Config/device.env` (see the top of `scripts/install-phone.sh`), then run `scripts/install-phone.sh`. It installs over USB or home Wi-Fi.
2. Run `deploy/pair.sh` on the relay Mac. It opens a QR code: scan it with the iPhone's Camera, open it in WashTower, and tap **Pair**.
3. Send a sample activity with `~/WashTowerRelay/bin/washtower-relay test-start` (run with the `WT_*` settings, as `deploy/status.sh` does). When it appears, tap **Allow** under it on the Lock Screen. iOS won't let the relay update or end activities it started until you allow them. End the sample with `test-end`.

### Meat thermometer (Govee H5198)

The relay can show the probes of a Govee H5198 Wi-Fi meat thermometer in the iPhone app and the Live Activity. A probe with a target temperature counts as running until it gets there; you get "Probe 3 is done" when it does. It works with however many probes are plugged in.

Govee's API doesn't offer this thermometer, so the readings come over Bluetooth: the base broadcasts each probe's temperature and target, and a small helper app on the relay's Mac listens. That means the base has to be within Bluetooth range of that Mac, and someone has to be logged in on it.

```sh
deploy/install-probes.sh
```

The first time, macOS asks whether "WashTower Probes" may use Bluetooth. Click Allow. Run the script again after pulling changes to the helper.

Things to know:

- **The finish time is the relay's own estimate**, worked out from how fast the probe has climbed over the last 15 minutes. It appears after about four minutes of rising temperature, and it will not match the Govee app's. It disappears while a probe isn't climbing.
- **Moving a probe starts it over.** A sudden change in a probe's reading (5° inside a minute and a half, or 2° down for one that had reached its target) is taken as the probe being moved: the finish time is worked out afresh from the new spot, and a "done" probe that now reads under its target goes back to cooking.
- **A probe stays "done"** while the meat rests and its reading drifts down slowly. One that keeps falling minute after minute while still short of its target shows as "Cooling" and stops holding the Live Activity open.
- **Out of range:** a probe not heard from for 10 minutes is dropped. `deploy/status.sh` says when the thermometer has gone quiet.
- The helper's log is `logs/probes.log` in the relay's data folder.

The packet format was worked out by the [govee-ble](https://github.com/Bluetooth-Devices/govee-ble) project.

### Dishwasher (Home Connect)

The relay can add a Bosch, Siemens, Thermador, Gaggenau or Neff dishwasher that's set up in the Home Connect app. It shows in the iPhone app and the Live Activity as a third appliance next to the washer and dryer. (The Mac widget shows LG laundry only.)

Home Connect has an official cloud API. It needs a free developer account and a one-time sign-in:

1. Sign up at [developer.home-connect.com](https://developer.home-connect.com). Set **Default Home Connect User Account for Testing** to the email address your Home Connect app signs in with.
2. Under **Applications**, choose **Register Application**. Give it any name, and pick **Device Flow** as the OAuth flow. Copy its **Client ID**. A new application can take a few minutes to start working.
3. On the relay Mac, run:

   ```bash
   deploy/homeconnect-login.sh <client id>
   ```

   Your browser opens. Sign in with your Home Connect account and approve. The relay asks only to see your appliances and watch the dishwasher (`IdentifyAppliance Dishwasher-Monitor`); it can't start or stop anything.

The running relay picks up the sign-in within a minute, with no restart. It keeps the tokens in `homeconnect.json` in its data folder and renews them by itself. `deploy/status.sh` shows the dishwasher and whether the sign-in is good.

Home Connect allows 1,000 requests a day, so the relay doesn't poll it every minute. It holds one event stream open, which reports changes as they happen, and checks in every 10 to 30 minutes on top of that (every 2 to 5 minutes if the stream is down).

Install the iPhone app from this version or later before you sign in: older builds don't know what a dishwasher is and would drop the Live Activity update that mentions one.

## Troubleshooting

- **The widget isn't in the gallery.** The app must be in `/Applications` and opened at least once. Try logging out and back in.
- **"ThinQ rejected the token."** Tokens can be revoked or expire. Create a new one and paste it into Settings.
- **The Live Activity shows but never updates or ends.** Tap **Allow** under it on the Lock Screen, or turn on Live Activities for WashTower in Settings. Until then iOS doesn't give the app the token the relay needs. To watch the app's token handling, run `xcrun devicectl device process launch --console --device <id> <bundle id>`.
- **The dishwasher shows "Offline."** Many dishwashers switch off completely when a program ends and leave Wi-Fi until someone presses the power button. It comes back by itself when the dishwasher is on.
- **"The Home Connect sign-in has expired."** Run `deploy/homeconnect-login.sh` again (no client id needed the second time).
- **Field names look wrong for your model.** `tools/washtower.py raw` dumps the raw ThinQ state from the command line, so you can check what your machine reports (`python3 tools/washtower.py --help` for setup).

## Project layout

| Path | What's there |
| --- | --- |
| `Shared/` | ThinQ API client, state parsing, and the App Group store used by both targets |
| `App/` | Menu bar app: polling, settings, menu dropdown |
| `Widget/` | WidgetKit extension |
| `iOS/` | iPhone app and its Live Activity extension |
| `Relay/` | Swift package for the relay server (`swift test --package-path Relay`), including the Home Connect client in `Sources/RelayCore/HomeConnect/`, the meat-probe decoder in `Sources/RelayCore/Probes/` and the Bluetooth helper in `Sources/ProbeListener/` |
| `deploy/` | Scripts that build, install, pair and check the relay |
| `project.yml` | [XcodeGen](https://github.com/yonaskolb/XcodeGen) spec; the generated `.xcodeproj` is committed |
| `tools/washtower.py` | Dependency-free Python CLI for the same API |

## Credits

The API details (regional hosts, headers, client key) come from LG's official open-source SDK, [thinq-connect/pythinqconnect](https://github.com/thinq-connect/pythinqconnect). This project isn't affiliated with or endorsed by LG Electronics. "LG", "ThinQ", and "WashTower" are trademarks of LG Electronics.

The dishwasher support uses the [Home Connect API](https://api-docs.home-connect.com). This project isn't affiliated with or endorsed by BSH Home Appliances. "Home Connect" and "Bosch" are trademarks of their owners.

## License

MIT
