import type { Theme } from "@earendil-works/pi-coding-agent";
import { truncateToWidth, visibleWidth } from "@earendil-works/pi-tui";

import { type ChildSummary, isActive, titleCase } from "./children.ts";

/** OpenCode shows at most five subagent rows and scrolls the rest. */
export const PANEL_ROWS = 5;

export interface PanelHint {
	label: string;
	shortcut: string;
}

export interface PanelState {
	children: ChildSummary[];
	selected: number;
	activeOnly: boolean;
	frame: number;
	/** Session file of the subagent currently on screen, marked like OpenCode's current session. */
	viewing?: string;
	notice?: { text: string; tone: "dim" | "error" | "success" | "warning" };
	extraHints?: PanelHint[];
}

export interface PanelRender {
	lines: string[];
	/** Session file opened by clicking each line, keyed by line index within `lines`. */
	targets: Map<number, string>;
}

/** Background of the composer panel (`selectedBg`), re-applied after every reset so nested styling keeps it. */
export function panelBackground(theme: Theme, text: string): string {
	const marker = "\u0000";
	const styled = theme.bg("selectedBg", marker);
	const index = styled.indexOf(marker);
	if (index < 0) return theme.bg("selectedBg", text);
	const prefix = styled.slice(0, index);
	return `${prefix}${text.replaceAll("\x1b[0m", `\x1b[0m${prefix}`)}${styled.slice(index + marker.length)}`;
}

function fit(text: string, width: number): string {
	const fitted = truncateToWidth(text, Math.max(0, width), "…");
	return fitted + " ".repeat(Math.max(0, width - visibleWidth(fitted)));
}

function sides(left: string, right: string, width: number): string {
	if (!right) return fit(left, width);
	const room = Math.max(0, width - visibleWidth(right) - 1);
	const fitted = truncateToWidth(left, room, "…");
	return fitted + " ".repeat(Math.max(1, width - visibleWidth(fitted) - visibleWidth(right))) + right;
}

/** Highlight for the focused row: the accent colour as a background, like OpenCode's primary action. */
function focusBackground(theme: Theme, text: string): string {
	const fg = theme.getFgAnsi("accent");
	const bg = fg.replace("[38;", "[48;");
	if (bg === fg) return theme.inverse(text);
	return `${bg}${text.replaceAll("\x1b[0m", `\x1b[0m${bg}`)}\x1b[49m`;
}

function rowStatus(theme: Theme, child: ChildSummary, focused: boolean): string {
	const parts: string[] = [];
	if (child.cost > 0) parts.push(`$${child.cost.toFixed(2)}`);
	if (isActive(child)) parts.push(child.status === "pending" ? "Pending" : "Running");
	else if (child.status === "failed") parts.push("Failed");
	else if (child.status === "paused") parts.push("Paused");
	const text = parts.join(" · ");
	if (!text) return "";
	if (focused) return text;
	return theme.fg(child.status === "failed" ? "error" : "muted", text);
}

export function panelHints(state: PanelState): PanelHint[] {
	const child = state.children[state.selected];
	return [
		...(child && isActive(child) ? [{ label: "interrupt", shortcut: "ctrl+d" }] : []),
		{ label: state.activeOnly ? "show all" : "show active", shortcut: "ctrl+a" },
		...(state.extraHints ?? []),
	];
}

/** The docked Subagents panel that OpenCode shows in place of the composer. */
export function renderSubagentPanel(theme: Theme, width: number, state: PanelState): PanelRender {
	const lines: string[] = [];
	const targets = new Map<number, string>();
	const rail = theme.fg("accent", "┃");
	const inner = Math.max(1, width - 4);
	const push = (content: string) => lines.push(panelBackground(theme, `${rail} ${fit(content, inner)}  `));

	push("");
	push(sides(` ${theme.bold(theme.fg("text", "Subagents"))}`, theme.fg("muted", "esc"), inner));
	push("");

	const { children, selected } = state;
	if (children.length === 0) {
		push(theme.fg("muted", ` No ${state.activeOnly ? "active " : ""}subagents`));
	} else {
		const start = Math.max(0, Math.min(selected - Math.floor(PANEL_ROWS / 2), children.length - PANEL_ROWS));
		for (const [offset, child] of children.slice(start, start + PANEL_ROWS).entries()) {
			const focused = start + offset === selected;
			const viewing = child.sessionFile === state.viewing;
			const name = `${titleCase(child.agent)}: `;
			const right = rowStatus(theme, child, focused);
			const body = sides(` ${name}${child.task}`, right ? `${right} ` : "", inner);
			targets.set(lines.length, child.sessionFile);
			if (focused) {
				lines.push(panelBackground(theme, `${rail} `) + focusBackground(theme, theme.bold(theme.fg("searchMatchText", body))) + panelBackground(theme, "  "));
			} else {
				push(theme.fg(viewing ? "accent" : "text", body));
			}
		}
		if (children.length > PANEL_ROWS) {
			const hidden = children.length - PANEL_ROWS;
			push(theme.fg("dim", ` ${hidden} more · ${selected + 1}/${children.length}`));
		}
	}

	push("");
	if (state.notice) {
		push(` ${theme.fg(state.notice.tone, state.notice.text)}`);
	} else {
		const hints = panelHints(state).map((hint) => `${theme.bold(theme.fg("text", hint.label))} ${theme.fg("muted", hint.shortcut)}`);
		push(` ${hints.join("  ")}`);
	}
	push("");
	return { lines, targets };
}
