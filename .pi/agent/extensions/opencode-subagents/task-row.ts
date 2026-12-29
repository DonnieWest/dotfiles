import type { ExtensionAPI, Theme, ToolRenderers } from "@earendil-works/pi-coding-agent";
import { type Component, type TuiMouseEvent, type TuiMouseEventResult, truncateToWidth } from "@earendil-works/pi-tui";

import { firstLine, formatElapsed, titleCase } from "./children.ts";

interface TaskArgs {
	agent?: unknown;
	task?: unknown;
	tasks?: unknown;
	async?: unknown;
	options?: { chain?: unknown; async?: unknown };
}

interface Row {
	agent: string;
	status: "pending" | "running" | "done" | "failed" | "stopped" | "background";
	activity?: string;
	toolCount?: number;
	durationMs?: number;
	model?: string;
	sessionFile?: string;
}

const SPINNER = ["◐", "◓", "◑", "◒"];
const MAX_ROWS = 6;

/** One truncated line per row; rows open the matching child session when clicked. */
class TaskLines implements Component {
	constructor(
		private lines: string[],
		private readonly targets: Array<string | undefined> = [],
		private readonly onOpen?: (sessionFile: string) => void,
	) {}

	setLines(lines: string[]): void {
		this.lines = lines;
	}

	render(width: number): string[] {
		return this.lines.map((line) => truncateToWidth(line, width, "…"));
	}

	invalidate(): void {}

	handleMouse(event: TuiMouseEvent): TuiMouseEventResult | undefined {
		if (event.type !== "click" || event.button !== "left" || !this.onOpen) return undefined;
		const target = this.targets[event.y] ?? this.targets.find(Boolean);
		if (!target) return undefined;
		this.onOpen(target);
		return { handled: true };
	}
}

function str(value: unknown): string | undefined {
	return typeof value === "string" && value.trim() ? value : undefined;
}

function agentNames(list: unknown): string[] {
	if (!Array.isArray(list)) return [];
	return list.map((item) => (item && typeof item === "object" ? str((item as { agent?: unknown }).agent) : undefined) ?? "?");
}

function groupNames(names: string[]): string {
	const counts = new Map<string, number>();
	for (const name of names) counts.set(name, (counts.get(name) ?? 0) + 1);
	return [...counts].map(([name, count]) => (count > 1 ? `${name} ×${count}` : name)).join(", ");
}

function describe(args: TaskArgs): { title: string; description: string; background: boolean } | undefined {
	const background = args.async === true || args.options?.async === true;
	if (Array.isArray(args.tasks)) {
		const names = agentNames(args.tasks);
		return { title: `${names.length} Subagents`, description: groupNames(names), background };
	}
	if (Array.isArray(args.options?.chain)) {
		return { title: "Subagent Chain", description: agentNames(args.options.chain).join(" → "), background };
	}
	const agent = str(args.agent);
	if (!agent) return undefined;
	return { title: `${titleCase(agent)} Subagent`, description: firstLine(str(args.task) ?? ""), background };
}

function rowsFrom(details: unknown, isPartial: boolean): Row[] {
	if (!details || typeof details !== "object") return [];
	const record = details as { progress?: unknown[]; results?: unknown[]; asyncId?: unknown };
	const source = isPartial && Array.isArray(record.progress) && record.progress.length > 0 ? record.progress : (record.results ?? []);
	const rows: Row[] = [];
	for (const raw of source) {
		if (!raw || typeof raw !== "object") continue;
		const item = raw as Record<string, unknown>;
		const progress = (item.progress ?? {}) as Record<string, unknown>;
		const summary = (item.progressSummary ?? {}) as Record<string, unknown>;
		const pick = (key: string) => item[key] ?? progress[key] ?? summary[key];
		const error = str(pick("error"));
		let status: Row["status"];
		const liveStatus = str(pick("status"));
		if (record.asyncId || item.detached === true || liveStatus === "detached") status = "background";
		else if (isPartial) status = liveStatus === "pending" ? "pending" : liveStatus === "failed" ? "failed" : liveStatus === "completed" ? "done" : "running";
		else if (item.stopped === true || item.interrupted === true) status = "stopped";
		else status = item.exitCode === 0 && !error ? "done" : "failed";

		const tool = str(pick("currentTool"));
		const toolArgs = str(pick("currentToolArgs"));
		let activity: string | undefined;
		if (status === "failed") activity = error ? firstLine(error) : "failed";
		else if (status === "running" && tool) activity = toolArgs ? `${tool} ${toolArgs.replace(/\s+/g, " ")}` : tool;
		else if (status === "running") activity = str(pick("progressText")) ? firstLine(String(pick("progressText"))) : "thinking";
		else if (status === "background") activity = "running in background";
		else if (status === "stopped") activity = "stopped";

		rows.push({
			agent: str(pick("agent")) ?? "subagent",
			status,
			activity,
			toolCount: typeof pick("toolCount") === "number" ? (pick("toolCount") as number) : undefined,
			durationMs: typeof pick("durationMs") === "number" ? (pick("durationMs") as number) : undefined,
			model: str(pick("model"))?.split("/").at(-1),
			sessionFile: str(pick("sessionFile")),
		});
	}
	return rows;
}

