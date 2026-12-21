#!/usr/bin/env sh

. "$HOME/.config/sketchybar/settings.sh"

HELPER="$HOME/.config/sketchybar/helpers/corne-battery"

result="$($HELPER 2>/dev/null)"

if [ -n "$result" ]; then
  sketchybar --set "$NAME" icon="" label="$result%" label.color="$FG"
else
  sketchybar --set "$NAME" icon="" label="--/--%" label.color="$YELLOW"
fi
