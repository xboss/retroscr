# retroscr

[简体中文](README_CN.md)

A CRT post-processing tool for the macOS desktop. retroscr uses Rust and Metal for GPU rendering, with a thin native Objective-C bridge for ScreenCaptureKit, AppKit, and CoreVideo. It does not inject code into target processes or require any modifications to target applications.

This is an independent, minimal implementation inspired by ShaderGlass. It does not include ShaderGlass source code or RetroArch shader assets.

## Features

- Real-time capture of the primary display (up to 60 FPS requested; the actual frame rate depends on the system's screen update rate and GPU performance).
- An always-on-top, borderless, click-through desktop overlay that allows underlying applications to continue receiving keyboard and mouse events.
- Excludes its own windows from capture by process ID, falling back to window IDs if the process cannot be found. Capture will not start if the overlay cannot be excluded.
- Menu bar controls, five effect presets, and a custom settings window with six adjustable parameters, real-time updates, and automatic saving. Disabling the overlay stops capture. Display changes, system sleep, or logout disable the overlay; simply enable it again to resume.
- Retina output, no CPU pixel readback, no audio capture, and no saving or uploading of screen data.
- The system cursor is not captured, so the actual cursor remains sharp. No Accessibility permissions are required.

## Build and Run

Requirements: macOS 13 or later, a Metal-capable GPU, stable Rust, and Xcode Command Line Tools.

```sh
# Skip the corresponding steps if Rust and/or Xcode CLT are already installed
xcode-select --install
# Install Rust from https://rustup.rs/

# After extracting the source code, run the following in the retroscr directory
cargo test
./scripts/package-macos.sh
open dist/retroscr.app
```

On first launch, grant screen recording permission in **System Settings → Privacy & Security → Screen & System Audio Recording** (called **Screen Recording** on older versions of macOS). After granting permission, quit and relaunch `retroscr.app`. It is recommended to run the same app bundle from a consistent location, as rebuilding or moving the app may cause macOS to request permission again.

For debugging, you can also run `cargo run --release`. However, launching from Terminal may cause screen recording permissions to be attributed differently. Running the `.app` bundle is recommended. To view logs, run:

```sh
./dist/retroscr.app/Contents/MacOS/retroscr
```

Do not run multiple instances at the same time, as one instance may capture another. Use **Quit retroscr** in the menu bar to exit normally. If the menu bar item is hidden because of the display notch or limited space, use Activity Monitor to terminate retroscr, or run `killall retroscr`.

## Menu Bar Controls

After launching, **RS** or **RS On** appears in the upper-right corner of the menu bar. Soft CRT is automatically enabled on first launch. Subsequent launches restore the last selected preset or Custom mode.

| Menu item | Description |
| --- | --- |
| Disable overlay / Enable overlay | Stop or start screen capture and the overlay |
| Soft CRT | Subtle scanlines and RGB mask (default; suitable for text) |
| Classic CRT | More pronounced scanlines, RGB mask, and vignette |
| Scanlines only | Scanlines without geometric distortion or an RGB mask |
| Curved CRT | Simulates a curved CRT screen; the displayed image near the edges may not align with the actual click positions |
| Passthrough | No effects; useful for checking image alignment and orientation |
| Custom | Restore the last saved custom parameters |
| Settings... | Open the CRT settings window (keyboard shortcut: Command+,) |
| Screen Recording Settings... | Open the system permission settings |
| Quit retroscr | Quit the application |

Curved CRT mode changes only the visual appearance and does not remap mouse coordinates. Soft CRT is recommended for everyday desktop use. The floating window stays above ordinary applications but below the system menu bar, Dock, and certain system windows. It is not a display driver and therefore cannot guarantee coverage of all exclusive fullscreen content, protected video, or system security interfaces.

## Custom Settings (v0.2.0)

Select **RS → Settings...** from the menu bar to open the native settings window. The settings window always stays above the overlay. Dragging a slider updates the overlay immediately, even when the desktop is static. No application restart or Metal pipeline recreation is required. Parameters can also be adjusted while the overlay is disabled and will take effect the next time it is enabled.

| Parameter | Range (UI) | Description |
| --- | --- | --- |
| Scanlines | 0–100%, step 0.5% | Scanline darkening intensity |
| RGB mask | 0–100%, step 0.5% | RGB mask intensity |
| Curvature | 0–25%, step 0.5% | Screen curvature simulation; 0% keeps the displayed image aligned with actual mouse click positions |
| Vignette | 0–100%, step 0.5% | Vignette intensity |
| Scanline period | 2–12 px, step 0.5 px | Scanline period in physical pixels, not logical points |
| Brightness | 50–200%, step 1% | Brightness multiplier; 100% applies no compensation |

Selecting a preset applies its default parameters. Adjusting any slider automatically switches to Custom mode and saves the entire set of parameters. Switching to a built-in preset does not overwrite the last custom settings; select Custom again to restore them. **Restore Defaults** restores Soft CRT and resets the saved custom parameters. **Done** closes the window; the settings have already been saved.

Settings are persisted using `NSUserDefaults`. When running the `.app` bundle normally, they are stored in the `local.retroscr.app` preferences domain under the `CRTSettings.v1` key. No additional configuration files or dependencies are required. The preferences domain used when launching from the command line may differ from the one used by the `.app` bundle. Built-in presets use a scanline period of either 3 or 4 px, depending on the Retina scaling of the primary display. The custom period is fixed at the physical pixel value selected by the user.

In the normal process-based capture exclusion mode, the entire retroscr application is excluded from capture, including the settings window. In the rare window-ID-based fallback mode, the overlay is always excluded, along with any settings window found during window enumeration. If the settings window is hidden during enumeration and therefore not listed, it may appear in the captured image when opened later. The overlay itself will still not be captured recursively. The settings window stays above the overlay.

## Project Structure

```text
retroscr/
├── Cargo.toml
├── build.rs                 # Compiles and links the native system bridge
├── src/
│   ├── main.rs              # Rust entry point; starts the AppKit main loop
│   ├── preset.rs            # CRT parameters and unit tests
│   └── renderer.rs          # Rust Metal renderer and FFI
├── shaders/
│   └── crt.metal            # Fullscreen triangle and CRT fragment shader
├── native/
│   ├── bridge.h             # Rust / Objective-C ABI
│   └── bridge.m             # Capture, texture interop, windows, menus, and lifecycle
├── packaging/
│   └── Info.plist
├── scripts/
│   └── package-macos.sh     # Build, packaging, and ad-hoc code signing
└── .github/workflows/
    └── macos.yml            # GitHub Actions macOS build
```

## How It Works

```text
SCShareableContent + SCContentFilter (exclude self)
    -> SCStream (BGRA8, requested 60 FPS)
    -> CMSampleBuffer / CVPixelBuffer (IOSurface)
    -> CVMetalTextureCacheCreateTextureFromImage
    -> MTLTexture (no CPU readback/upload)
    -> Rust Metal Renderer
         -> single fullscreen triangle
         -> crt_fragment (scanlines / RGB mask / optional curvature)
    -> CAMetalLayer drawable
    -> NSWindow (floating, ignoresMouseEvents)
```

The native system bridge manages the AppKit main thread and ScreenCaptureKit callbacks. Screen capture and Metal rendering run on the same serial queue. The main thread updates menus, windows, and settings, publishing a complete snapshot of the CRT parameters through an atomic struct property so the rendering thread never observes a partially updated set of parameters. Consecutive slider changes are coalesced into redraw requests.

The GPU pipeline is initialized once, and each frame is rendered directly from the captured texture into the drawable. To keep resource lifetime management simple and reliable in this initial implementation, the renderer waits for GPU commands to complete after submission before releasing the `CVMetalTexture`. This does not involve CPU pixel readback, but it limits CPU/GPU execution overlap.

The latest `CVPixelBuffer` is retained so that presets can be changed even when the screen is static. The previous buffer is released when the next frame arrives. When pausing or shutting down, the overlay is hidden and stale callbacks are blocked before stopping the `SCStream`.

If GPU or WindowServer usage is high, change `CMTimeMake(1, 60)` to `CMTimeMake(1, 30)` in `native/bridge.m` to reduce the capture update rate. Effect intensity can be adjusted in the settings window. Built-in presets and parameter validation are defined in `src/preset.rs`, and the shader algorithms are implemented in `shaders/crt.metal`.

## References

- [Apple: Capturing screen content in macOS](https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-in-macos)
- [Apple: SCContentFilter](https://developer.apple.com/documentation/screencapturekit/sccontentfilter)
- [Apple: CVMetalTextureCacheCreateTextureFromImage](https://developer.apple.com/documentation/corevideo/cvmetaltexturecachecreatetexturefromimage)
- [metal-rs 0.33.0](https://docs.rs/metal/0.33.0/metal/)
