#!/usr/bin/env sh

battery_info="$(pmset -g batt 2>/dev/null)"
case "$battery_info" in
  *'AC Power'*) icon= ;;
  *) icon= ;;
esac
percent=${battery_info%%\%*}
percent=${percent##*[!0-9]}
case "$battery_info" in
  *%*) label="${percent:---}%" ;;
  *) label='--' ;;
esac
sketchybar --set "$NAME" icon="$icon" label="$label"
