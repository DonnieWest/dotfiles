# Mac keyboard cutover

`Default profile` is the fallback. `Swift shortcuts` keeps the hardware swaps
in Karabiner, but hands Ctrl+C/V/X and terminal Ctrl+Shift+C/V to Swift.
`Kanata + Swift` also releases the built-in keyboard for Kanata. Both retain
Karabiner's external device swaps. Do not select these profiles manually while
the services are stopped. The Goku profile is independent.

On this Mac the binary and profiles are already staged. On a fresh equivalent
setup run `./control build` and `./profiles` once with Default profile active.
The latter stores a snapshot in `~/.local/state/mac-shortcuts/before/`.

1. With IT approval, run `./control request` to ask for Accessibility without
   starting the remapper. Enable **Mac Shortcuts** in Privacy & Security →
   Accessibility. If missing, use + and Cmd+Shift+G to select
   `~/Applications/Mac Shortcuts.app`. If policy blocks approval, contact IT.
   Check `./control access` for the app’s permission status, then run
   `./control swift` once granted. Test both keyboards: copy,
   paste and cut in a GUI editor, Ctrl+Shift+C/V in Ghostty, Ctrl+C to cancel
   a harmless `sleep 30`. Confirm remote apps and Emacs retain native keys.
2. Approve Homebrew's `/opt/homebrew/bin/kanata` in Accessibility and Input
   Monitoring. Keep Karabiner's DriverKit extension enabled. Stop a manual
   Kanata session with physical Left Ctrl+Space+Esc before activation.
3. Run `./control activate` in an interactive terminal. Keep an external
   keyboard available. Confirm normal typing and modifier positions before
   entering `yes` within 60 seconds. Check S/K holds, Right Option + J/K/L/;,
   Right Option + G, Fn/Ctrl, Option/Command and both keyboards' clipboard keys.
   Failed confirmation returns to `Swift shortcuts`. Repeat tests after
   reboot and wake. `./control status` checks processes, not hardware.
4. `./control rollback` stops the two jobs, removes their launch plists, and
   selects Default profile. It leaves the inactive profiles and installed files
   for another trial. The snapshot is for manual recovery, not an automatic
   overwrite of newer user changes. Revoke permissions separately if retiring.

The system LaunchDaemon runs Homebrew Kanata as root at boot. Activation
installs only its config and a SHA-256 checksum under `/Library/MacShortcuts`.
The checksum prevents automatically starting a changed binary after an upgrade;
it does not make a user-controlled Homebrew path equivalent to a root-owned
executable. After upgrading Kanata or editing `kanata.kbd`, run
`./control rollback` then `./control activate` to refresh both files.
Compiling a new Swift binary may require renewed
approval. The Swift service uses a session event tap, does not log keys, and
only rewrites the five clipboard combinations. App patterns are in `apps.json`.
