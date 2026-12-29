import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { type ExtensionAPI, type ExtensionContext, getAgentDir } from "@earendil-works/pi-coding-agent";
import { type TUI, type TuiMouseEvent, type TuiMouseEventResult, truncateToWidth } from "@earendil-works/pi-tui";

import { ChildRegistry, type ChildSummary, isActive, titleCase } from "./children.ts";
import { pickChild } from "./picker.ts";
import { registerTaskRow } from "./task-row.ts";
import { type ChildActions, openChildViewer, statusGlyph } from "./viewer.ts";

/** Emitted by the clean-ui editor when ↓ is pressed in an empty composer; set `handled` to consume the key. */
const CHILD_FIRST_EVENT = "opencode:session.child.first";
const SUBAGENT_TOOLS = new Set(["subagent", "subagent_workflow"]);
const REFRESH_EVENTS = ["subagent:jobs-changed", "subagent:async-started", "subagent:async-complete", "subagent:child-status"];

/** pi-subagents registers this key itself; the Task row only advertises it. */
function detachShortcut(): string | undefined {
	try {
		const config = JSON.parse(readFileSync(join(getAgentDir(), "extensions", "subagent", "config.json"), "utf8")) as { foregroundDetachShortcut?: unknown };
		return typeof config.foregroundDetachShortcut === "string" ? config.foregroundDetachShortcut : undefined;
	} catch {
		return undefined;
	}
}

interface RpcReply {
	success?: boolean;
	data?: unknown;
	error?: { code?: string; message?: string };
}

