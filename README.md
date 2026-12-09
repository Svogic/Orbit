# Orbit

360° photos for iPhone 13.

- Guided capture: follow the dots (1x with ARKit, or 0.5x Ultra-Wide)
- Exposure, white balance and focus lock on the first shot
- Multi-band stitching on the GPU, 4K or 6K output, mip-mapped sampling for crisp detail
- Parallax correction (1x mode): ground plane + scene-depth reprojection from ARKit camera positions
- Sky protection: exposure lock biased darker so bright skies don't clip
- Hue-preserving highlight rolloff (no cyan halos around clouds)
- Shutter is gated on motion blur (slower dim light = steadier hold required)
- Memory-aware stitching with cancel, plus an optional ghost-reduction mode
- Built-in viewer with gyro look-around
- Gallery: every stitched 360° is saved inside the app automatically (also visible in the Files app), with share, save to Photos and delete
- Stitching pauses safely (shots kept) if you leave the app, instead of crashing
- Saved with GPano metadata so Google Photos, Facebook and most 360 viewers open it as a sphere (Apple Photos shows it as a flat panorama)
- 1x mode captures full 12MP 4:3 frames (ARKit high-resolution capture) for sharper results

## Build

1. Push this folder to a new GitHub repo.
2. Open **Actions** and run **Build unsigned IPA** (it also runs on every push).
3. Download **Orbit-ipa** from the run's Artifacts and sideload it (Sideloadly, AltStore).

Bundle ID: `com.local.Orbit`. Requires iOS 17 or later.
