# Zoomer

Zoomer is a Swift Wayland screen zoomer. Swift imports Wayland, EGL/OpenGL, GIO, and PipeWire C APIs directly through Clang module maps. 
Capture defaults to the compositor's `zwlr_screencopy_manager_v1` protocol, with XDG Desktop Portal ScreenCast and PipeWire retained as an explicit alternate backend.
EGL/OpenGL renders the captured desktop. 

## Project shape

- `Sources/main.swift`: camera, zoom inertia, flashlight state, and app logic in Swift.
- `Sources/Portal.swift`: XDG ScreenCast request/response flow through imported GIO APIs.
- `Sources/PipeWireCapture.swift`: stream format negotiation, frame acquisition, and format parsing through imported PipeWire APIs.
- `Sources/WlrScreencopy.swift`: direct output capture and multi-output layout composition.
- `Sources/WaylandWindow.swift`: wlr-layer-shell overlay (XDG toplevel for the render smoke window), keyboard/pointer input, cursor theme, EGL context, and GL renderer through imported Wayland/EGL/OpenGL APIs.
- `Sources/shaders`: GLSL for image placement and the flashlight effect.
- `Modules`: Clang module maps and umbrella headers exposing installed system APIs to Swift.
- `build.sh`: direct compiler and linker invocation. `pkg-config` supplies system flags; no Swift package manager is used.

Run `./build.sh` and then `./build/zoomer`. By default, Zoomer first creates an unmapped wlr-layer-shell surface so the compositor selects the current output before screencopy begins. It then captures each active output through `zwlr_screencopy_manager_v1`, rotates each frame to match its `wl_output` transform, and composes them at their compositor-reported logical positions. The layer surface is mapped only after capture, and the initial view is aligned to the selected display. Layer-shell surfaces bypass Niri's normal toplevel open animation, leaving the compositor's animations enabled for other apps. Use `./build/zoomer --capture portal` to use XDG ScreenCast and PipeWire instead. `./build/zoomer --window-smoke` opens an XDG window with a synthetic image to exercise the GL shaders and input path without starting capture. Zoom and motion values can be set in `~/.config/zoomer/config` or loaded from another file with `--config FILE`; supported keys are `min_scale`, `scroll_speed`, `drag_friction`, and `scale_friction`. `config.example` shows the format. Press `r` to reload the selected config file.

Launching Zoomer again replaces a previous instance, which also recovers a stuck overlay. Set `ZOOMER_DEBUG=1` to log output selection, capture, alignment, and first-frame submission details.

The default path requires a compositor that advertises both `zwlr_screencopy_manager_v1` and `zwlr_layer_shell_v1`; these protocols are not part of core Wayland. The portal alternate requires an XDG ScreenCast portal and PipeWire backend. The portal requires user approval; `--remember-permission` can request a persistent grant on portal v4 or newer.

`wayland-scanner` generates xdg-shell, wlr-screencopy, and wlr-layer-shell protocol metadata. The generated C glue is compiled as part of the build because Wayland requires interface metadata; there is no hand-written C wrapper. Pass `--static-swift-runtime` to the build script to add `swiftc -static-stdlib` when static runtime libraries are included in the Swift toolchain.

## System requirements

A Swift compiler, C compiler, `wayland-scanner`, `wayland-protocols`, and `pkg-config` are required, along with development headers and libraries for Wayland client/cursor, EGL/OpenGL, GIO, and PipeWire. No dependency installation or package resolution is performed by this project.
Static Swift runtime linking is optional; the default executable uses the
installed Swift runtime dynamically. The static option requires Swift static runtime libraries
in the toolchain; the current installed toolchain lacks them and reports this
instead of attempting a broken link.

The direct capture path was exercised on the active two-display Niri session, including one rotated output. The portal alternate is available in this session but still needs a successful PipeWire format-negotiation run.

## Controls

- `f`: toggle flashlight
- `m`: mirror image
- `0`: reset pan, zoom, and mirror
- `=` / `-` or scroll: zoom
- Ctrl+scroll while flashlight is active: change its radius
- Drag with left mouse button: pan
- `q` / Esc: quit