export default function opencodeSubagents(pi: ExtensionAPI): void {
	const registry = new ChildRegistry();
	let context: ExtensionContext | undefined;
	let tui: TUI | undefined;
	let children: ChildSummary[] = [];
	let stripKey = "";
	let frame = 0;
	let timer: ReturnType<typeof setInterval> | undefined;
	let surface: "picker" | "viewer" | undefined;
	let lastViewed: string | undefined;
	const unsubscribers: Array<() => void> = [];

	function rpc(method: string, params: Record<string, unknown>): Promise<unknown> {
		return new Promise((resolve, reject) => {
			const requestId = randomUUID();
			const timeout = setTimeout(() => {
				off();
				reject(new Error(`pi-subagents did not answer the ${method} request.`));
			}, 15_000);
			const off = pi.events.on(`subagents:rpc:v1:reply:${requestId}`, (reply) => {
				clearTimeout(timeout);
				off();
				const result = reply as RpcReply;
				if (result.success) resolve(result.data);
				else reject(new Error(result.error?.message ?? `pi-subagents rejected ${method}.`));
			});
			pi.events.emit("subagents:rpc:v1:request", { version: 1, requestId, method, params });
		});
	}

	function target(child: ChildSummary): Record<string, unknown> {
		return child.asyncIndex !== undefined && child.asyncIndex > 0 ? { id: child.runId, index: child.asyncIndex } : { id: child.runId };
	}

	const actions: ChildActions = {
		async message(child, text) {
			if (isActive(child)) {
				const data = (await rpc("steer", { ...target(child), message: text, mode: "auto" })) as { details?: { steering?: { deliveryStatus?: string } } } | undefined;
				const status = data?.details?.steering?.deliveryStatus;
				return status === "queued" ? `Queued for ${child.agent}.` : `Sent to ${child.agent}.`;
			}
			await rpc("resume", { id: child.runId, message: text });
			registry.refresh(true);
			return `${child.agent} is continuing in the background.`;
		},
		async interrupt(child) {
			await rpc("interrupt", target(child));
			return `Interrupt requested for ${child.agent}.`;
		},
	};

	function update(force = false): void {
		registry.refresh(force);
		children = registry.list();
		const key = children.map((child) => `${child.sessionFile}:${child.status}`).join("|") + (children.some(isActive) ? `:${frame}` : "");
		if (key !== stripKey) {
			stripKey = key;
			tui?.requestRender();
		}
	}

	async function openViewer(sessionFile: string): Promise<void> {
		const ctx = context;
		if (!ctx || ctx.mode !== "tui" || surface) return;
		surface = "viewer";
		lastViewed = sessionFile;
		try {
			const terminal = pi.getSettings().terminal;
			lastViewed = await openChildViewer(ctx, registry, actions, sessionFile, {
				showImages: terminal?.showImages ?? true,
				imageWidthCells: terminal?.imageWidthCells ?? 60,
			});
		} finally {
			surface = undefined;
			update(true);
		}
	}

	async function openPicker(activeOnly = false): Promise<void> {
		const ctx = context;
		if (!ctx || ctx.mode !== "tui" || surface) return;
		surface = "picker";
		let chosen: string | undefined;
		try {
			chosen = await pickChild(ctx, registry, actions, activeOnly);
		} finally {
			surface = undefined;
		}
		if (chosen) await openViewer(chosen);
	}

	function installStrip(ctx: ExtensionContext): void {
		if (ctx.mode !== "tui") return;
		ctx.ui.setWidget(
			"opencode-subagents",
			(nextTui, theme) => {
				tui = nextTui;
				return {
					invalidate() {},
					render(width: number): string[] {
						if (children.length === 0) return [];
						const active = children.filter(isActive);
						const counts = new Map<string, number>();
						for (const child of children) if (!isActive(child)) counts.set(child.status, (counts.get(child.status) ?? 0) + 1);
						const parts = active.slice(0, 4).map((child) => `${statusGlyph(theme, child, frame)} ${theme.fg("text", child.agent)}`);
						if (active.length > 4) parts.push(theme.fg("dim", `+${active.length - 4} running`));
						for (const [status, count] of counts) {
							const sample = children.find((child) => child.status === status);
							if (sample) parts.push(`${statusGlyph(theme, sample)} ${theme.fg("dim", `${count} ${status}`)}`);
						}
						const label = `${theme.fg("text", "↓")} ${theme.fg("dim", "subagents")}`;
						return [truncateToWidth(`     ${label}  ${parts.join(theme.fg("dim", " · "))}`, width, "…")];
					},
					handleMouse(event: TuiMouseEvent): TuiMouseEventResult | undefined {
						if (event.type !== "click" || event.button !== "left" || children.length === 0) return undefined;
						void openPicker();
						return { handled: true };
					},
				};
			},
			{ placement: "aboveEditor" },
		);
	}

	registerTaskRow(pi, (sessionFile) => void openViewer(sessionFile), detachShortcut());

	function ready(ctx: ExtensionContext): boolean {
		context = ctx;
		if (ctx.mode !== "tui") {
			ctx.ui.notify("Subagent sessions need interactive mode; use subagent_status instead.", "error");
			return false;
		}
		update(true);
		if (children.length > 0) return true;
		ctx.ui.notify("No subagents have run in this session yet.", "info");
		return false;
	}

	const matches = (query: string) => (child: ChildSummary) => child.agent.toLowerCase() === query || child.runId.startsWith(query);

	async function step(delta: number, ctx: ExtensionContext): Promise<void> {
		if (!ready(ctx)) return;
		const index = children.findIndex((child) => child.sessionFile === lastViewed);
		const next = index < 0 ? children.at(-1) : children[(index + delta + children.length) % children.length];
		if (next) await openViewer(next.sessionFile);
	}

	pi.registerCommand("subagent-next", {
		description: "Open the next subagent session after the one last viewed",
		handler: async (_args, ctx) => step(1, ctx),
	});

	pi.registerCommand("subagent-previous", {
		description: "Open the subagent session before the one last viewed",
		handler: async (_args, ctx) => step(-1, ctx),
	});

	pi.registerCommand("subagents-active", {
		description: "Browse only running subagents",
		handler: async (_args, ctx) => {
			if (ready(ctx)) await openPicker(true);
		},
	});

	pi.registerCommand("subagent-interrupt", {
		description: "Interrupt a running subagent; optional agent name or run id",
		handler: async (args, ctx) => {
			if (!ready(ctx)) return;
			const query = args.trim().toLowerCase();
			const candidates = children.filter(isActive).filter(query ? matches(query) : () => true);
			if (candidates.length === 0) {
				ctx.ui.notify(query ? `No running subagent matches "${args.trim()}".` : "No subagents are running.", "info");
				return;
			}
			let child: ChildSummary | undefined = candidates[0];
			if (candidates.length > 1) {
				const labels = candidates.map((candidate) => `${titleCase(candidate.agent)}: ${candidate.task} (${candidate.runId.slice(0, 8)})`);
				const picked = await ctx.ui.select("Interrupt which subagent?", labels);
				child = picked === undefined ? undefined : candidates[labels.indexOf(picked)];
			}
			if (!child) return;
			if (!(await ctx.ui.confirm(`Interrupt ${titleCase(child.agent)}?`, child.task))) return;
			try {
				ctx.ui.notify(await actions.interrupt(child), "info");
			} catch (error) {
				ctx.ui.notify(error instanceof Error ? error.message : String(error), "error");
			}
			update(true);
		},
	});

	pi.registerCommand("subagent-sessions", {
		description: "Browse subagent sessions (OpenCode-style); optional agent name opens its latest session",
		handler: async (args, ctx) => {
			if (!ready(ctx)) return;
			const query = args.trim().toLowerCase();
			if (query) {
				const match = [...children].reverse().find(matches(query));
				if (!match) {
					ctx.ui.notify(`No subagent session matches "${args.trim()}".`, "warning");
					return;
				}
				await openViewer(match.sessionFile);
				return;
			}
			await openPicker();
		},
	});

	unsubscribers.push(
		pi.events.on(CHILD_FIRST_EVENT, (request) => {
			update();
			if (children.length === 0 || surface) return;
			(request as { handled?: boolean }).handled = true;
			void openPicker();
		}),
	);
	for (const channel of REFRESH_EVENTS) unsubscribers.push(pi.events.on(channel, () => update(true)));

	pi.on("session_start", (_event, ctx) => {
		context = ctx;
		registry.setSession(ctx.sessionManager.getSessionFile(), ctx.sessionManager.getSessionId());
		installStrip(ctx);
		update(true);
		if (timer) clearInterval(timer);
		timer = setInterval(() => {
			if (children.some(isActive)) frame++;
			update();
		}, 1000);
	});

	pi.on("tool_execution_update", (event, ctx) => {
		if (!SUBAGENT_TOOLS.has(event.toolName)) return;
		context = ctx;
		const partial = event.partialResult as { details?: unknown } | undefined;
		if (registry.recordToolDetails(partial?.details, false)) update();
	});

	pi.on("tool_execution_end", (event, ctx) => {
		if (!SUBAGENT_TOOLS.has(event.toolName)) return;
		context = ctx;
		const result = event.result as { details?: unknown } | undefined;
		registry.recordToolDetails(result?.details, true);
		update(true);
	});

	pi.on("agent_settled", () => {
		registry.settleForeground();
		update(true);
	});

	pi.on("session_shutdown", () => {
		if (timer) clearInterval(timer);
		timer = undefined;
		tui = undefined;
		context = undefined;
		for (const off of unsubscribers.splice(0)) off();
	});
}
