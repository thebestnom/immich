# Motion Photo playback: OnePlus findings and Immich MVP

## Purpose

Record the reverse-engineering findings from the supplied OnePlus Gallery 16.45.2 JADX extraction and the implementation direction for Immich. The goal is to reproduce the responsive Live/Motion Photo experience, not port OPlus's entire media framework.

## OnePlus Gallery findings

The Gallery viewer path investigated is **Olive**, not CoBox. CoBox (com.oplus.gallery.cobox) is a separate media/composition framework and should not be confused with the primary Live Photo viewer.

Relevant Olive-side classes identified in the JADX output:
- OLiveRenderer and OliveView: own the cover/video presentation and transition state.
- TextureOliveVideoView: owns the persistent video view/surface attachment.
- AVPlayer, AVPlayerDrawable and TBLPlayerWrapper: player abstraction and backend integration.
- PlayerVendor: backend selection.
- MediaPlayerFactory: creates the Live Photo player source.

Observed design characteristics:
1. Cover image and video are separate presentation layers/resources.
2. The video view is attached to its player surface as soon as the surface is available; the normal path does not repeatedly detach and reattach it around a seek.
3. Player preparation is coordinated with surface availability. A prepare request can be retained until the surface is ready.
4. The renderer has explicit cover/video states: COVER, COVER_TO_VIDEO, VIDEO and VIDEO_TO_COVER.
5. The transition is handled by a dedicated animation (350 ms in the inspected path), including transition reversal/interruption.
6. The embedded video can be read directly from the original container using a file descriptor plus byte offset and length. The inspected factory obtains the embedded range and passes it to the player rather than requiring an extracted temporary video file.
7. The inspected TBL wrapper configures a small buffer (minimum/maximum 1000 ms; initial and rebuffer thresholds 300 ms). These are configuration values, not measured startup timings.

The playback backend follows Android's hardware video-decoding path; the Gallery abstraction is more important to copy than its vendor-specific TBL implementation.

### OnePlus warm-swipe path (verified in JADX source)

The original Gallery archive was re-inspected specifically for swipe behavior. The relevant path is the photo-page slot system plus `PhotoOliveViewModel`, `OLiveRenderer`, and `AVPlayerDrawable`.

Observed source behavior:

1. The Gallery uses a reusable `PhotoPager` backed by RecyclerView holders and a `SlotScratch` manager. Holders are bound to page slots and receive attach/detach notifications; detaching a holder marks it inactive rather than directly destroying its page renderer.
2. Each Olive page owns an `OLiveRenderer` and a video drawable backed by an `AVPlayer`. The renderer maintains separate cover and video presentation layers.
3. `AVPlayerDrawable` queues prepare requests until its video surface is bound. On surface bind it installs the surface on the player and executes any pending prepare request. This makes surface availability and player preparation part of page setup, not work deferred until the user starts playback.
4. `PhotoOliveViewModel` explicitly distinguishes a user swipe from initial page entry (`isPhotoSlotChangedFormUserSlide`). On a qualifying swipe it marks the item `CAN_PLAY` and starts the player using the SUB playback path. The initial/non-swipe path does not automatically start the same preview.
5. Losing focus pauses the player / transitions back to the cover. The inspected detach callbacks do not themselves release the player. The renderer also recalculates the desired prepare position when focus changes.

What this establishes: OnePlus's warm swipe is primarily **pre-created page + retained renderer/player + attached surface + prepared player**, followed by playback on swipe. The inspected path does not establish that adjacent videos are actively decoded to a first frame before selection. So the earlier assumption that OnePlus must be decoding all neighboring videos was too strong.

Immich implication: prioritize keeping adjacent Motion Photo viewers/controllers and their native output surfaces alive, and prepare the source/player before selection. Do not continuously play every neighbor merely to force a first decoded frame; that spends decoder resources and is not supported by the source evidence. A small bounded prepared-player cache is the closer MVP.

The current Immich branch already calls `_loadVideo()` from `_initController` for Motion Photos even when their page is not current, so adjacent pages load/prepare their sources as soon as their native player views are created. The `_onPlaybackReady` handler returns early for non-current pages, so its later non-current playback branch is unreachable; it does not actually start adjacent playback. This means the current branch's warm path is source/player preparation and retained surface, not forced first-frame decoding. This is intentional and closer to the observed OnePlus lifecycle.

### CoBox distinction

The APK also contains com.oplus.gallery.cobox and libcobox.so. The native library includes an EGL/OpenGL HardwareBuffer-to-texture upload path (GxHardwareTexture) and audio processing/conversion exports. This is interesting infrastructure, but it is not the core Olive Live Photo playback path identified above. Immich does not need CoBox or a custom HardwareBuffer renderer for its MVP.

## Current Immich constraints

- Immich already chooses the correct source for local Motion Photos and server-managed assets. Preserve that logic.
- Local playback may use the embedded motion-video byte range; remote playback may use Immich's original/video resource.
- Do not make playback depend on OnePlus-specific metadata or file layout.
- The preview is currently 750 ms, with XMP presentation timestamp when a local still is available and a random fallback for missing/unusable metadata or remote-only assets. Remote-only playback does not download the full original just to inspect XMP.
- The still image must remain visible until a real video frame has rendered and playback reaches the selected preview start.
- Do not change mobile/pubspec.lock; the project owner manages it.

## MVP architecture

1. **Persistent native output:** create the player view once and keep its output surface attached. Do not detach/re-attach it for the initial preview.
2. **Cover as visibility gate:** keep the Flutter still-image overlay fully opaque while the native player prepares and decodes. Keep the native TextureView output visible underneath it; do not use alpha-zero on the native view as the cover.
3. **Prepare early:** preserve neighbor preloading and load the existing local or remote source as soon as the platform view/controller is available.
4. **Decode from the beginning:** start playback behind the cover immediately after the player is ready. Avoid the initial random-access seek to previewStart.
5. **Confirm a real frame:** use Media3's rendered-first-frame callback. It is distinct from player-ready or seek-issued notifications.
6. **Reveal at preview boundary:** once both conditions are true—(a) a frame has rendered and (b) playback position has reached previewStart—remove the cover.
7. **Return to cover:** pause when playback reaches stillTime, fade the cover back over the current frame, and reset to position zero only after the cover is fully opaque.
8. **Keep source selection independent:** the same rendering/playback lifecycle must work with both the existing local embedded-video source and Immich's server-managed video source.

### Deliberately out of scope for MVP

- Reimplementing TBLPlayer.
- CoBox integration.
- A custom MediaCodec decoder.
- A custom EGL/HardwareBuffer renderer.
- Replacing the current Flutter/native player integration.
- Reproducing OnePlus's exact animation curves or player buffer configuration.

## Current implementation status

The accompanying code change applies the MVP startup path in video_viewer.widget.dart:
- removes the startup seekToAndWaitForFrame(previewStart);
- starts decoding behind the still overlay;
- enables a one-page PageView cache on either side and loads adjacent Motion Photo sources as soon as their native player views are created, retaining their prepared player/view/surface for reuse on a swipe;
- keeps the native output attached and visible beneath the cover;
- gates reveal on both first-frame-rendered and preview position;
- avoids downloading a remote original solely to parse XMP, using a random future preview window for remote-only assets;
- avoids an additional seek at the end of the preview;
- retains the existing 750 ms window and source selection.

This is a source-level implementation only. It has not been compiled or tested on a device. Runtime validation is still required, especially for first-frame callback timing, platform-view compositing and server-managed assets.