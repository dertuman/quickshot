# QuickShot X launch: new cut

## Ready for review, not posted

A 24-second, 1920 × 1080, 60 fps HyperFrames video. Real QuickShot interactions on a purpose-built sample workspace, not a recreated QuickShot interface. No face, webcam, personal windows, private conversations, or recorded private audio. No paid generation APIs.

**Video:** [quickshot-x-launch.mp4](output/quickshot-x-launch.mp4)

## Reference and editorial direction

Studied the original 23.5-second X video at https://x.com/AlexTKarslake/status/2108883824251642021 (provided local original). Its strong elements were a warm dark background, short headlines, recognizable keyboard caps, large product view, a coherent dashboard/chat scenario, animated actions, and a restrained open-source close. The new version keeps that visual rhythm and 16:9 format with new live QuickShot screen captures rather than a sequence of text slides or unrelated simulator footage.

| Time | What is shown |
| --- | --- |
| 0–7.5 s | Actual instant freeze, drag, red arrow and box, Space-copy and pasted PNG in the sample chat. |
| 7.5–14.3 s | Actual 16:9 overlay, recording border, changing chart, and stop; recording uses QuickShot's hardware High Quality HEVC preset. |
| 14.3–17.7 s | Actual QuickShot MP4 output of the chosen region, not a fabricated recording. |
| 17.7–21.2 s | Actual 9:16 selection, thirds and Shorts/Reels safe-area guides, then recording border. |
| 21.2–24 s | QuickShot logo, actual annotation image, repository link. |

## Feature audit

Read README.md and relevant implementation paths in Sources:

- `main.swift`: all-display frozen selection, click-to-select window, drag, move/resize, arrow/line/box, undo, full-resolution clipboard PNG, capture flash, 100-item history, manual recording stop and clipboard file.
- `QuickChat.swift`, `QuickPicker.swift`, `T3Send.swift`, `ChatTarget.swift`, `ScreenContext.swift`: T / Both Command sends a screenshot into T3, with app/window/page context and optional `scripts/where` source locator. No real thread was created during filming.
- `RecordingWriter.swift`, `RecordingAudio.swift`: hardware H.264/HEVC, High Quality preset, even 60 fps cadence; mic + Mac audio kept lossless during capture, mixed once with limiter, 48 kHz AAC final audio.
- `AspectGuides.swift`: standard ratios 16:9, 9:16, 1:1, 4:5; G toggles thirds and vertical safe areas.
- `CameraBubble.swift`, `SpotlightShortcut.swift`: draggable/resizable round camera bubble and right Option spotlight toggle. Deliberately not activated. No camera footage.
- `Automation.swift`, `bin/quickshotctl`: local same-user controls; the new silent recording clips used these controls, not manual recording. Automatic stop writes the chosen output path but does not alter clipboard/history; manual stop's file-to-clipboard behavior was checked in source, not demonstrated in this capture.

## A real issue found during filming

The running installed build returned a 720 × 1280, 60 fps H.264 file with the guide overlay visibly baked in when recording with `--guides`. This contradicts the README and the intended ScreenCaptureKit exclusion. The new video shows the actual guide controls only and **does not promise guides are absent from the recorded file**. The failing clip is preserved locally at `review/portrait-recording.mp4` for investigation, not in the published cut. No QuickShot code changed.

The landscape recording was 2016 × 1134 HEVC at 60 fps, High Quality, 13.72 Mb/s target, encoder busy drops 0; silent automated stop returned in 0.15 s on this machine. This is a measured sample, not a promise for every recording, especially with audio.

## Post copy

I got tired of opening OBS for a 10 second clip. So I built QuickShot for Mac.

fn + Ctrl, drag, annotate, copy or record at 60 fps with mic + Mac audio. Send screenshots straight to your AI agents, too.

Free and open source: github.com/dertuman/quickshot

## Final quality checks

- HyperFrames v0.9.12 lint: 0 errors, 6 structural organization warnings. Strict render with no best-effort fallback completed.
- H.264, yuv420p, 1920 × 1080, exactly 24 seconds, 1,440 frames at 60 fps, silent.
- Extracted and inspected all 1,440 frames as contact sheets, then inspected a higher-resolution 4 fps review and full-resolution beats. No private content, face, black interruptions, misplaced titles, or missing media. The end-card fade is intentional.
- Decoded all frames with ffmpeg -xerror and checked each presentation timestamp. Compared the 1,272 continuous-footage frames against their source clips (minimum SSIM 0.9305, all above 0.90). See review/frame-check.txt.
- QuickShot control-client unit tests: 6/6 passed.
- Exact approved video SHA256: fe838a45f5de0ed15e57f046652f07eb3667e021e2772ea595e6f8d789db73a8
- Exact post.txt SHA256: 952b792959f524e9270d3041aace9b3e84f076b888c619569ba7119a8a668457

Re-render from this directory:

`npx --offline hyperframes@0.9.12 render . -o output/quickshot-x-launch.mp4 --workers 2 --fps 60 --quality looks --strict --no-best-effort --video-frame-format png`
