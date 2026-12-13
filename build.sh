#!/usr/bin/env bash
set -euo pipefail

swift_options=()
while (($#)); do
  case "$1" in
    --static-swift-runtime)
      runtime_dir=$(swiftc -print-target-info | sed -n '/"runtimeResourcePath"/s/.*: "\(.*\)".*/\1/p')
      static_args_file="$(cd "$runtime_dir/.." && pwd)/swift_static/linux/static-stdlib-args.lnk"
      if [[ ! -f "$static_args_file" ]]; then
        printf 'This Swift toolchain does not provide static Swift runtime libraries (%s is missing).\n' "$static_args_file" >&2
        exit 1
      fi
      swift_options+=(-static-stdlib)
      ;;
    --help|-h)
      printf 'Usage: %s [--static-swift-runtime]\n' "$0"
      printf '  --static-swift-runtime  Link the Swift standard library into the executable\n'
      exit 0
      ;;
    *)
      printf 'Unknown build option: %s\n' "$1" >&2
      exit 2
      ;;
  esac
  shift
done

ROOT=$(cd -- "$(dirname -- "$0")" && pwd)
BUILD="$ROOT/build"
mkdir -p "$BUILD/modules"

modules=(gio-2.0 wayland-client wayland-cursor wayland-egl egl gl libpipewire-0.3)
protocol_data=$(pkg-config --variable=pkgdatadir wayland-protocols)
protocol_xml="$protocol_data/stable/xdg-shell/xdg-shell.xml"
wayland-scanner client-header "$protocol_xml" "$BUILD/xdg-shell-client-protocol.h"
wayland-scanner private-code "$protocol_xml" "$BUILD/xdg-shell-protocol.c"
sed 's/WL_PRIVATE const/const/' "$BUILD/xdg-shell-protocol.c" > "$BUILD/xdg-shell-exported.c"
wayland-scanner client-header "$ROOT/Protocols/wlr-screencopy-unstable-v1.xml" "$BUILD/wlr-screencopy-client-protocol.h"
wayland-scanner private-code "$ROOT/Protocols/wlr-screencopy-unstable-v1.xml" "$BUILD/wlr-screencopy-protocol.c"
sed 's/WL_PRIVATE const/const/' "$BUILD/wlr-screencopy-protocol.c" > "$BUILD/wlr-screencopy-exported.c"
wayland-scanner client-header "$ROOT/Protocols/wlr-layer-shell-unstable-v1.xml" "$BUILD/wlr-layer-shell-client-protocol.h"
wayland-scanner private-code "$ROOT/Protocols/wlr-layer-shell-unstable-v1.xml" "$BUILD/wlr-layer-shell-protocol.c"
sed 's/WL_PRIVATE const/const/' "$BUILD/wlr-layer-shell-protocol.c" > "$BUILD/wlr-layer-shell-exported.c"
read -r -a cc_cflags <<< "$(pkg-config --cflags wayland-client)"
cc -std=c11 -Wall -Wextra -Wpedantic -fPIC "${cc_cflags[@]}" \
  -c "$BUILD/xdg-shell-exported.c" -o "$BUILD/xdg-shell-protocol.o"
cc -std=c11 -Wall -Wextra -Wpedantic -fPIC "${cc_cflags[@]}" \
  -c "$BUILD/wlr-screencopy-exported.c" -o "$BUILD/wlr-screencopy-protocol.o"
cc -std=c11 -Wall -Wextra -Wpedantic -fPIC "${cc_cflags[@]}" \
  -c "$BUILD/wlr-layer-shell-exported.c" -o "$BUILD/wlr-layer-shell-protocol.o"
read -r -a pkg_cflags <<< "$(pkg-config --cflags "${modules[@]}")"
read -r -a pkg_libs <<< "$(pkg-config --libs "${modules[@]}")"

swift_args=()
for flag in "${pkg_cflags[@]}"; do
  swift_args+=(-Xcc "$flag")
done

swiftc "${swift_options[@]}" -module-cache-path "$BUILD/modules" \
  -I "$ROOT/Modules/CWayland" \
  -I "$ROOT/Modules/CWaylandCursor" \
  -I "$ROOT/Modules/CXDG" \
  -I "$ROOT/Modules/CGraphics" \
  -I "$ROOT/Modules/CGIO" \
  -I "$ROOT/Modules/CPipeWire" \
  -I "$ROOT/Modules/CWlrScreencopy" \
  -I "$ROOT/Modules/CWlrLayerShell" \
  -I "$BUILD" \
  "${swift_args[@]}" \
  "$ROOT/Sources/main.swift" "$ROOT/Sources/Portal.swift" "$ROOT/Sources/WaylandWindow.swift" "$ROOT/Sources/PipeWireCapture.swift" "$ROOT/Sources/WlrScreencopy.swift" \
  "$BUILD/xdg-shell-protocol.o" "$BUILD/wlr-screencopy-protocol.o" "$BUILD/wlr-layer-shell-protocol.o" \
  "${pkg_libs[@]}" \
  -Xlinker -export-dynamic \
  -o "$BUILD/zoomer"
