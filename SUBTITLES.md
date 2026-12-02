# Subtitles in PiP (fork addition)

Fork of [PoomSmart/YouPiP](https://github.com/PoomSmart/YouPiP) that adds
burn-in subtitles to the Picture-in-Picture window. Upstream YouPiP has no
subtitle support; see upstream issue #82 ("Display subtitle in PiP", open
since Nov 30, 2022).

## Status: implemented, NOT tested on device

The code in `PiPSubtitles.x` compiles against the header names in
PoomSmart's `YouTubeHeader` repo (dump dated Nov 22, 2026), but it has not
been built with Theos, injected into YouTube, or run on an iPhone. Treat
every claim below as "designed to", not "verified to". The design is
deliberately fail-safe: if any caption lookup, pixel-format check, or
buffer copy fails, the original frame is enqueued untouched and PiP behaves
exactly like upstream.

## Why burn-in

On iOS, the PiP window is owned by the system and shows only the frames
from YouTube's `AVSampleBufferDisplayLayer`. YouTube's caption overlay view
is not in that window at all, so there is nothing to un-hide. PoomSmart's
comment on #82 is the same conclusion: "Not the same story with
AVSampleBufferDisplayLayer".

The Android Morphe "Show captions in picture-in-picture" setting does not
transfer: on Android, PiP keeps the app's player view hierarchy (including
its caption overlay), so Morphe only has to stop YouTube hiding that overlay
in PiP. On iOS the overlay is absent, so the text has to be composited into
the frames themselves before they reach the PiP layer.

## How it works

`PiPSubtitles.x`, in three parts:

1. **Caption snapshot (main thread).** `YTFormat3CaptionViewController`'s
   `_currentCaptions` (`MLFormat3Captions`, the same KVC path PoomSmart's
   `YouGetCaption` tweak uses to copy a transcript) is enumerated via its
   `captions` `YTIntervalTree` into an immutable list of
   `(startTime, endTime, text)` from `MLCaption` / `MLCaptionSegment`. The
   snapshot refreshes throttled from `viewDidLayoutSubviews` and from a
   0.25 s timer while PiP is active. Two defensive, KVC-only fallbacks
   (both from the YouTube 15.x class dump, absent from the current
   `YouTubeHeader`, unverified on 21.x) are also read: `_captionsHidden`
   clears the snapshot when YouTube says captions are hidden, and
   `_visibleCaptions` — the set YouTube itself computed as visible — is
   preferred as the fallback text. A scan of the caption view's `UILabel`s
   is kept as a last-resort fallback, in case a frame's presentation
   timestamp does not line up with caption start/end times on a given
   YouTube version, after a seek, or at a live edge.
2. **PiP-active tracking.** Set from `AVPictureInPictureController`
   `-startPictureInPicture` / `-stopPictureInPicture`. PiP delegate
   callbacks and `MLPIPController` activation are deliberately not hooked
   here, so YouTube's own PiP bookkeeping (already hooked by `Tweak.x`) is
   never double-wrapped.
3. **Frame burn-in (decoder thread).** `AVSampleBufferDisplayLayer`
   `-enqueueSampleBuffer:` is hooked. Only when the new Settings toggle is
   on, PiP is active, Legacy PiP is off, and a caption covers the frame's
   presentation timestamp (or the fallback label text is fresh) is a copy
   of the pixel buffer made, a semi-transparent pill + white bold text
   blended into the bottom strip of the copy, and a new sample buffer
   (built with `CMSampleBufferCreateForImageBuffer`, preserving the
   original timing and attachments) enqueued instead. All other frames
   pass through with zero copies.

## What is supported / not supported

- Supported pixel formats: 8-bit NV12 (`420YpCbCr8BiPlanarVideoRange` /
  `FullRange`) and `32BGRA` only. 10-bit / HDR formats pass through
  unmodified rather than risk corrupting the frame — captions will simply
  not appear on those videos.
- Only the modern SBDL PiP path. With **Legacy PiP** on, this feature does
  nothing (the toggle is still shown; the hook returns early).
- Only the caption track already selected in the YouTube player. There is
  no language picker in this fork; change the track in YouTube as usual.
  If captions are off in the player, `_currentCaptions` should be empty
  and nothing is burned in.
- Copying and blending a frame costs CPU. It only happens while PiP is
  active and a caption is on screen; uncaptioned frames are untouched.
- **Two runtime unknowns that can make the hook silently do nothing:**
  `AVSampleBufferDisplayLayer -enqueueSampleBuffer:` is deprecated in
  favour of the layer's `sampleBufferRenderer`; if the installed YouTube
  enqueues via the renderer (or via `HAMSBDLSampleBufferRenderingView
  -enqueueSampleBuffer:` / `frameSource:didProduceSampleBuffer:` with a
  `HAMSampleBuffer` wrapper, the choke point in the 15.x dump), this
  hook never fires and captions never appear, with no crash. That is
  the first thing to check on device if the feature is inert. The
  replacement buffer is IOSurface-backed and carries the source pixel
  buffer's colour attachments, but HDR colour handling is still
  untested (see 10-bit note above).

## Settings

YouTube Settings → YouPiP → **Show subtitles in PiP** (on by default).
Takes effect without restart for frames enqueued after the toggle flips;
the snapshot timer only runs while PiP is active.

## Build

Same as upstream: iOS 15+ SDK and latest Theos, with `YTVideoOverlay`
cloned alongside this project (see README). `PiPSubtitles.x` is already
listed in the `Makefile` with `CoreGraphics`, `CoreMedia`, and `CoreVideo`
added to the frameworks.

## Test on device (to be done)

1. Build and inject alongside `YTVideoOverlay`, as with upstream YouPiP.
2. In YouTube, play a video with captions on, enter PiP, and confirm the
   current caption line appears at the bottom of the PiP window, updates
   as the video plays, and disappears in gaps between captions.
3. Confirm inline playback is unchanged (no burned-in duplicate captions
   — burn-in must only happen while PiP is active).
4. Confirm PiP with captions off shows no text, and PiP on a 10-bit/HDR
   video does not crash or corrupt frames.
5. If captions never appear: the first suspect is header drift — check
   whether `_currentCaptions` / `_captionOverlayViewController` still
   exist in the installed YouTube version, and whether sample-buffer
   presentation timestamps line up with `MLCaption.startTime`/`endTime`.
   The fallback label scan is the diagnostic for the second case: if the
   inline caption label text is present but PTS lookup never matches,
   captions will still appear (up to ~1 s stale) via the fallback.

## Files changed in this fork

- `PiPSubtitles.x` (new) — all subtitle logic.
- `Header.h` — `PiPSubtitlesKey`.
- `Settings.x` + `en.lproj/Localizable.strings` — the toggle.
- `Makefile` — new file + frameworks.
- `SUBTITLES.md` (this file) + a note in `README.md`.
