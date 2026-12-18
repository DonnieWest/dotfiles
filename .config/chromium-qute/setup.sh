#!/bin/sh
# Fetch/refresh Vimium-C into ./vimium-c (unpacked), loaded by chromium-flags.conf.
# Third-party code is not tracked in git; re-run this to update.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
id=hfjbmagddngcpeloejdejnfgbamkjaeg
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fsSL -o "$tmp/ext.crx" \
  "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=150.0&acceptformat=crx3&x=id%3D${id}%26uc"
python3 -I - "$tmp/ext.crx" "$tmp/out" <<'PY'
import struct, sys, zipfile, io
d = open(sys.argv[1], "rb").read()
assert d[:4] == b"Cr24", "not a CRX"
hl = struct.unpack("<I", d[8:12])[0]
zipfile.ZipFile(io.BytesIO(d[12 + hl:])).extractall(sys.argv[2])
PY
rm -rf "$here/vimium-c"
mv "$tmp/out" "$here/vimium-c"
# dark new-tab page (blank.html is used as the new tab page)
sed -i 's|<title>Blank Page</title>|<title>new tab</title><style>html{background:#03090e}</style>|' "$here/vimium-c/pages/blank.html"
# make Ctrl+T / the + button open that page too (extension new-tab override)
python3 -I - "$here/vimium-c/manifest.json" <<'PY'
import json, sys
p = sys.argv[1]
m = json.load(open(p))
m["chrome_url_overrides"] = {"newtab": "pages/blank.html"}
json.dump(m, open(p, "w"), indent=2)
PY
python3 "$here/build-settings.py"
echo "Vimium-C $(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['version'])" "$here/vimium-c/manifest.json") ready in $here/vimium-c"
