#!/usr/bin/env python3
"""Generate vimium-c.settings.json (Vimium-C "Import settings" format).

Mirrors ~/.config/tridactyl/tridactylrc and the qutebrowser palette.
Run:  ./build-settings.py   (writes vimium-c.settings.json next to this file)
"""
import json
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent

KEY_MAPPINGS = """\
# Mirrors ~/.config/tridactyl/tridactylrc (and qutebrowser). Applied on top of Vimium-C defaults.

# tab navigation (qutebrowser: J = next, K = prev)
map J nextTab
map K previousTab
map <c-h> previousTab
map <c-j> previousTab
map <c-k> nextTab
map <c-l> nextTab
map <c-;> nextTab
map <c-left> previousTab
map <c-right> nextTab
map <c-delete> removeTab

# tab lifecycle: dd / x close, u undo, t new tab
unmap d
map dd removeTab
map x removeTab
map u restoreTab
map t createTab

# open / edit URL / tab search
map o Vomnibar.activate
map O Vomnibar.activateInNewTab
map go Vomnibar.activateEditUrl
map gO Vomnibar.activateEditUrlInNewTab
map T Vomnibar.activateTabSelection

# hints: f = current tab, F = background tab, ;b = foreground tab
map f LinkHints.activate
map F LinkHints.activateOpenInNewTab
map ;b LinkHints.activateOpenInNewForegroundTab

# history / find / reload
map H goBack
map L goForward
map r reload
map yy copyCurrentUrl

# browser-level shortcuts (work on chrome:// pages, bound in chrome://extensions/shortcuts)
shortcut userCustomized1 command="removeTab"
shortcut userCustomized2 command="restoreTab"
"""

FONT = '"Victor Mono SemiBold", "Victor Mono", monospace'

CSS = f"""\
/* Gotham-Noir-Ultra, same palette as qutebrowser (hints.bg/fg/match.fg) */
.LH, .D > .LH, .HM > .LH {{
  background: rgba(3, 9, 14, 0.9) !important;
  background-image: none !important;
  color: #8be9fd !important;
  border: 1px solid #1e425a !important;
  border-radius: 0 !important;
  box-shadow: none !important;
  font-family: {FONT};
  font-weight: 600;
  text-transform: lowercase;
}}
.LH .MC, .LH .MH, .D > .LH .MC, .D > .LH .MH {{ color: #50fa7b !important; }}
.LH .BH {{ color: #ffb86c !important; }}
.IH {{ background: rgba(30, 66, 90, 0.35); border: 1px solid #1e425a; }}
.IHS {{ background: rgba(80, 250, 123, 0.18); border: 1px solid #50fa7b; }}
.Flash {{ box-shadow: 0 0 0 1px #8be9fd; }}
.Sel {{ box-shadow: 0 0 0 1px #50fa7b; }}

/* HUD = qutebrowser message line */
.HUD {{ font-family: {FONT}; font-weight: 600; font-size: 12px; color: #8be9fd; }}
.HUD:after {{ background: #03090e; border: 1px solid #1e425a; border-radius: 0; }}
.HUD.D {{ color: #8be9fd; }}
.HUD.D:after {{ background: #03090e; }}

/* #find */
.r, .r.D {{ background: #03090e; color: #e6f9f7; border-radius: 0; box-shadow: inset 0 0 0 1px #1e425a; }}
* {{ font-family: {FONT} !important; font-weight: 600; font-size: 12px; }}
::selection {{ background: #1e425a !important; color: #e6f9f7; }}

/* #omni */
html {{ --qb-bg: #03090e; --qb-alt: #0c2132; --qb-sel: #1e425a; --qb-fg: #e6f9f7; --qb-accent: #8be9fd; --qb-green: #50fa7b; }}
* {{ font-family: {FONT} !important; font-weight: 600; }}
body {{ background: var(--qb-bg); border-radius: 0; box-shadow: 0 0 0 1px var(--qb-sel); }}
body::after {{ border: 0; border-radius: 0; }}
#bar, .has-dark > #bar {{ background: var(--qb-bg); border: 0; border-bottom: 1px solid var(--qb-sel); border-radius: 0; }}
#input {{ background: var(--qb-bg); color: var(--qb-fg); border: 0; border-radius: 0; box-shadow: none; caret-color: var(--qb-accent); font-size: 14px; }}
#list {{ background: var(--qb-bg); border-radius: 0; }}
.item {{ border: 0; border-radius: 0; height: 40px; }}
.item:nth-child(even) {{ background: var(--qb-alt); }}
.item:hover, .item.s {{ background: var(--qb-sel); border: 0; }}
.top, .top match {{ color: var(--qb-fg); font-size: 13px; }}
match {{ color: var(--qb-accent) !important; text-decoration: none; }}
.bottom, .bottom a, .mono-url a, .label, .time {{ color: var(--qb-green); font-size: 12px; }}
.icon, .tab, .math {{ fill: var(--qb-accent); stroke: var(--qb-accent); }}
"""

settings = {
    "name": "Vimium C",
    "time": int(time.time() * 1000),
    "environment": {"platform": "linux"},
    "keyMappings": KEY_MAPPINGS.rstrip("\n").split("\n"),
    # tridactylrc: hintchars asdfghjkl, letter-only hints (no text filtering)
    "linkHintCharacters": "asdfghjkl",
    "filterLinkHints": False,
    # tridactylrc: smoothscroll true; qutebrowser j = 3 scroll steps
    "smoothScroll": True,
    "scrollStepSize": 120,
    # tridactylrc: allowautofocus false
    "grabBackFocus": True,
    # qutebrowser: preferred_color_scheme = dark
    "autoDarkMode": 1,
    "showActionIcon": False,
    # new tabs open a page Vimium-C owns, so its keys work there (the stock NTP is unscriptable)
    "newTabUrl": "chrome-extension://hfjbmagddngcpeloejdejnfgbamkjaeg/pages/blank.html",
    # keep options in storage.local (with vimSync on, storage.sync is authoritative
    # and would overwrite these on startup)
    "vimSync": False,
    # tridactylrc: searchengine brave
    "searchUrl": "https://search.brave.com/search?q=%s",
    "searchEngines": [
        "b|brave: https://search.brave.com/search?q=$s \\",
        "  blank=https://search.brave.com",
        "g|google: https://www.google.com/search?q=$s",
        "gh|github: https://github.com/search?q=$s",
        "y|youtube: https://www.youtube.com/results?search_query=$s",
        "w|wiki: https://en.wikipedia.org/w/index.php?search=$s",
    ],
    "userDefinedCss": CSS.rstrip("\n").split("\n"),
}

out = HERE / "vimium-c.settings.json"
out.write_text(json.dumps(settings, indent=1) + "\n")
print(f"wrote {out}")

# Vimium-C's options page offers "Recommended settings" from the extension's own
# settings-template.json. Replacing it lets you import these settings without
# the file picker (Options -> Import settings -> "Recommended settings").
ext = HERE / "vimium-c"
if ext.is_dir():
    (ext / "settings-template.json").write_text(json.dumps(settings, indent=1) + "\n")
    print(f"wrote {ext / 'settings-template.json'}")
