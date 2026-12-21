#!/usr/bin/env sh

# Schedule the next tick at the minute boundary, including after wake.
now=$(date '+%S %m-%d-%Y %l:%M %p') || exit 0
seconds=${now%% *}
sketchybar --set "$NAME" label="${now#* }" update_freq="$((60 - ${seconds#0}))"
