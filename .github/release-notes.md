## What's new in 1.2.1

- The first time the app reaches a DS-720D, macOS asks whether it may access a "removable volume" (the scanner presents itself as a USB drive). The request now explains why, and while it is on screen the app says "Waiting for macOS…" instead of wrongly reporting that the scanner is not responding. Click **Allow**; the app then connects by itself. macOS asks again after each update, because the app is not signed with an Apple Developer ID.

## Since 1.2.0

- **Brother DS-720D without any Brother software.** The app talks to the DS-720D directly: no Brother driver, no kernel extension, no Rosetta. This native engine is new and **experimental**; it replaces Brother's driver for this model.
- macOS asks for an administrator password to let the app reach the scanner each time it is plugged in. **Stop asking…** installs a small optional service so that it is asked only once; **Uninstall…** removes it.
- A read-only diagnostic for owners of other DSmobile models (`novascan probe`, see the README).

Tested on one DS-720D (firmware 0.27), macOS 27, Apple Silicon, A4 sheets. Not handled yet: paper jams, skewed sheets, calibration; colours are not matched to Brother's driver. To go back to Brother's driver for the DS-720D, see Troubleshooting in the README.

## Install

1. Download `Brother-Portable-Scanner-<version>.zip` below and unzip it.
2. Move **Brother Portable Scanner** to your Applications folder.
3. Open it. macOS blocks the first launch because the app is not notarized by Apple:
   open **System Settings > Privacy & Security**, scroll down to the message about
   "Brother Portable Scanner" and click **Open Anyway**. This is needed only once.

## Requirements

- macOS 14 or later (Apple Silicon or Intel)
- Brother DS-720D: nothing else
- Any other scanner: the manufacturer's software package (TWAIN driver; for Brother DSmobile models also a kernel extension that macOS asks you to allow), and on Apple Silicon Rosetta 2 (`softwareupdate --install-rosetta`)

Only the DS-720D has been tested.

The `.sha256` file lets you verify the download: `shasum -a 256 -c Brother-Portable-Scanner-<version>.zip.sha256`
