<p align="center">
  <img src="icon/icon_1024.png" alt="Zephyr app icon" width="128">
</p>

<h1 align="center">Zephyr</h1>

<p align="center">Native fan control and hardware monitoring for macOS, in the menu bar.<br>
Swift and SwiftUI, no third-party libraries.</p>

![Overview](docs/screenshots/overview.png)

## Download

**[Download Zephyr 1.1](https://github.com/Farook-Sayed/Zephyr/releases/latest/download/Zephyr-1.1.zip)** (macOS 14 or later, Apple Silicon and Intel). It is signed with a Developer ID and notarized by Apple.

Unzip it, move **Zephyr.app** to Applications and open it; it lives in the menu bar. Monitoring works straight away.

To turn on fan control, download [`install-helper.sh`](https://github.com/Farook-Sayed/Zephyr/releases/latest/download/install-helper.sh) and run it (it asks for your administrator password). If you are upgrading from 1.0, run the new script once more:

```bash
bash ~/Downloads/install-helper.sh /Applications/Zephyr.app
```

[`uninstall-helper.sh`](https://github.com/Farook-Sayed/Zephyr/releases/latest/download/uninstall-helper.sh) removes it again. See the [release notes](https://github.com/Farook-Sayed/Zephyr/releases/latest).

## Features

**Fan control**
- **Automatic:** macOS manages the fans.
- **Performance:** a smooth ramp between 45 °C and 80 °C.
- **Manual:** a slider and numeric entry, with synced or per-fan control and trackpad haptics.
- **Full Blast:** every fan at its maximum.
- **Custom Curve:** drag points to map CPU, GPU or SSD temperature to fan speed.
- **Safety override:** if a core sensor reaches 95 °C while you control the fans, they go to maximum and you get a notification.

**With the lid closed** (MacBooks)
- **Cool-down:** in a fan mode other than Automatic, macOS takes the fans back once the lid is closed and the Mac is cool.
- **Stay awake for Claude and ChatGPT (optional, off by default):** keeps the Mac awake with the lid closed while Claude desktop or ChatGPT is open. [Details and cautions](#stay-awake-for-claude).

**Monitoring**
- **Fans and thermals:** current, minimum, maximum and target RPM; CPU, GPU, SSD, battery and enclosure temperatures.
- **Power and battery:** adapter wattage, voltage and current; system and CPU power; battery capacity and cycle count.
- **Memory:** a breakdown like Activity Monitor's, the biggest users, and suggestions for reducing use.
- **Network:** live download and upload speeds, Wi-Fi signal, link speed and channel.
- **Storage and GPU:** read and write throughput, SMART status and GPU utilization.
- **AI usage (optional, off by default):** remaining Codex, Claude and Gemini allowance.

**Everyday use**
- Lives in the menu bar. The Dock icon appears only while a window is open.
- Global shortcuts: ⌃⌥⌘F cycles fan modes, ⌃⌥⌘A returns to Automatic, ⌃⌥⌘B selects Full Blast.
- Exports a hardware health snapshot as JSON.

## Screenshots

| Fans & Thermals | Power & Battery |
|---|---|
| ![Fans and thermals](docs/screenshots/fans.png) | ![Power and battery](docs/screenshots/power.png) |

![Storage and GPU](docs/screenshots/storage.png)

<a name="stay-awake-for-claude"></a>

## Stay awake for Claude and ChatGPT

> ChatGPT support is not in the 1.1 download. Until the next release, [build from source](#build-from-source) to get it.

Switch it on in Settings so that Claude or ChatGPT on your phone can still reach your Mac with the lid shut. Choose which apps count: Claude is ticked to start with, ChatGPT is not. Zephyr checks only whether the app is open, not whether its remote access is switched on, so set that up in the app itself. It needs the fan helper.

The ChatGPT desktop app hosts Codex. The Codex command line on its own does not count. Detection has been checked with ChatGPT desktop 26.1209 only.

While it is active:

- **The Mac does not sleep at all**, lid open or closed.
- **Closing the lid** locks the screen and turns the backlight off. If the screen can't be locked, the Mac is allowed to sleep instead.
- **Fans** are driven by Zephyr in Automatic mode once the closed Mac passes 50 °C.
- **It lets the Mac sleep again** when the ticked apps have all quit, the battery reaches your floor while unplugged (20% by default), a closed Mac stays above 90 °C for two minutes or reports critical thermal pressure, sensor readings stop, or the app stops renewing the hold. *Only while charging* is also available.

Cautions:

- **Never put a Mac that is being kept awake in a bag.** Keep it on a hard surface.
- **Controlling apps on a closed Mac is not supported.** Zephyr keeps the screen locked, so do not count on either assistant clicking through apps while the lid is shut.
- **With an external monitor attached**, closing the lid does not lock the screen or apply the heat limit.
- **Heavy work can end it.** An Xcode build on an M5 Pro drove single CPU sensors above 100 °C, so a long build with the lid closed would put the Mac to sleep.
- It relies on `pmset disablesleep` and private screen-lock and brightness interfaces, all undocumented, which a macOS update can break.

## What has been tested

| | |
|---|---|
| **Verified by the author** | MacBook Pro with M5 Pro (`Mac17,9`), macOS 27: sensor readings and fan control. The [release notes](https://github.com/Farook-Sayed/Zephyr/releases/latest) say what was checked for each release |
| **Stay awake, on the same Mac and on power** | Lid closed twice for a few minutes: stayed awake and online, screen locked and dark, fans running, brightness restored on opening, and a Claude Remote Control message from a phone got through |
| **Stay awake with ChatGPT, on battery** | Lid closed for about two and a half minutes: stayed awake and online with the screen locked, and ChatGPT answered a request from a phone. The hold came from the Claude option, before the ChatGPT option existed |
| **Stay awake, not yet tested** | A hold started by the ChatGPT option itself, the battery floor, long runs on battery, the heat limit, and going to sleep when the hold ends with the lid closed |
| **Builds, but untested** | Intel Macs, other Apple Silicon models, macOS 14 to 26 |

Sensor and fan keys differ between Mac models. Treat fan control on anything other than the verified model as experimental, and please open an issue with your model identifier.

## Requirements

- macOS 14 or later, Apple Silicon or Intel
- Xcode 26 or later, only if you build it yourself
- An administrator password, once, to install the fan control helper

## Build from source

```bash
git clone https://github.com/Farook-Sayed/Zephyr.git
cd Zephyr
xcodebuild -project Zephyr.xcodeproj -scheme Zephyr -configuration Release \
  -derivedDataPath build -destination 'generic/platform=macOS' build
cp -R build/Build/Products/Release/Zephyr.app /Applications/
```

No Apple developer account is needed: by default the app is signed to run locally. To sign with your own team, copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and add your Team ID.

Reading sensors needs no privileges. Changing fan speed needs a small root helper:

```bash
scripts/install-helper.sh /Applications/Zephyr.app
```

Without a Team ID, run it again after every rebuild or update: the helper only accepts the exact build it was installed from.

Quit other fan utilities first, because two apps writing the same fan settings will fight. To remove the helper and return the fans to macOS:

```bash
scripts/uninstall-helper.sh
```

If you change `project.yml`, regenerate the Xcode project with [XcodeGen](https://github.com/yonaskolb/XcodeGen): `xcodegen generate`.

A read-only self-test prints one sensor sweep, checks the safety rules against simulated hardware and never changes fan settings. It leaves out app names, addresses and network names:

```bash
/Applications/Zephyr.app/Contents/MacOS/Zephyr --selftest
```

## How fan control stays safe

The app runs without privileges. A small helper runs as root and does two things: it writes fan settings, and it switches system sleep off and back on for *Stay awake for Claude and ChatGPT*.

- The helper checks the code signature of whatever connects to it.
- If the app quits, crashes or goes silent for 20 seconds, the helper hands the fans back to macOS.
- A fan counts as handed back only once its mode reads as released; until then the helper keeps retrying and watching the temperature.
- The helper enforces its own 95 °C limit, independently of the app.
- The keep-awake hold expires unless the app renews it, and a sleep setting you disabled yourself is left alone.
- Only one running copy of the app can hold the fans or keep the Mac awake at a time.

**Locally signed builds:** without a developer Team ID there is no identity to check, so the installer records the app's code hashes and the helper accepts only that build. With your own Team ID, updates keep working without reinstalling.

## Privacy

Zephyr has no analytics and makes no network requests of its own. The health snapshot export leaves out your local IP address, network name and running apps.

The AI usage trackers are off until you switch them on. Zephyr does not read sign-in tokens.

| Provider | What Zephyr reads or runs |
|---|---|
| **Codex** | Limits recorded in `~/.codex/sessions`. Only *Check Codex Now* starts `codex app-server` once, which contacts OpenAI. |
| **Claude** | The cached usage figures in `~/.claude.json` (and the account ID, to match them). *Check Claude Now* runs the `claude` command line, which contacts Anthropic. |
| **Gemini** | Runs `agy -p /usage` (Antigravity CLI) every 10 minutes while enabled, which contacts Google. |

## Limitations

- It uses private macOS interfaces (the HID event system and IOReport) and undocumented SMC keys, which a macOS update can break.
- It cannot be distributed on the Mac App Store, because the sandbox blocks hardware access.
- SSD wear and lifetime bytes written are not available to apps on Apple SSDs.
- Apple does not label individual CPU core sensors on newer chips.
- On the M5 Pro, CPU power comes from SMC keys identified by testing, not from documentation.
- The Wi-Fi network name is hidden, because macOS only reveals it to apps with Location access.
- *Launch at login* and the in-app helper installer need a properly signed build and have not been verified. Use the script above.

## Project layout

| Path | Contents |
|---|---|
| `App/` | The SwiftUI app: sensors, fan control, views |
| `Helper/` | The root helper that writes fan settings |
| `Shared/` | SMC client, fan supervision used by the helper, and the app-to-helper protocol |
| `UsageRecorder/` | Small command-line recorder for Claude Code status-line data |
| `scripts/` | Build, release, and helper install scripts |
| `icon/` | App icon and the script that draws it |

## Disclaimer

Zephyr changes how your Mac is cooled. It is provided as is, without warranty, and you use it at your own risk.

Zephyr is an independent project. It is not affiliated with or endorsed by Apple, Anthropic, OpenAI, Google, CrystalIDEA (Macs Fan Control) or the Zephyr Project. Product names are trademarks of their respective owners.

## License

[MIT](LICENSE) © 2026 Farook Sayed
