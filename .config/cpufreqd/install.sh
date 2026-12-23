#!/bin/sh
# Build cpufreqd and switch from auto-cpufreq to it. Run as yourself.
# To go back:  sudo systemctl disable --now cpufreqd
#              sudo systemctl enable --now auto-cpufreq
set -eu
cd "$(dirname "$0")"
etc=../system/files/roc/etc

zig build --release=safe -p zig-out
# Refuse a config the daemon cannot read before touching the system.
./zig-out/bin/cpufreqd --once --dry-run --config "$etc/cpufreqd.conf"

sudo install -Dm755 zig-out/bin/cpufreqd /usr/local/bin/cpufreqd
sudo install -Dm644 "$etc/cpufreqd.conf" /etc/cpufreqd.conf
sudo install -Dm644 "$etc/systemd/system/cpufreqd.service" /etc/systemd/system/cpufreqd.service
sudo systemctl daemon-reload
if systemctl cat auto-cpufreq.service >/dev/null 2>&1; then
    sudo systemctl disable --now auto-cpufreq.service
fi
sudo systemctl enable cpufreqd.service
sudo systemctl restart cpufreqd.service
rm -rf zig-out .zig-cache
systemctl --no-pager status cpufreqd.service
