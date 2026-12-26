# QuickShot X demo (OBS killer, face-free)

20-second square HyperFrames composition, 1080 x 1080, 30 fps. Minimal text, zero webcam/face footage, focused on screenshots and the new video recording features.

- 0 to 5.5 s: Freeze, annotate, paste (real 12-simulator screen capture freezing on fn + Ctrl, dragged selection, box + arrow annotation, clipboard flash).
- 5.5 to 11.5 s: Snap to any format (live 12-simulator capture with QuickShot selection snapping across 16:9, 9:16 with Shorts/Reels safe-area guides, and 1:1).
- 11.5 to 16.5 s: Record 60 fps, no OBS (real QuickShot screen recording with live mic + Mac audio HUD and instant MP4 on clipboard).
- 16.5 to 20.0 s: Open-source end card (github.com/dertuman/quickshot).

Render: `npx --yes hyperframes@0.9.12 render . -o output/quickshot-obs-killer.mp4 --workers 2 --fps 30 --quality looks --strict`

## Suggested X copy

Stop opening OBS just to record a 20-second clip.

I built QuickShot for Mac to handle screenshots and 60 fps screen recordings from one shortcut:

- fn + Ctrl freezes all monitors. Drag, drop an arrow or box, Space copies it.
- Snap your recording region to 16:9, 9:16, 1:1 or 4:5 with thirds and Shorts guides (G) that stay out of the video.
- Hardware-encoded 60 fps H.264 / HEVC with 48 kHz mic + Mac audio. Hit stop and the MP4 is on your clipboard in under a second.

Free forever, local, MIT open source:
github.com/dertuman/quickshot
