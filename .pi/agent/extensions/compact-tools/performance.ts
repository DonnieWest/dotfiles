import { appendFile, readFile } from "node:fs/promises";
import { createReadStream } from "node:fs";
import { dirname, join, relative, resolve } from "node:path";
import { createInterface } from "node:readline";
import { estimateTokens, getAgentDir, type ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { absolute } from "./hashline.ts";

export type Profile = { verify: boolean; mask: boolean; tools: boolean; structure: boolean };

function counters() {
	return {
		edits: 0, errors: 0, stale: 0, retries: 0, recovered: 0, ms: 0,
		reads: 0, repeats: 0, followups: 0, outlines: 0, input: 0, output: 0, cacheRead: 0, cacheWrite: 0,
		compactions: 0, compactTokens: 0, masked: 0, runs: 0, elapsed: 0, changed: 0, checked: 0,
		firstCheckMs: 0, firstChecks: 0, reminders: 0,
	};
}
type Counts = ReturnType<typeof counters>;
type Row = { counts: Counts; tools: Record<string, number> };
type Stats = Map<string, Row>;

function row(stats: Stats, key: string) {
	let found = stats.get(key);
	if (!found) {
		found = { counts: counters(), tools: Object.create(null) };
		stats.set(key, found);
	}
	return found;
}

function merge(stats: Stats, key: string, data: Row) {
	const dest = row(stats, key);
	for (const k of Object.keys(dest.counts) as (keyof Counts)[]) {
		if (Number.isFinite(data.counts[k])) dest.counts[k] += data.counts[k];
	}
	for (const [name, n] of Object.entries(data.tools)) {
		if (Number.isFinite(n)) dest.tools[name] = (dest.tools[name] ?? 0) + n;
	}
}

function format(stats: Stats) {
	return Array.from(stats, ([key, { counts: s, tools }]) => [
		`${key}: ${s.edits} edits, ${s.errors} failed, ${s.retries} retries, ${s.recovered} recovered, ${s.stale} stale/unknown, ${Math.round(s.ms)}ms editing`,
		`${s.reads} reads (${s.repeats} identical requests, ${s.followups}/${s.outlines} outlines revisited), ${s.masked} masked`,
		`${s.input}/${s.output} in/out tokens, cache ${s.cacheRead}/${s.cacheWrite} read/write, ${s.compactions} compactions (${s.compactTokens} tokens)`,
		`${s.runs} runs (${s.elapsed}ms total), ${s.checked}/${s.changed} changed runs with passing check, ${s.reminders} reminders, first pass avg ${s.firstChecks ? Math.round(s.firstCheckMs / s.firstChecks) + "ms" : "n/a"}`,
		`Tool output (estimated tokens): ${Object.entries(tools).map(([name, n]) => `${name}=${n}`).join(", ") || "none"}`,
	].join("\n")).join("\n\n") || "No measurements yet.";
}

const statsPath = () => join(getAgentDir(), "coding-harness-stats.jsonl");

// Count only recognizable standalone checks, not a mention in echo, a pipeline
// hiding a failure, or a command that raced the edit in the same batch.
function isCheck(command: string) {
	const last = command.trim().split(/\s*&&\s*/).at(-1) ?? "";
	return !/[|;&`\n]|\s--(?:help|version|dry-run)\b/.test(last) &&
		/^(?:(?:npm|pnpm|yarn|bun) (?:run )?(?:test|lint|check|typecheck|type-check|build)(?::[\w-]+)?|(?:npx |pnpm exec )?(?:tsc|eslint|vitest|jest|biome check)|node --test|(?:python3? -m )?pytest|cargo (?:test|check|clippy)|go test|make (?:test|check)|(?:bash|zsh) -n|swift test|\.\/gradlew (?:test|check))(?:\s|$)/.test(last);
}

async function scriptHint(cwd: string, path: string) {
	let dir = dirname(path);
	while (!relative(cwd, dir).startsWith("..")) {
		try {
			const manifest = JSON.parse(await readFile(join(dir, "package.json"), "utf8"));
			const names = Object.keys(manifest.scripts ?? {}).filter(k => /^(test|lint|check|typecheck|type-check|build)$/.test(k));
			if (names.length) return ` Nearby package scripts: ${names.join(", ")}. Confirm the package manager and scope first.`;
		} catch { /* No usable manifest here. */ }
		if (dir === resolve(cwd) || dirname(dir) === dir) break;
		dir = dirname(dir);
	}
	return "";
}

export function performanceHooks(pi: ExtensionAPI, profile: Profile, key: () => string) {
	const session: Stats = new Map();
	const delta: Stats = new Map();
	const totals = () => row(delta, key()).counts;
	const calls = new Map<string, { path?: string; readKey?: string; check?: string; revision: number }>();
	const seen = new Set<string>();
	const outlined = new Set<string>();
	const masked = new Set<string>();
	const modified = new Set<string>();
	const failedChecks = new Set<string>();
	let started = 0, revision = 0, firstPass = 0, nextPressure = 70;
	let passed = false, reminded = false, skip = false;

	function clearTask() {
		calls.clear();
		seen.clear();
		outlined.clear();
		modified.clear();
		failedChecks.clear();
		started = revision = firstPass = 0;
		passed = reminded = skip = false;
	}
	function clearMask() {
		masked.clear();
		nextPressure = 70;
	}
	pi.on("session_start", () => {
		session.clear();
		delta.clear();
		clearTask();
		clearMask();
	});
	pi.on("session_tree", clearMask);
	pi.on("before_agent_start", event => {
		started ||= Date.now();
		if (event.messageType === "user" && /\b(?:skip|no|don't|do not)(?: run)? (?:tests?|checks?|verification|verify|testing)\b/i.test(event.prompt)) skip = true;
	});
	pi.on("tool_execution_start", (event, ctx) => {
		const args = event.args;
		const path = typeof args?.path === "string" ? absolute(ctx.cwd, args.path) : undefined;
		const checking = event.toolName === "bash" && typeof args?.command === "string" && isCheck(args.command);
		calls.set(event.toolCallId, {
			path,
			readKey: event.toolName === "read" && path ? JSON.stringify([path, args.offset, args.limit]) : undefined,
			check: checking ? args.command : undefined, revision,
		});
	});
	pi.on("tool_execution_end", event => {
		const call = calls.get(event.toolCallId);
		calls.delete(event.toolCallId);
		if (!call) return;
		if (call.check && revision && call.revision === revision) {
			if (event.isError || event.result?.structuredContent?.exit_code > 0) failedChecks.add(call.check);
			else failedChecks.delete(call.check);
			passed = !failedChecks.size;
			if (passed && !firstPass && started) {
				firstPass = Date.now();
				totals().firstChecks++;
				totals().firstCheckMs += firstPass - started;
			}
		}
		if (event.isError || !call.path) return;
		if (event.toolName === "edit" || event.toolName === "write") {
			modified.add(call.path);
			revision++;
			failedChecks.clear();
			passed = false;
			seen.clear();
			outlined.delete(call.path);
		}
		if (call.readKey) {
			if (seen.has(call.readKey)) totals().repeats++;
			seen.add(call.readKey);
			if (outlined.delete(call.path)) totals().followups++;
			if (event.result?.content?.[0]?.text?.startsWith("[Outline only;")) {
				outlined.add(call.path);
				totals().outlines++;
			}
		}
	});
	pi.on("message_end", ({ message }) => {
		if (message.role === "assistant") {
			const s = totals();
			s.input += message.usage.input;
			s.output += message.usage.output;
			s.cacheRead += message.usage.cacheRead ?? 0;
			s.cacheWrite += message.usage.cacheWrite ?? 0;
		} else if (message.role === "toolResult") {
			const tools = row(delta, key()).tools;
			const name = message.toolName;
			tools[name] = (tools[name] ?? 0) + estimateTokens(message);
		}
	});
	pi.on("session_compact", ({ compactionEntry }) => {
		clearMask();
		totals().compactions++;
		totals().compactTokens += compactionEntry.usage?.totalTokens ?? 0;
	});
	// Project only the outbound request. Keep system patches, transcript and
	// compaction input intact. Freeze each batch until the next pressure band.
	pi.on("context_with_system", ({ messages }, ctx) => {
		if (!profile.mask) return;
		const pressure = ctx.getContextUsage()?.percent ?? 0;
		if (pressure >= nextPressure) {
			let recent = 0;
			for (let i = messages.length - 1; i >= 0; i--) {
				const m = messages[i];
				if (m.role !== "toolResult" || ++recent <= 12 || m.isError || masked.has(m.toolCallId)) continue;
				if (!["read", "grep", "find", "ls", "bash"].includes(m.toolName) ||
					m.content.some(p => p.type !== "text") || estimateTokens(m) < 512) continue;
				masked.add(m.toolCallId);
				totals().masked++;
			}
			nextPressure = pressure + 10;
		}
		if (!masked.size) return;
		return { messages: messages.map(m => m.role === "toolResult" && masked.has(m.toolCallId) && !m.isError
			? { ...m, content: [{ type: "text" as const, text: `[Earlier ${m.toolName} succeeded; output omitted. Reinspect if needed.]` }] }
			: m) };
	});
	pi.on("agent_before_settle", async (event, ctx) => {
		if (!profile.verify || !revision || passed || reminded || skip || event.continue ||
			event.outcome !== "completed" || !pi.getActiveTools().includes("bash")) return;
		reminded = true;
		totals().reminders++;
		const hint = await scriptHint(ctx.cwd, [...modified][0]);
		return {
			entries: [...event.entries, {
				type: "custom_message" as const, customType: "harness-verification", display: false,
				content: `No passing check recognized after the last edit (${modified.size} files). If already verified, prohibited, unsafe or impractical, explain briefly and stop. Otherwise run the narrowest relevant offline check, address failures in scope, and report remaining gaps. Respect the user's instructions.${hint}`,
			}],
			continue: true,
		};
	});
	async function flush(warn: () => void) {
		if (!delta.size) return;
		const rows = [...delta];
		for (const [id, data] of rows) merge(session, id, data);
		delta.clear();
		try {
			await appendFile(statsPath(), JSON.stringify(rows) + "\n", { mode: 0o600 });
		} catch { warn(); }
	}
	pi.on("agent_settled", async (event, ctx) => {
		if (started && !event.aborted) {
			const s = totals();
			s.runs++;
			s.elapsed += Date.now() - started;
			if (revision) s.changed++;
			if (passed) s.checked++;
		}
		clearTask();
		await flush(() => ctx.ui.notify("Could not save harness metrics.", "warning"));
	});
	pi.on("session_shutdown", async () => flush(() => {}));
	async function report(all: boolean) {
		const stats: Stats = new Map();
		if (all) {
			try {
				const lines = createInterface({ input: createReadStream(statsPath()) });
				for await (const line of lines) {
					try {
						for (const [id, data] of JSON.parse(line)) merge(stats, id, data);
					} catch { /* Skip incomplete records. */ }
				}
			} catch (error) {
				if ((error as NodeJS.ErrnoException).code !== "ENOENT") return "Cannot read harness metrics.";
			}
		} else for (const [id, data] of session) merge(stats, id, data);
		for (const [id, data] of delta) merge(stats, id, data);
		return format(stats);
	}
	return { totals, report };
}
