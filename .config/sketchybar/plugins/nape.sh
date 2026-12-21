#!/usr/bin/env sh

. "$HOME/.config/sketchybar/settings.sh"

CONFIG_DIR="$HOME/.config/sketchybar"

set_available() {
  orientation=$1
  label=$2
  image="$CONFIG_DIR/assets/keychron_nape_${orientation}.png"
  [ -r "$image" ] || image="$CONFIG_DIR/assets/keychron_nape_0.png"

  sketchybar \
    --set "$NAME" drawing=on label="$label" label.color=$FG \
    --set nape_icon drawing=on background.image="$image"
}

set_unavailable() {
  sketchybar \
    --set "$NAME" drawing=off \
    --set nape_icon drawing=off
}

if [ "$SENDER" = "nape_status_changed" ]; then
  if [ "$STATUS" = "ok" ] && [ -n "$ORIENTATION" ] && [ -n "$DPI" ]; then
    set_available "$ORIENTATION" "${DPI} DPI"
  else
    set_unavailable
  fi
  exit 0
fi

SOURCE="$CONFIG_DIR/helpers/nape-status.swift"
CACHE_DIR="${TMPDIR:-/tmp}/sketchybar"
HELPER="$CACHE_DIR/nape-status"

mkdir -p "$CACHE_DIR"
if [ ! -x "$HELPER" ] || [ "$SOURCE" -nt "$HELPER" ]; then
  if ! /usr/bin/swiftc -O "$SOURCE" -o "$HELPER" 2>/dev/null; then
    set_unavailable
    exit 0
  fi
fi

result="$("$HELPER" 2>/dev/null)"
case "$result" in
  'OK: '*)
    status=${result#OK: }
    orientation=${status%%°*}
    dpi=${status#*| }
    set_available "$orientation" "$dpi"
    ;;
  'Nape: '*)
    set_unavailable
    ;;
  *)
    set_unavailable
    ;;
esac
