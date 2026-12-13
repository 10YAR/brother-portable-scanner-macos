## Install

1. Download `Brother-Portable-Scanner-<version>.zip` below and unzip it.
2. Move **Brother Portable Scanner** to your Applications folder.
3. Open it. macOS blocks the first launch because the app is not notarized by Apple:
   open **System Settings > Privacy & Security**, scroll down to the message about
   "Brother Portable Scanner" and click **Open Anyway**. This is needed only once.

## Requirements

- macOS 14 or later (Apple Silicon or Intel)
- The scanner's TWAIN driver from Brother (for DSmobile scanners it ships with DSmobileCapture)
- On Apple Silicon: Rosetta 2 (`softwareupdate --install-rosetta`)

Quit DSmobileCapture before scanning. Only the DS-720D has been tested.

The `.sha256` file lets you verify the download: `shasum -a 256 -c Brother-Portable-Scanner-<version>.zip.sha256`
