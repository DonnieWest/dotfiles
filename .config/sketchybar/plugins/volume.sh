#!/usr/bin/env sh

. "$HOME/.config/sketchybar/settings.sh"

if [ "$SENDER" = "volume_change" ] && [ -n "$INFO" ]; then
  volume="$INFO"
  muted=false
  if [ "$volume" = "0" ]; then
    muted="$(osascript -e 'output muted of (get volume settings)' 2>/dev/null)"
  fi
else
  settings="$(osascript -e 'set volumeSettings to get volume settings' -e 'return (output volume of volumeSettings as text) & " " & (output muted of volumeSettings as text)' 2>/dev/null)"
  volume="${settings%% *}"
  muted="${settings#* }"
fi

if [ "$muted" = "true" ]; then
  sketchybar --set "$NAME" label="muted" label.color="$RED"
else
  sketchybar --set "$NAME" label="${volume:-0}%" label.color="$FG"
fi
