# QuickShot X demo

24-second square HyperFrames composition, 1080 × 1080, 30 fps. Captions are designed to work muted in the X feed.

- 0–6 s: still from an actual QuickShot recording, with editorial selection and arrow overlays showing the screenshot workflow.
- 6–13 s: actual QuickShot capture of a product verification workflow.
- 13–20 s: actual QuickShot recording with the camera bubble; microphone and system audio features shown with captions (source audio intentionally muted).
- 20–24 s: open-source end card.

Source media are trimmed from the owner's existing December 5–6 recordings, not a new live recording. Review the footage before public posting.

Render: `npx --yes hyperframes@0.9.12 render . -o output/quickshot-x.mp4 --workers 2 --fps 30 --quality looks`

## Suggested X copy

Three things I do constantly when working with AI agents: take screenshots, record short videos and explain what's happening with my mic.

I built QuickShot to do all three with one shortcut on Mac. Select a region, annotate it or record it with mic and computer audio. It's on your clipboard as soon as you stop.

Free and open source: github.com/dertuman/quickshot
