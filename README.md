<p align="center">
  <img src="Resources/AppIcon.png" width="128" alt="App icon">
</p>

# Brother Portable Scanner App (macOS)

A small native macOS app to scan with Brother DSmobile portable scanners, built for the **Brother DS-720D** on Apple Silicon.

It exists because Brother's own DSmobileCapture can scan on recent macOS versions but its **Save** button freezes, and the scanner is invisible to Image Capture, NAPS2 and SANE. This app drives the scanner through Brother's official TWAIN driver and saves the pages itself.

> Not affiliated with, endorsed by, or supported by Brother Industries. "Brother" and "DSmobile" are trademarks of their owner. This repository contains no Brother software: you install Brother's driver yourself.

## Features

- Scan in color, grayscale or black & white, at 150, 200 or 300 dpi
- Two-sided (duplex) scanning in a single pass
- Multi-page sessions: keep feeding sheets, click **Finish** when done
- Live preview, page reordering (drag), rotate, delete
- Save as multi-page **PDF**, or one **PNG** / **JPEG** per page, in a folder you choose
- Never overwrites an existing file
- Readable error messages (no paper, paper jam, scanner busy, driver missing…)
- A **Requirements** window at launch when something is missing: it detects the connected Brother scanner, opens Brother's download page for its software, checks that Brother's system extension is active, and can install Rosetta for you
- Interface in English, French, German, Spanish and Italian, switchable in the app

## Compatibility

| Scanner | Status |
|---|---|
| Brother DS-720D | **Tested** (macOS 27.2, Apple Silicon, Brother TWAIN driver 1.5.5) |
| Brother DS-620, DS-820W, DS-920DW | Untested. Same driver family, likely to work with their own TWAIN driver |
| Other scanners with a macOS TWAIN driver | Untested. The app lists every installed TWAIN driver and lets you pick one |
| Scanners with only AirPrint / Image Capture drivers | Not supported (use Apple's Image Capture) |

If you try another model, please open an issue with the result.

## Requirements

- macOS 14 or later (Apple Silicon or Intel)
- **Brother's software package for the scanner**, installed once with Brother's own installer. For DSmobile scanners it installs three things:
  - the TWAIN driver, in `/Library/Image Capture/TWAIN Data Sources/` (used by this app)
  - a kernel extension, `/Library/Extensions/BrKernel.kext` (used by the driver to talk to the scanner; macOS asks you to allow it, and on Apple Silicon allowing kernel extensions may require changing the startup security policy, as Brother's instructions describe)
  - the DSmobileCapture app (not used: you can delete it afterwards)
- On Apple Silicon: **Rosetta 2**, because the DS-720D driver is Intel-only (`softwareupdate --install-rosetta`)

The app checks all of this at launch and guides you through what is missing. Brother's driver and kernel extension are proprietary, so they cannot be bundled with this app, and a kernel extension can only be installed by an administrator through Brother's installer: copying the driver folder alone is not enough.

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

1. **Quit DSmobileCapture first.** While it is open it holds the scanner and the driver cannot be opened. The app detects this and tells you.
2. Pick the mode, resolution and two-sided option.
3. Click **Scan** and insert a sheet. The app waits up to 60 seconds for paper.
4. Insert the next sheets one by one; each page is added to the list. Click **Finish** when you are done (the session also ends by itself after about 30 seconds without paper).
5. Reorder, rotate or delete pages if needed.
6. Choose a format, a file name and a folder, then click **Save**.

The interface follows the macOS language. To force another one, use the language menu at the bottom of the sidebar; the app restarts to apply it.

## How it works

```
Brother Portable Scanner.app
├── Contents/MacOS/BrotherPortableScanner   SwiftUI interface (native)
└── Contents/Helpers/twainscan              scan engine (universal binary)
```

- The DS-720D does not present itself as a scanner over USB but as a **mass-storage device**, owned by macOS and by a Brother kernel extension. That is why libusb-based tools such as SANE cannot reach it.
- The only supported path is Brother's **TWAIN data source**, which exists for Intel only. `twainscan` is a small Objective-C tool that loads it through `TWAIN.framework` and writes each page as a PNG, reporting progress as JSON lines on stdout.
- The app launches `twainscan` as a subprocess, natively when a driver exists for the Mac's architecture and under Rosetta otherwise. A driver crash or hang therefore cannot take the app down, and a hung driver is killed by a watchdog.

### Driver quirks handled for the DS-720D

- The driver closes its progress window from a background thread, which recent macOS versions abort with `SIGILL`. The engine redirects those window calls to the main thread (in its own process only; the driver on disk is untouched).
- The driver ignores the requested page count and always keeps feeding, hence the session model with a **Finish** button.
- After each sheet it waits about 30 seconds for the next one before answering.
- It does not accept a TWAIN callback, so the engine polls for image readiness.

## Known limitations

- Only the DS-720D has been tested on real hardware.
- A sheet that is fed badly can produce a thin strip or a truncated page. Delete it and scan again.
- Two-sided scanning of a single-sided sheet adds a blank page.
- On a flatbed + feeder device, an empty feeder makes the app wait for paper instead of scanning the glass.
- The app depends on Rosetta for Intel-only drivers. When Apple removes Rosetta, those drivers will stop working.
- The source code comments and the base strings are in French.

## Project layout

| Path | Purpose |
|---|---|
| `Helper/twainscan.m` | Scan engine (TWAIN) |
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
| "DSmobileCapture is open and is using the scanner" | Quit DSmobileCapture (Cmd+Q) |
| "No TWAIN scanner driver is installed" | Install Brother's software package for your model |
| Requirements window says the Brother system extension is "Not enabled" | Allow it in System Settings > Privacy & Security, then restart |
| "Rosetta is not installed" | Run `softwareupdate --install-rosetta` |
| "The scanner is not responding" | Close other scanning apps, unplug and replug the scanner |
| First scan after a rebuild takes ~15 s to connect | Normal: Rosetta retranslates the engine once |

## License

[MIT](LICENSE)
