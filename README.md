<p align="center">
  <img src="assets/logo.svg" width="150" alt="QuickShot logo">
</p>

<h1 align="center">QuickShot</h1>

<p align="center"><b>Snap it. Arrow it. Paste it. Or record it.<br>One key. Zero waiting.</b></p>

Press fn+⌃ and your screen freezes instantly, all monitors at once. Drag over what matters, drop a red arrow on it, hit ⏎. It's on your clipboard before your brain catches up. Need motion? Hit **Record** and the same selection becomes a featherweight MP4, ready to paste anywhere. No OBS, no setup screens, no account, no cloud. Free forever.

## Install

Paste this in Terminal:

```
curl -fsSL https://raw.githubusercontent.com/dertuman/quickshot/main/install.sh | bash
```

Allow **Accessibility** and **Screen Recording** when macOS asks (that's how it sees the hotkey and takes the shot). Then press fn+⌃ and drag. That's it.

Prefer building from source? `git clone https://github.com/dertuman/quickshot && cd quickshot && ./build.sh` (needs the Xcode Command Line Tools).

## Use

- **fn+⌃** (left control) freezes all your screens under a dimmed overlay. Drag to select. Press it again to bail out, same as Esc.
- Grab the corner and edge handles to resize the selection. Your drawings stay pinned to the screen content while you do.
- **Drag inside the selection to draw**: a red arrow by default. The toolbar under the selection switches tools: **Move**, **Arrow**, **Line**, **Box**.
- **Slam the spacebar** (or ⏎, ⌘C, ⌃C) and the annotated shot is on your clipboard. The whole thing is fn+⌃, drag, space. Press space without selecting anything and you get the whole screen under the pointer. **Save…** (or ⌘S) writes a PNG instead. **Esc** bails out.
- **Send to Pushkin** (`T` or the **Pushkin** button) sends the screenshot to Pushkin in Kingdoms with an optional prompt: the image is uploaded as a Kingdoms attachment and the prompt goes to Pushkin's chat (the engine at `127.0.0.1:4777`; set `KINGDOMS_URL` or `KINGDOMS_PORT`, and `KINGDOMS_BEARER_TOKEN` if the engine asks for one). It goes to Pushkin in Home by default; **Change** in the send panel picks a kingdom or an existing Kingdoms chat for that screenshot. The message also says which app and window the screenshot was taken in (and the page address in a browser, without its query string), and if `~/Documents/GitHub` has a locator at `scripts/where` it runs it on the screenshot while you type and includes where that screen is in the code, so the agent starts at the right file. Change the folder with `defaults write com.alex.quickshot Project /path/to/project`, or point it at another program with `defaults write com.alex.quickshot Locator /path/to/program`; it is called as `<program> --image <png> [--url <page>]` and its output is used when it exits 0.
- **Both ⌘ keys** (left and right together), from anywhere: the screen under the pointer (or the front window, set in the menu bar menu under **Both ⌘ to…**) is screenshotted and the send panel opens for your prompt, aimed at your default target (Pushkin in Home to start with). Click **Both ⌘ to…** in the menu bar menu to choose another default: Pushkin, Pushkin in a kingdom, or an existing Kingdoms chat (type to filter, ↵ to choose). Pressing ⌘D in the **Change** picker also makes the highlighted target the default. `quickshotctl quickchat [--pick] [--capture screen|window]` does the same as the keys; `--pick` opens the picker straight away.
- **While recording**, the menu bar icon shows the elapsed time. Click it (or press fn+⌃) to stop.
- **History** keeps your last 100 captures (screenshots and recordings). Open **History…** from the menu bar icon, click any shot to preview it, and hit **Copy** (or ⏎, or double-click) to put it back on your clipboard, ready to paste anywhere. Toggle **Keep History** in the menu to turn it off; nothing is stored while it's off.
- **Record** (or R) records the selected region instead: a thin red border marks it, the menu bar icon becomes a red stop button, and fn+⌃ (or clicking it) stops. The MP4 lands on your Desktop with the file already on your clipboard, ready to paste into Slack or wherever. 60 fps, H.264, tiny files. Recording music or anything with motion? Turn on **High Quality Recording** in the menu bar menu: HEVC at about three times the bitrate. Sound is always 48 kHz AAC at 320 kbps, full band, encoded once.
- **Audio** sits next to Record: pick a microphone and turn computer audio on or off. Both are remembered and mixed into one track. The camera picker puts you in a round bubble over the selection: drag it to move, drag its edge to resize. It is recorded into the video, and its position, size and camera are remembered. While recording, a small bar under the region shows a live level for each source and a Stop button (QuickShot's own windows never appear in the video).
- **Camera spotlight**: while the bubble shows, a tap of **right ⌥** on its own (or the person button in the recording bar) grows it into a large rounded picture over about 70% of the region, and another tap shrinks it back. The change is animated and recorded. Change it in the menu bar menu under **Camera Spotlight…** to another right-side key or a combination like ⌃⌥⌘C; it is only live while the bubble shows.
- **Ratios**: the ratio menu in the toolbar holds the selection at 16:9, 9:16, 1:1 or 4:5, and a free drag snaps to one when it comes close (hold ⌘ to drag freely). Snapped sizes are exact in pixels, and the label shows the ratio and the pixel size. **Guides** (`G`) draws thirds lines and, at 9:16, the parts Shorts and Reels cover with their own buttons. Guides stay on screen while recording but never appear in the video.

Keyboard while the overlay is up:

| Key | Does |
| --- | --- |
| `A` | Arrow tool |
| `L` | Line tool (plain, no arrowhead) |
| `B` | Box tool |
| `R` | Record the selection as MP4 |
| `T` | Send to Pushkin in Kingdoms (optional prompt) |
| `M` or `V` | Move tool (drag inside to reposition the selection) |
| `G` | Thirds and Shorts guides on or off |
| Arrow keys | Nudge the selection 1pt (`Shift`: 10pt, `Option`: resize) |
| `Shift` while dragging | Square selection or box, arrow and line snap to 45° |
| `⌘` while dragging | Do not snap the selection to a ratio |
| Click (no drag) | Select the window under the pointer |
| Double-click inside | Copy and close |
| `⌘Z` | Undo last drawing |
| `space` / `⏎` / `⌘C` / `⌃C` | Copy and close (nothing selected: the whole screen under the pointer) |
| `⌘S` | Save as PNG |
| `Esc` | Cancel |

Want QuickShot to start when your Mac starts? System Settings > General > Login Items, add QuickShot.

## Why

Every screenshot tool I tried either lags the moment you plug in a second monitor or buries screen recording under a pile of settings. You point at things and you record things hundreds of times a day; that should cost zero seconds and zero clicks of setup. QuickShot does exactly those two things, the instant you press the key.

## How it works

One Swift file. A menu bar app watches for fn+⌃ with a listen-only event tap (Carbon hotkeys can't see the fn key), snapshots every display with ScreenCaptureKit the moment you press it, and shows the frozen frames under borderless full-screen overlays. Selection, resize handles, and annotations are plain AppKit drawing on top. Copy composites the cropped region and your drawings at full Retina resolution and puts a PNG on the clipboard. Record streams just the selected region through ScreenCaptureKit into a hardware-encoded MP4 (frames are only emitted when pixels change, so files stay small). Regions wider or taller than 4096 pixels (a 5K or 6K display) use HEVC, because the H.264 hardware encoder stops there and the software one would take over the whole Mac. The stream delivers every display refresh and the writer keeps one per slot on a fixed grid (every 2nd refresh at 120 Hz, so an even 60 fps); a slot the stream missed takes the frame from the refresh before, instead of leaving a gap. With mic and computer audio, each source is kept lossless while recording and mixed once at Stop, through a limiter so loud music plus voice never clips. Nothing ever leaves your Mac.

Recording needs macOS 15 or newer; screenshots work further back.

The build signs with your Apple Development certificate if you have one (so the Screen Recording grant survives rebuilds) and falls back to ad-hoc signing if you don't.

## License

MIT

## Automatic recording controls

The running app accepts local, same-user recording commands. Build and install the
updated app once. The client is bundled at
`/Applications/QuickShot.app/Contents/Resources/quickshotctl` (also `bin/quickshotctl`
in the repository). It requires Python 3. Existing macOS Screen Recording
permission still applies; the controls do not request or bypass permissions.

```bash
bin/quickshotctl sources
bin/quickshotctl status
bin/quickshotctl context
bin/quickshotctl start --window 4205 --insets 87 0 0 0 --output /absolute/path/demo.mp4
bin/quickshotctl mark 'clicked Run tests'
bin/quickshotctl stop
bin/quickshotctl overlay open --rect 300 200 700 450 --line 40 40 600 380 --png /tmp/shot.png
bin/quickshotctl overlay close
bin/quickshotctl overlay open --display 1 --rect 40 40 900 500 --drag --guides on --overlay-png /tmp/overlay.png
bin/quickshotctl overlay open --display 1 --rect 300 100 600 900 --ratio 9:16
bin/quickshotctl spotlight toggle
```

Choose the actual window ID from `sources`; IDs change between sessions.
`--insets` means **top, right, bottom, left** in logical screen points. The example
removes 87 points of browser chrome; inspect the current window before choosing
insets. Alternatively use `--display ID --rect X Y WIDTH HEIGHT`, in display-local
top-left coordinates. The whole region must fit one display.

This records the visible **display region**, so keep the intended window in place
and unobscured until `stop`. It captures the cursor. Audio is off unless you add `--mic default` (or a mic name) and/or `--system-audio`. Automatic
recordings do not change the clipboard, open Finder, or add to capture history.
Manual selection and recording retain their existing behavior.

Every command emits JSON and returns nonzero on failure. `start` confirms the
stream started; `stop` waits for the recording output to finish writing the MP4.
Existing output files are never overwritten. `status` reports recording state,
path and elapsed time; `mark` stores approximate elapsed timestamps in the
adjacent `demo.mp4.markers.json` file for editing. Markers are recorded from stream
start confirmation, so inspect nearby frames for exact cuts.

The controls use a private `0700` mailbox in
`~/Library/Application Support/QuickShot/Control`, with `0600` request files,
owner checks and expiring requests. There is no network listener. Keep the
updated app running. A timeout is an uncertain outcome: inspect `status` before
retrying `start` or `stop`. `--timeout SECONDS` precedes the command (default 45,
maximum 300). `sources` lists available display and window metadata.
`context` reports the app, window title and page or document of the frontmost
window (`context --app Chrome` for the frontmost window of one app): the same
reading Send to Pushkin attaches.

`overlay open` also takes `--ratio 16:9|9:16|1:1|4:5`, `--drag` (makes `--rect` as a mouse drag would, so it snaps; `--no-snap`
to skip it), `--guides on|off` and `--overlay-png` (the overlay itself as drawn, guides included), and reports the
ratio and the pixel size a recording of the selection would have. `spotlight on|off|toggle|status` drives the camera
spotlight while the bubble shows and reports the bubble and presenter frames and whether the shortcut is live.

Client protocol checks: `python3 -m unittest discover -s tests -v`.

`start` also takes `--quality standard|high` (default: the menu choice), `--capture-fps N`, `--queue-depth 3-8` and
`--guides` (shows the guides over the region, not in the video), `--keep-tracks` (keeps the lossless per-source audio next to the MP4). `stop` returns `stats`: frames
written, frames dropped because the encoder was busy, refreshes skipped by pacing, slots filled with
the frame before, audio buffers, codec and bitrate.

## Recording benchmark

`tests/bench/bench.sh [--display ID] [--seconds 60]` measures a recording end to end against the running
app. It covers the display with a test pattern that changes on every refresh (a frame counter barcode, a
flash each second) and plays white noise with a burst on each flash into BlackHole (`brew install
blackhole-2ch`, nothing is heard). It records the whole display at full resolution with the camera, the
BlackHole input as the mic and computer audio, samples CPU, GPU and energy, then reads every frame back:
missed slots (timing gaps longer than one frame), dropped and duplicated pattern frames, uneven spacing, A/V offset and drift, audio bandwidth against the flat
noise, clipping, dropouts, and how many refreshes the pattern itself missed (the Mac stuttering).
