#!/usr/bin/env sh

. "$HOME/.config/sketchybar/settings.sh"
focused="${FOCUSED_WORKSPACE:-$(aerospace list-workspaces --focused 2>/dev/null)}"
[ -n "$focused" ] || exit 0

# Paint immediately; the asynchronous snapshot reconciles missed events.
set --
for workspace in $WORKSPACES; do
  if [ "$workspace" = "$focused" ]; then
    set -- "$@" --set "aerospace.$workspace" drawing=on \
      background.color="$BLUE" icon.color="$GREEN" label.color="$GREEN"
  elif [ -z "$PREVIOUS_WORKSPACE" ] || [ "$workspace" = "$PREVIOUS_WORKSPACE" ]; then
    set -- "$@" --set "aerospace.$workspace" \
      background.color="$BG" icon.color="$FG" label.color="$FG"
  fi
done
[ "$#" -eq 0 ] || sketchybar "$@"
"$HOME/.config/sketchybar/plugins/aerospace_workspaces.sh" &