function errorLine(text: string): string {
	try {
		const parsed = JSON.parse(text) as { errors?: Array<{ message?: unknown }>; error?: unknown };
		const message = parsed.errors?.[0]?.message ?? parsed.error;
		if (typeof message === "string" && message.trim()) return firstLine(message);
	} catch {
		// Plain-text error.
	}
	return firstLine(text) || "Subagent launch failed";
}

function glyph(theme: Theme, status: Row["status"]): string {
	const frame = Math.floor(Date.now() / 150) % SPINNER.length;
	switch (status) {
		case "running":
			return theme.fg("warning", SPINNER[frame] ?? "●");
		case "pending":
			return theme.fg("dim", "○");
		case "background":
			return theme.fg("accent", "◌");
		case "done":
			return theme.fg("success", "✓");
		case "failed":
			return theme.fg("error", "✗");
		case "stopped":
			return theme.fg("muted", "■");
	}
}

/**
 * Draws `subagent` launches the way OpenCode draws its Task tool: one title line
 * (`Scout Subagent — task`) and one compact row per child. The original
 * pi-subagents rendering stays available through the expand key.
 */
export function registerTaskRow(pi: ExtensionAPI, onOpen: (sessionFile: string) => void, detachShortcut?: string): void {
	pi.registerToolRenderer((toolName, next) => {
		if (toolName !== "subagent") return next();
		const original = next();
		const renderers: ToolRenderers = {
			renderCall(args, theme, context) {
				const described = describe((args ?? {}) as TaskArgs);
				if (!described) return original?.renderCall?.(args, theme, context) ?? new TaskLines([theme.fg("toolTitle", toolName)]);
				const mark = theme.fg("accent", "◆");
				const title = theme.bold(theme.fg("toolTitle", described.title));
				const description = described.description || "Delegating…";
				const suffix = described.background ? theme.fg("dim", " · background") : "";
				const text = `${mark} ${title}${description ? `${theme.fg("dim", " — ")}${theme.fg("text", description)}` : ""}${suffix}`;
				const component = context.lastComponent instanceof TaskLines ? context.lastComponent : new TaskLines([]);
				component.setLines([text]);
				return component;
			},
			renderResult(result, options, theme, context) {
				const described = describe((context.args ?? {}) as TaskArgs);
				if (options.expanded || !described) {
					const fallback = original?.renderResult?.(result, options, theme, context);
					if (fallback) return fallback;
				}
				const rows = rowsFrom(result.details, options.isPartial);
				if (rows.length === 0) {
					const text = result.content?.find((part) => part.type === "text")?.text ?? "";
					if (context.isError) return new TaskLines([`  ${glyph(theme, "failed")} ${theme.fg("error", errorLine(text))}`]);
					if (options.isPartial) return new TaskLines([`  ${glyph(theme, "pending")} ${theme.fg("dim", "starting…")}`]);
					if (described?.background || /^Async\b/m.test(text)) return new TaskLines([`  ${glyph(theme, "background")} ${theme.fg("muted", "started in background")}`]);
					const summary = text.split("\n").map((line) => line.trim()).find((line) => line && !line.startsWith("Run fan-out"));
					return new TaskLines(summary ? [`  ${glyph(theme, "done")} ${theme.fg("muted", summary)}`] : []);
				}
				const single = rows.length === 1;
				const lines: string[] = [];
				const targets: Array<string | undefined> = [];
				for (const row of rows.slice(0, MAX_ROWS)) {
					const parts = [
						single ? undefined : theme.fg("text", row.agent),
						row.activity ? theme.fg(row.status === "failed" ? "error" : "muted", row.activity) : undefined,
						row.toolCount ? theme.fg("dim", `${row.toolCount} tool${row.toolCount === 1 ? "" : "s"}`) : undefined,
						row.durationMs ? theme.fg("dim", formatElapsed(row.durationMs)) : undefined,
						row.model && !options.isPartial ? theme.fg("dim", row.model) : undefined,
					].filter(Boolean);
					lines.push(`  ${glyph(theme, row.status)} ${parts.join(theme.fg("dim", " · ")) || theme.fg("muted", row.status)}`);
					targets.push(row.sessionFile);
				}
				if (rows.length > MAX_ROWS) {
					lines.push(theme.fg("dim", `    +${rows.length - MAX_ROWS} more`));
					targets.push(undefined);
				}
				// pi-subagents can only detach a foreground run with a single child.
				const args = (context.args ?? {}) as TaskArgs;
				const singleRun = single && !Array.isArray(args.tasks) && !Array.isArray(args.options?.chain);
				const row = rows[0];
				if (detachShortcut && singleRun && row && options.isPartial && (row.status === "running" || row.status === "pending")) {
					lines.push(`    ${theme.fg("text", detachShortcut)} ${theme.fg("dim", "run in background")}`);
					targets.push(row.sessionFile);
				}
				return new TaskLines(lines, targets, onOpen);
			},
		};
		if (original?.renderShell) renderers.renderShell = original.renderShell;
		return renderers;
	});
}
