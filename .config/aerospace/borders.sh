#!/usr/bin/env sh

# Sway's default focused child border (#4c7899).
focused_color=0xff4c7899

# WindowServer can report a close before AeroSpace updates its window tree.
if [ "${SENDER:-}" = space_windows_change ]; then sleep 0.1; fi

# Serialize overlapping AeroSpace and SketchyBar callbacks before querying focus.
cache="$HOME/Library/Caches/aerospace-borders"
mkdir -p "$cache" || exit 1
tries=0
until shlock -f "$cache/lock" -p "$$"; do
  tries=$((tries + 1))
  [ "$tries" -lt 20 ] || exit 0
  sleep 0.02
done
trap 'rm -f "$cache/lock"' EXIT

windows=$(aerospace list-windows --workspace focused --format '%{window-is-fullscreen}') || exit 0
color=0x00000000
case "$windows" in
  *true*) ;;
  *false*false*) color=$focused_color ;;
esac

# JankyBorders tracks focus itself. Reapplying the style redraws its windows.
if pid=$(pgrep -x -u "$(id -u)" borders); then
  if [ -f "$cache/state" ] && read -r previous < "$cache/state" && [ "$previous" = "$pid $color" ]; then
    exit 0
  fi
  borders active_color="$color" || exit 1
  printf '%s %s\n' "$pid" "$color" > "$cache/state"
else
  printf '%s %s\n' "$$" "$color" > "$cache/state"
  rm -f "$cache/lock"
  trap - EXIT
  exec borders style=square width=1.0 active_color="$color" inactive_color=0x00000000 hidpi=on
fi
