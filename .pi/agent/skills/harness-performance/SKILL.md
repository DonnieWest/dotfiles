---
name: harness-performance
description: Evaluate and improve coding-agent harness performance using Pi-native APIs. Use when benchmarking edit formats, reducing retries or context/token use, tuning tool prompts, measuring model-specific coding behavior, or adapting oh-my-pi harness ideas to Pi configuration/extensions.
---

# Harness performance work

Treat the harness as an independent variable. Optimize task success, retry count, input/output tokens, and wall time—not raw tool speed alone. Keep the smallest change that improves results on representative work.

## Scope and API constraints

- Use Pi-native tools, extension APIs, and model selection. Do not modify the installed Pi runtime or infer unsupported tool contracts.
- The built-in `edit` tool has one active wire schema per registration. Do not tell a model to emit hashline, patch, or another format unless that exact format is exposed by the active tool schema.
- Hashline requires coordinated changes to read output, edit schema/application, stale-anchor checks, and result/error handling. A prompt-only imitation is not hashline. Treat a real hashline implementation as an opt-in extension prototype and validate it against Pi's built-in `edit` before making it a default.
- Do not silently switch models or make paid model calls. Ask before starting a benchmark that uses additional provider calls or incurs cost.

## Four workstreams

### 1. Model-aware edit selection

1. When authoring an extension, inspect the active tool schema through `pi.getAllTools()` / tool metadata; when working as the agent, read the actual extension/tool implementation and prompt files rather than assuming an API is directly callable.
2. Establish a baseline per model using identical tasks, repository state, tool access, and effort settings. Record model/provider, active edit schema, success, edit failures, retry count, tokens when available, and elapsed time.
3. Compare only formats that are genuinely available through the active Pi tool/API. Prefer the existing native contract unless repeated, measured failures justify an alternate.
4. Keep any model-to-format mapping explicit, narrow, reversible, and supported by enough repeated trials. Do not infer a model family preference from one run or transfer an OMP result directly to Pi.

### 2. Anchored edits / hashline experiment

1. Prototype on disposable fixtures or a temporary worktree, never directly against user changes.
2. Compare the current `edit` tool with a candidate anchored contract on the same edits, models, and prompts. Include duplicate snippets, whitespace changes, stale reads, multi-file edits, insert/delete, and syntax-sensitive changes.
3. An anchored edit must identify the exact observed file snapshot, reject stale/unknown anchors without writing, and return actionable recovery context. Ensure reads and searches expose the same identifiers the edit tool accepts.
4. Measure first-attempt success, malformed edits, stale-anchor rejection/correct recovery, retries, and token counts. Do not register a separate competing edit tool as the default without evidence; tool-surface changes themselves can affect model behavior.
5. Promote only after checking failure atomicity, path safety, formatting/LSP integration, and compatibility with undo/session behavior. Otherwise keep it an experiment.

### 3. Focused reads and structural summaries

1. Prefer Pi's structural navigation (`project_report`, `module_report`, `symbol_search`, `read_symbol`, `read_enclosing`) when applicable; use `read` selectors for bounded source ranges.
2. For large files, first return a compact map of relevant declarations and exact line/range handles, then retrieve only the bodies needed. Never replace source with a lossy summary when the requested behavior depends on omitted implementation.
3. Keep a verbatim/ranged-read path available. Tell the model exactly how to recover omitted ranges; do not make it guess selectors.
4. Compare total input tokens, additional read calls, task success, and wall time against ordinary reads. Include tests where the needed logic is outside the initial summary to catch harmful omissions.

### 4. Tool-prompt audit

1. Inspect the exact active tool schema and model-facing prompt (not a hand-written approximation).
2. Classify each prompt instruction as schema-recoverable, behavior/default/precedence, failure recovery, routing, output contract, or incident-driven guardrail.
3. Treat schema overlap as a prune candidate only. Preserve defaults, direction, tool-selection guidance, failure semantics, output-shape rules, and constraints not expressed by the schema.
4. Before removing a line, inspect its history (`git blame` plus the related change/issue when available) for incident context. Keep protections against observed model mistakes unless a controlled test shows they are redundant.
5. Measure prompt tokens and task outcomes before/after across more than one relevant model. Revert cuts that save little or reduce success.

## Benchmark protocol

- Use representative, bounded tasks with an objective grader (tests, exact expected diff, or explicit rubric); include realistic multi-step tasks in addition to mechanical edits.
- Use fresh sessions and equivalent starting trees for each condition. Randomize run order where feasible; keep model, prompt, tools, thinking level, and time/token budgets fixed.
- Run repeated trials. Report raw counts and per-model results, not just a pooled average. Distinguish correctness failures from harness/tool failures.
- Capture: pass rate, first-attempt edit success, edit/tool errors, retries, input/output tokens, wall-clock time, and API cost if available.
- Separate findings by model and task class. A result on synthetic line mutations is evidence for that task class, not a general coding-quality claim.
- Stop if the test requires unavailable model credentials, an unapproved paid call, or modifying a non-disposable workspace; report the blocker and request the needed input.

## Deliverable

Summarize baseline, experiment conditions, per-model results, meaningful regressions, and the smallest supported config/extension change. Clearly label untested hypotheses. Do not claim a performance improvement without recorded comparative evidence.
