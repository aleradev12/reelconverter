# ReelConverter

**Quickly shrink a screen recording or change its playback speed on macOS.** ReelConverter is a small, native video converter for getting a recording ready to send in a chat or attach to an issue in a work tracker. Drop in a file, pick a smaller bitrate or a different speed, and convert it to MP4. No editing timeline or project setup.

![ReelConverter window showing the conversion settings and file queue](Assets/Screenshot.png)

## What it does

- Convert several videos in one queue by dragging them into the window or clicking **+**.
- Open a video from Finder with **Open With → ReelConverter**. This adds it to the queue; conversion starts only when you click **Convert**.
- Choose H.264 or H.265, bitrate, frame rate, output height, playback speed, encoding preset, and whether to keep audio.
- Save MP4 files next to the originals. The original is left untouched; if an output name already exists, the next file gets ` (1)`, ` (2)`, and so on.
- Follow your system appearance or switch between light and dark themes.

ReelConverter is intentionally simple. It was made to compress screen recordings for sharing and to speed up or slow down clips without opening a full video editor. The goal is to keep it small; new features are only considered if they make that workflow easier without adding complexity.

## Install

**Requires macOS 13 or later.** Download a ZIP for your Mac's architecture from [GitHub Releases](https://github.com/aleradev12/reelconverter/releases), unzip it, and move `ReelConverter.app` to Applications. Check the assets listed on the release page for supported architectures.

Alternatively, install with [Homebrew](https://brew.sh/) on an Apple silicon Mac:

```sh
brew install --cask aleradev12/tap/reelconverter
```

ReelConverter uses [FFmpeg](https://ffmpeg.org/) and `ffprobe` but does not bundle them. The Homebrew Cask installs only ReelConverter, **not FFmpeg**. On first launch, the app checks whether both tools run; if they are unavailable, it offers to run `brew install ffmpeg` for you. You can also install FFmpeg yourself. If Homebrew encounters a dependency conflict, the app shows its recent output and lets you copy it; it will not change other installed packages automatically.

> **Note:** This app has only an ad-hoc signature and is not notarized. macOS Gatekeeper may show the warning below after installation, including when installed through Homebrew.
>
> ![macOS Gatekeeper warning: “ReelConverter” Not Opened](Assets/Gatekeeper-warning.png)
>
> If you downloaded ReelConverter from this project's official [GitHub Releases](https://github.com/aleradev12/reelconverter/releases) and choose to run it, click **Done**, then open **System Settings → Privacy & Security**. Under **Security**, click **Open Anyway** next to the blocked app and confirm:
>
> ![System Settings showing the Open Anyway button for ReelConverter](Assets/Gatekeeper-open-anyway.png)
>
> If **Open Anyway** is not shown, Control-click `ReelConverter.app` in Finder, choose **Open**, and confirm in the dialog. This allows this app to run; do not disable Gatekeeper system-wide.

## Use

1. Drag an MP4, MOV, M4V, AVI, or MKV into the window, click **+**, or choose **Open With → ReelConverter** in Finder. Finder may show the app under **Other…** on first use.
2. Leave the defaults or adjust the settings. For a smaller screen recording, try a lower bitrate; for a slower or faster clip, change **Playback speed**.
3. Click **Convert**. Find the converted MP4 next to the source, or use the folder button in the queue to reveal it.

Files opened while the app is running join the same queue. All files use the settings shown when each conversion begins. If you need different settings for different files, convert them in separate runs.

## Build from source

Requires Xcode Command Line Tools or Xcode with Swift 5.9+:

```sh
brew install ffmpeg
./scripts/build-app.sh
open dist/ReelConverter.app
```

The build is for the current Mac architecture. Source code is licensed under the [MIT License](LICENSE).

Run the output-saving regression tests on the internal disk or a mounted external volume:

```sh
swift test
REELCONVERTER_TEST_DIRECTORY="/Volumes/YourExternalDisk" swift test
```

Tests create and remove their own uniquely named directories. They cover filename collisions, concurrent saves, and the exclusive-copy fallback used on ExFAT, where hard links and exclusive renames may be unavailable.

## 1.2

- Added built-in agent and MCP integration backed by a local Unix socket control server inside the running app (`~/Library/Application Support/ReelConverter/control.sock`).
- Run `/Applications/ReelConverter.app/Contents/MacOS/ReelConverter --mcp` as an MCP stdio server (`get_status`, `update_settings`, `manage_queue`, `start_conversion`, `control_conversion`), or `--cli <command> [json]` from the shell. If the app is not running yet, commands launch it in the background automatically.

## 1.1

- Added **Pause / Resume** and **Cancel** controls during conversion. Cancelling removes any incomplete temporary file and keeps already-finished items intact.
- Closing the window or quitting while a conversion is active now asks for confirmation and automatically cancels FFmpeg and cleans up temporary files.
- Added active elapsed time and estimated remaining time (`Left`) in the footer for the whole batch and on the currently converting row, plus actual conversion time (`Took`) on finished items.

## 1.0.3

- The app version is always visible next to the name in the main window; hover over it to see the build number.
- Fixed returning from a manual appearance to System leaving the content in the old theme until window focus changed. System appearance changes are also tracked while the app is open.

## 1.0.2

- Fixed conversion failing with “couldn't be linked” when saving to ExFAT external disks.
- Existing output files are still never overwritten; repeated conversions receive numbered filenames.
- On filesystems without exclusive rename support, saving uses an exclusive copy. This final step can take extra time and temporarily requires space for a second copy of the converted video.
