#!/usr/bin/env sh

. "$HOME/.config/sketchybar/settings.sh"
state="$(aerospace list-workspaces --all --format '%{workspace} %{workspace-is-focused}' 2>/dev/null)" || exit 0
[ -n "$state" ] || exit 0

visible=' '
focused=''
while read -r workspace active; do
  visible="$visible$workspace "
  if [ "$active" = true ]; then focused=$workspace; fi
done <<END
$state
END

set --
for workspace in $WORKSPACES; do
  case "$visible" in
    *" $workspace "*) drawing=on ;;
    *) drawing=off ;;
  esac
  if [ "$workspace" = "$focused" ]; then
    bg=$BLUE fg=$GREEN
  else
    bg=$BG fg=$FG
  fi
  set -- "$@" --set "aerospace.$workspace" drawing="$drawing" \
    background.color="$bg" icon.color="$fg" label.color="$fg"
done

# Don't overwrite a newer focus event with a stale snapshot.
[ -n "$focused" ] && [ "$(aerospace list-workspaces --focused 2>/dev/null)" = "$focused" ] || exit 0
sketchybar "$@"
