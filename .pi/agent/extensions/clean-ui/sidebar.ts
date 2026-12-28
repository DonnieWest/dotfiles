import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import type { ExtensionAPI, ExtensionContext, Theme } from "@earendil-works/pi-coding-agent";
import type { OverlayHandle, TUI } from "@earendil-works/pi-tui";
import { truncateToWidth, visibleWidth } from "@earendil-works/pi-tui";

/** Optional config at ~/.pi/agent/clean-ui.json: { "sidebar": { "enabled": false, "width": 36, "minTerminalWidth": 120 } } */
interface SidebarConfig {
	enabled: boolean;
	width: number;
	minTerminalWidth: number;
}

export interface SidebarData {
	modelName(ctx: ExtensionContext): string;
	providerName(provider: string | undefined): string;
	contextLine(ctx: ExtensionContext): string;
	cost(ctx: ExtensionContext): number;
	cache(ctx: ExtensionContext): string;
	goal(): string | undefined;
	live(): string[];
	plan(): { mode: string; completed: number; total: number };
}

function loadConfig(): SidebarConfig {
	const defaults: SidebarConfig = { enabled: false, width: 36, minTerminalWidth: 120 };
	const path = join(homedir(), ".pi", "agent", "clean-ui.json");
	if (!existsSync(path)) return defaults;
	try {
		const parsed = JSON.parse(readFileSync(path, "utf8")) as { sidebar?: Partial<SidebarConfig> };
		const side = parsed.sidebar ?? {};
		return {
			enabled: side.enabled === true,
			width: typeof side.width === "number" ? Math.max(24, Math.min(80, side.width)) : defaults.width,
			minTerminalWidth: typeof side.minTerminalWidth === "number" ? side.minTerminalWidth : defaults.minTerminalWidth,
		};
	} catch {
		return defaults;
	}
}

export function registerSidebar(pi: ExtensionAPI, data: SidebarData, getTui: () => TUI | undefined) {
	const config = loadConfig();
	let wanted = config.enabled;
	let handle: OverlayHandle | undefined;
	let closeOverlay: (() => void) | undefined;
	let changedFiles: string[] = [];

	async function refreshChanges(ctx: ExtensionContext): Promise<void> {
		try {
			const result = await pi.exec("git", ["status", "--porcelain"], { cwd: ctx.cwd });
			changedFiles = result.code === 0 ? result.stdout.split("\n").filter(Boolean) : [];
		} catch {
			changedFiles = [];
		}
		getTui()?.requestRender();
	}

	function render(ctx: ExtensionContext, theme: Theme, width: number): string[] {
		const inner = Math.max(1, width - 3);
		const lines: string[] = [];
		const heading = (text: string) => lines.push(theme.fg("accent", theme.bold(text)));
		const row = (text: string) => lines.push(theme.fg("text", text));
		const dim = (text: string) => lines.push(theme.fg("dim", text));
		const gap = () => lines.push("");

		lines.push(theme.bold(theme.fg("text", ctx.sessionManager.getSessionName?.() || "Session")));
		dim(`${data.modelName(ctx)} · ${data.providerName(ctx.model?.provider)}`);
		gap();

		heading("Context");
		dim(data.contextLine(ctx));
		dim(`$${data.cost(ctx).toFixed(2)} spent`);
		const cache = data.cache(ctx).replace(/^ · /, "");
		if (cache) dim(cache);

		const goal = data.goal();
		if (goal) {
			gap();
			heading("Goal");
			row(goal);
		}

		const live = data.live();
		if (live.length > 0) {
			gap();
			heading("Running");
			for (const item of live) row(item);
		}

		const plan = data.plan();
		if (plan.mode !== "build" || plan.total > 0) {
			gap();
			heading("Plan");
			row(plan.total > 0 ? `${plan.mode} · ${plan.completed}/${plan.total} steps` : plan.mode);
		}

		gap();
		heading(`Changes${changedFiles.length > 0 ? ` (${changedFiles.length})` : ""}`);
		if (changedFiles.length === 0) dim("clean");
		for (const file of changedFiles.slice(0, 8)) dim(file.trim());
		if (changedFiles.length > 8) dim(`+${changedFiles.length - 8} more`);

		const border = theme.fg("borderMuted", "│");
		return lines.map((line) => {
			const fitted = truncateToWidth(line, inner, "…");
			return `${border} ${fitted}${" ".repeat(Math.max(0, inner - visibleWidth(fitted)))} `;
		});
	}

	function open(ctx: ExtensionContext): void {
		if (ctx.mode !== "tui") return;
		if (handle) {
			handle.setHidden(false);
			return;
		}
		void ctx.ui.custom<void>(
			(_tui, theme, _keybindings, done) => {
				closeOverlay = () => done();
				return {
					render: (width: number) => render(ctx, theme, width),
					invalidate() {},
				};
			},
			{
				overlay: true,
				overlayOptions: {
					anchor: "top-right",
					width: config.width,
					maxHeight: "85%",
					nonCapturing: true,
					visible: (termWidth) => termWidth >= config.minTerminalWidth,
				},
				onHandle: (next) => {
					handle = next;
				},
			},
		);
		void refreshChanges(ctx);
	}

	function close(): void {
		closeOverlay?.();
		closeOverlay = undefined;
		handle = undefined;
	}

	function toggle(ctx: ExtensionContext): void {
		wanted = !wanted;
		if (wanted) open(ctx);
		else handle?.setHidden(true);
		const narrow = (getTui()?.terminal.columns ?? Infinity) < config.minTerminalWidth;
		ctx.ui.notify(
			wanted ? `Sidebar shown${narrow ? ` (needs ${config.minTerminalWidth}+ columns)` : ""}` : "Sidebar hidden",
			"info",
		);
	}

	pi.registerCommand("sidebar", { description: "Toggle the session sidebar", handler: async (_args, ctx) => toggle(ctx) });
	pi.registerShortcut("ctrl+alt+b", { description: "Toggle session sidebar", handler: async (ctx) => toggle(ctx) });

	pi.on("session_start", (_event, ctx) => {
		close();
		if (wanted) open(ctx);
	});
	pi.on("session_shutdown", () => close());
	pi.on("agent_settled", (_event, ctx) => void refreshChanges(ctx));
	pi.on("turn_end", () => getTui()?.requestRender());
}
