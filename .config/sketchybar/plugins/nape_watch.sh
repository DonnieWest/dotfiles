#!/usr/bin/env sh

CONFIG_DIR="$HOME/.config/sketchybar"
SOURCE="$CONFIG_DIR/helpers/nape-status.swift"
CACHE_DIR="${TMPDIR:-/tmp}/sketchybar"
HELPER="$CACHE_DIR/nape-status"
PID_FILE="$CACHE_DIR/nape-watch.pid"
LOG_FILE="$CACHE_DIR/nape-watch.log"

mkdir -p "$CACHE_DIR"

if [ ! -x "$HELPER" ] || [ "$SOURCE" -nt "$HELPER" ]; then
  compiled="$HELPER.$$"
  if ! /usr/bin/swiftc -O "$SOURCE" -o "$compiled"; then
    rm -f "$compiled"
    sketchybar --trigger nape_status_changed STATUS=unavailable MESSAGE="compile failed"
    exit 1
  fi
  mv "$compiled" "$HELPER"
fi

if [ -r "$PID_FILE" ]; then
  IFS= read -r old_pid < "$PID_FILE"
  case "$old_pid" in
    ''|*[!0-9]*) old_pid= ;;
  esac

  if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
    command="$(ps -p "$old_pid" -o command= 2>/dev/null)"
    case "$command" in
      *"$HELPER --watch"*)
        kill "$old_pid" 2>/dev/null || true
        ;;
    esac
  fi
fi

nohup "$HELPER" --watch >"$LOG_FILE" 2>&1 &
printf '%s\n' "$!" > "$PID_FILE"
