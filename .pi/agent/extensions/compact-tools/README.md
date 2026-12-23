# Local Pi coding harness

Use `/reload`, then `/harness` to inspect the current profile. `/harness models`
offers the newest available preferred models. No automatic model switches.

Native editing is the fallback; `/harness edit hashline` opts into snapshot edits
and `/harness edit auto` restores configured selection. Copilot Astra/Luna and
AI Gateway Sonnet/Opus enable verification, masking and tool routing by default.
Other models, including Cursor, default to those three off. Pi cannot observe
or change Cursor host tools. Structural reads default on for Pi file tools.

Change one feature with `/harness verify off`, `/harness mask off`,
`/harness tools off` or `/harness structure off` (`on` reverses each).
`/harness reset` selects native editing and disables all four for the current
model. Overrides last until session restart or reload. For persistent changes,
merge options into `~/.pi/agent/coding-harness.json`, for example:

```json
{
  "models": { "github-copilot/astra": "native" },
  "profiles": {
    "github-copilot/luna": { "verify": false },
    "claude-ai-gw/opus": { "mask": false },
    "github-copilot/gpt-6.3-astra": { "tools": false }
  }
}
```

Exact provider/model settings override family settings, then session switches win.

- Verification observes successful Pi edit/write calls and common shell checks.
  One continuation per activity can ask the model to verify if no passing check
  is recognized after the latest change. This can consume additional provider
  requests. It does not run scripts itself. Command matching is heuristic, not
  proof of correctness; shell-only edits and custom test runners may be missed.
- At 70% context usage and then at 10-point increases, older successful text
  outputs of at least 512 estimated tokens from read, grep, find, ls and bash
  may become placeholders. The last 12 tool results, failures, images, stored
  transcript and compaction input stay intact. Each batch can break prefix cache
  reuse. Disable masking to restore the original request history.
- With codemode active, web_search, fetch_content, get_search_content and
  lens_diagnostic_mark use on-demand codemode discovery if already callable.
  This changes declarations, not permissions. Without codemode nothing is hidden.
- Large JS/TS outlines retain container functions and fold leaf bodies. Use
  explicit offset/limit ranges for source or `offset=1` for a normal read.

`/harness stats` reports this session. `/harness stats all` aggregates local
`~/.pi/agent/coding-harness-stats.jsonl` records by provider/model, edit mode and
enabled features. This append-only file contains labels and counters, not
prompts, paths, commands or tool output. Tool tokens are estimates; cache and
compaction usage depend on provider reporting. A repeat means the same read
range in one activity without an intervening observed write or edit.

Run `node --test .pi/agent/extensions/compact-tools/harness.test.mjs` from
the dotfiles root. Tests use temporary agent directories and no provider calls.

## Install on another computer

1. Install Pi using its official installation instructions, then clone/check out
   these dotfiles into the target home directory so this folder lands at
   `~/.pi/agent/extensions/compact-tools/`.
2. Start Pi and run `/reload`. Verify with `/harness`; native edit mode remains
   the safe default unless explicitly configured otherwise.
3. Structural folding is optional and degrades to ordinary reads if its local
   `@ast-grep/napi` parser dependency is unavailable. Install/configure pi-lens
   on the target if you want that parser-backed feature.
4. Authenticate providers separately on the target and review model/provider IDs
   before copying any optional `coding-harness.json` profile. Credentials and
   machine-specific provider configuration are deliberately not part of this
   extension.

Do not sync `auth.json`, `mcp-auth.json`, `trust.json`, `sessions/`, `models-store.json`,
`coding-harness-stats.jsonl`, or installed `npm/` contents as portable dotfiles.
Authenticate and install packages independently on each machine.
