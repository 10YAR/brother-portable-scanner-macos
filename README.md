<p align="center">
  <img src="Resources/AppIcon.png" width="128" alt="App icon">
</p>

# Brother Portable Scanner App (macOS)

A small native macOS app to scan with Brother DSmobile portable scanners, built for the **Brother DS-720D** on Apple Silicon.

It exists because Brother's own DSmobileCapture can scan on recent macOS versions but its **Save** button freezes, and the scanner is invisible to Image Capture, NAPS2 and SANE.

- The **DS-720D** is driven directly by the app: no Brother driver, no kernel extension, no Rosetta. This native engine is new and still experimental.
- Other scanners are driven through their manufacturer's TWAIN driver, which you install yourself.

> Not affiliated with, endorsed by, or supported by Brother Industries. "Brother" and "DSmobile" are trademarks of their owner. This repository contains no Brother software.

## Features

- Scan in color, grayscale or black & white, at 150, 200 or 300 dpi
- Two-sided (duplex) scanning in a single pass
- Multi-page sessions: keep feeding sheets, click **Finish** when done
- Live preview, page reordering (drag), rotate, delete
- Save as multi-page **PDF**, or one **PNG** / **JPEG** per page, in a folder you choose
- Never overwrites an existing file
- Readable error messages (no paper, paper jam, scanner busy, driver missing…)
- DS-720D: works without any Brother software (see [below](#experimental-ds-720d-without-any-brother-software))
- Other models: a **Requirements** window at launch when something is missing. It detects the connected Brother scanner, opens Brother's download page for its software, checks that Brother's system extension is active, and can install Rosetta for you
- Interface in English, French, German, Spanish and Italian, switchable in the app

## Compatibility

| Scanner | Status |
|---|---|
| Brother DS-720D | **Tested** (macOS 27.2, Apple Silicon, firmware 0.27) with the native engine, and with Brother TWAIN driver 1.5.5 |
| Brother DS-620, DS-820W, DS-920DW | Untested. Brother's TWAIN driver required; same driver family, likely to work. Not supported by the native engine ([diagnostic wanted](#other-dsmobile-models-ds-620-ds-820w-ds-920dw-mds-820w-diagnostic-wanted)) |
| Other scanners with a macOS TWAIN driver | Untested. The app lists every installed TWAIN driver and lets you pick one |
| Scanners with only AirPrint / Image Capture drivers | Not supported (use Apple's Image Capture) |

If you try another model, please open an issue with the result.

## Requirements

- macOS 14 or later (Apple Silicon or Intel)
- **Brother DS-720D: nothing else.** macOS asks for an administrator password to let the app reach the scanner, each time it is plugged in or only once if you choose so. Details [below](#experimental-ds-720d-without-any-brother-software)
- **Any other scanner: the manufacturer's software package**, installed once with its own installer. For Brother DSmobile scanners it installs three things:
  - the TWAIN driver, in `/Library/Image Capture/TWAIN Data Sources/` (used by this app)
  - a kernel extension, `/Library/Extensions/BrKernel.kext` (used by the driver to talk to the scanner; macOS asks you to allow it, and on Apple Silicon allowing kernel extensions may require changing the startup security policy, as Brother's instructions describe)
  - the DSmobileCapture app (not used: you can delete it afterwards)
- With such a driver on Apple Silicon: **Rosetta 2**, because Brother's DSmobile drivers are Intel-only (`softwareupdate --install-rosetta`)

For those other scanners the app checks all of this at launch and guides you through what is missing. Brother's driver and kernel extension are proprietary, so they cannot be bundled with this app, and a kernel extension can only be installed by an administrator through Brother's installer: copying the driver folder alone is not enough.

## Download

1. Get `Brother-Portable-Scanner-<version>.zip` from the [latest release](https://github.com/10YAR/brother-portable-scanner-macos/releases/latest) and unzip it.
2. Move **Brother Portable Scanner** to your Applications folder.
3. Open it. macOS blocks the first launch because the app is not notarized by Apple: open **System Settings > Privacy & Security**, scroll down to the message about "Brother Portable Scanner" and click **Open Anyway**. This is needed only once.

Releases are built by GitHub Actions from this repository (see `.github/workflows/build.yml`). Each one comes with a `.sha256` checksum.

## Build from source

Requires Xcode or the Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/10YAR/brother-portable-scanner-macos.git
cd brother-portable-scanner-macos
./build.sh
open "build/Brother Portable Scanner.app"
```

`build.sh` uses `clang` and `swiftc` directly (no Xcode project) and writes only to `build/`. The app is signed locally (ad hoc), is not sandboxed and requests no special entitlement.

For a build that runs on both Apple Silicon and Intel, use `UNIVERSAL=1 ./build.sh`.

To publish a new release, push a tag: `git tag v1.2.3 && git push origin v1.2.3`.

## Usage

1. DS-720D: plug it in and click **Authorize…** when the app asks. With another scanner: **quit DSmobileCapture first**; while it is open it holds the scanner and the driver cannot be opened.
2. Pick the mode, resolution and two-sided option.
3. Click **Scan** and insert a sheet. The app waits up to 60 seconds for paper.
4. Insert the next sheets one by one; each page is added to the list. Click **Finish** when you are done.
5. Reorder, rotate or delete pages if needed.
6. Choose a format, a file name and a folder, then click **Save**.

The interface follows the macOS language. To force another one, use the language menu at the bottom of the sidebar; the app restarts to apply it.

## How it works

```
Brother Portable Scanner.app
├── Contents/MacOS/BrotherPortableScanner   SwiftUI interface (native)
├── Contents/Helpers/novascan               native engine for the DS-720D (experimental)
├── Contents/Helpers/novaprepared           optional authorization service for it
└── Contents/Helpers/twainscan              scan engine using a manufacturer's TWAIN driver
```

- The DS-720D does not present itself as a scanner over USB but as a **mass-storage device**, owned by macOS and by a Brother kernel extension. That is why libusb-based tools such as SANE cannot reach it.
- Brother's own path is its **TWAIN data source**, which exists for Intel only. `twainscan` is a small Objective-C tool that loads it through `TWAIN.framework` and writes each page as a PNG, reporting progress as JSON lines on stdout.
- The app launches `twainscan` as a subprocess, natively when a driver exists for the Mac's architecture and under Rosetta otherwise. A driver crash or hang therefore cannot take the app down, and a hung driver is killed by a watchdog.

### Quirks of Brother's DS-720D driver handled by `twainscan`

- The driver closes its progress window from a background thread, which recent macOS versions abort with `SIGILL`. The engine redirects those window calls to the main thread (in its own process only; the driver on disk is untouched).
- The driver ignores the requested page count and always keeps feeding, hence the session model with a **Finish** button.
- After each sheet it waits about 30 seconds for the next one before answering.
- It does not accept a TWAIN callback, so the engine polls for image readiness.

## Experimental: DS-720D without any Brother software

A DS-720D is driven by `novascan`, a native engine that talks to the scanner directly: no Brother driver, no kernel extension, no Rosetta. It replaces Brother's driver for this model even when that driver is installed. To get the driver back as a second entry in the **Device** list (as a fallback), run `defaults write io.github.10yar.BrotherPortableScanner engine.showBrotherDriver -bool YES` and relaunch.

- macOS attaches its own storage driver to the scanner, and only an administrator can detach it. The app therefore shows an **Authorize…** button: macOS asks for your password, then `novascan prepare` asks macOS to reconfigure the scanner without attaching a driver. That step takes no parameters, sends nothing to the scanner and touches no file. Everything else runs as your normal user.
- The authorization lasts until the scanner is unplugged. While it is in effect, Brother's driver cannot see the scanner; unplug it and plug it back in to return to the driver.
- By default nothing is installed on the Mac and no security setting is changed.
- The first time the app reaches the scanner, macOS asks whether *Brother Portable Scanner* may access files on a **removable volume**. This is because the DS-720D presents itself as a USB drive; the app only talks to the scanner and reads or writes no file. Click **Allow**. Because the app is not signed with an Apple Developer ID, macOS asks again after each update of the app. If you clicked **Don't Allow**, re-enable it in System Settings > Privacy & Security > Files & Folders.
- The **Requirements** window does not appear when a DS-720D is plugged in, nor at launch once you have chosen the native engine. With no scanner plugged in and no driver installed, it explains both routes: plug in a DS-720D (nothing to install), or install the manufacturer's driver for another model.
- While the scanner is released for the native engine, the app refuses to start Brother's driver on it (the driver would show its own "Initialize failed" window and hang) and tells you to plug the scanner in again instead.
- **Stop asking…** (optional) installs a small authorization service so that the password is asked only once. It consists of two files, `/Library/PrivilegedHelperTools/io.github.10yar.BrotherPortableScanner.usbprepare` and `/Library/LaunchDaemons/io.github.10yar.BrotherPortableScanner.usbprepare.plist`. macOS starts it on demand, as root, when the native engine finds the scanner held by the storage driver; it stops by itself after 20 seconds. It can do exactly one thing, the reconfiguration described above, reads nothing from its caller, and does nothing if the scanner is already free. Because the app is not signed with an Apple Developer ID, the service cannot verify who calls it: any program on the Mac can ask it to release the scanner (worst case, Brother's driver loses the scanner until it is plugged in again). **Uninstall…** in the app removes both files.
- The scanner is always driven at 300 dpi colour, two-sided. Greyscale, black & white, 150/200 dpi and single-sided output are derived in software, as are cropping to the sheet and white-level correction.
- Tested on one DS-720D (firmware 0.27), macOS 27, Apple Silicon, with A4 sheets: about 12 seconds per two-sided sheet. Colours are not calibrated against Brother's driver, skewed sheets are not straightened, and paper jams and calibration are not handled.
- The authorization runs a tool from inside the app bundle with administrator rights. Keep the app in a folder only you can write to (such as `/Applications`).

The protocol facts come from the interoperability notes of [Korben00/ds720d-macos](https://github.com/Korben00/ds720d-macos) (MIT); see [THIRD-PARTY.md](THIRD-PARTY.md).

### Other DSmobile models (DS-620, DS-820W, DS-920DW, MDS-820W): diagnostic wanted

The native engine only drives the DS-720D and refuses any other model: sending one scanner's settings to another could jam a sheet, and no other model could be tested. These models still work through Brother's driver.

If you own one of them, you can help find out whether it could be supported. `novascan probe` is a read-only diagnostic: it asks the scanner for its identity, bridge type, calibration format and paper sensor, and prints the answers. It sends no motor command and no setting, writes nothing to the scanner, and does not read the USB serial number.

1. Open the app once, plug in the scanner, then in Terminal release it from the macOS storage driver (asks for your password; unplugging the scanner undoes it):

   ```sh
   sudo "/Applications/Brother Portable Scanner.app/Contents/Helpers/novascan" prepare --any
   ```

2. Run the diagnostic:

   ```sh
   "/Applications/Brother Portable Scanner.app/Contents/Helpers/novascan" probe
   ```

3. Paste the output into a [GitHub issue](https://github.com/10YAR/brother-portable-scanner-macos/issues), with the scanner model and your macOS version.

`prepare --any` only accepts a Brother USB device whose name starts with `DS-` or `MDS-`. A diagnostic alone does not make a model work: support also needs someone with the scanner to test each step.

## Known limitations

- Only the DS-720D has been tested on real hardware.
- The native DS-720D engine is experimental: see its own list of limits above.
- The app does not notice by itself that the scanner was unplugged or plugged in: click the refresh arrow.
- A sheet that is fed badly can produce a thin strip or a truncated page. Delete it and scan again.
- Two-sided scanning of a single-sided sheet adds a blank page.
- On a flatbed + feeder device, an empty feeder makes the app wait for paper instead of scanning the glass.
- The app depends on Rosetta for Intel-only drivers. When Apple removes Rosetta, those drivers will stop working.
- The source code comments and the base strings are in French.

## Project layout

| Path | Purpose |
|---|---|
| `Helper/twainscan.m` | Scan engine (TWAIN) |
| `Helper/novascan.m` | Experimental native engine for the DS-720D |
| `Helper/novaprepared.m` | Optional authorization service for the native engine (runs as root, on demand) |
| `Sources/` | SwiftUI app |
| `Resources/*.lproj/` | Translations (the key of each string is its French text) |
| `Resources/AppIcon.icns` | App icon, generated by `Tools/make_icon.sh` |
| `build.sh` | Build script |
| `.github/workflows/build.yml` | CI build, and release on `v*` tags |

### Adding a language

Copy `Resources/en.lproj` to `<code>.lproj`, translate the right-hand side of each line, run `./build.sh`. The build fails if a language does not have exactly the same strings as French. The new language appears in the in-app menu automatically.

## Troubleshooting

| Symptom | What to do |
|---|---|
| DS-720D: "Waiting for macOS…" | macOS is showing an access request for a removable volume (it may be behind another window): click **Allow** |
| DS-720D: "macOS denies access to the scanner" | System Settings > Privacy & Security > Files & Folders > Brother Portable Scanner: turn on **Removable Volumes** |
| DS-720D: "Administrator authorization needed" | Click **Authorize…**, or **Stop asking…** to be asked only once |
| DS-720D: you want Brother's driver back | `defaults write io.github.10yar.BrotherPortableScanner engine.showBrotherDriver -bool YES`, relaunch, unplug and replug the scanner, pick it in **Device** |
| "DSmobileCapture is open and is using the scanner" | Quit DSmobileCapture (Cmd+Q) |
| "No TWAIN scanner driver is installed" | Install Brother's software package for your model |
| Requirements window says the Brother system extension is "Not enabled" | Allow it in System Settings > Privacy & Security, then restart |
| "Rosetta is not installed" | Run `softwareupdate --install-rosetta` |
| "The scanner is not responding" | Close other scanning apps, unplug and replug the scanner |
| First scan after a rebuild takes ~15 s to connect | Normal: Rosetta retranslates the engine once |

## License

[MIT](LICENSE)
