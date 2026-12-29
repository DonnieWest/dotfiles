import type { AssistantMessage } from "@earendil-works/pi-ai";
import {
	AssistantMessageComponent,
	createBashToolDefinition,
	createEditToolDefinition,
	createFindToolDefinition,
	createGrepToolDefinition,
	createLsToolDefinition,
	createReadToolDefinition,
	createWriteToolDefinition,
	type ExtensionContext,
	getMarkdownTheme,
	type Theme,
	type ToolDefinition,
	ToolExecutionComponent,
	UserMessageComponent,
} from "@earendil-works/pi-coding-agent";
import {
	type Component,
	type Focusable,
	getImageDimensions,
	Image,
	imageFallback,
	Input,
	Key,
	matchesKey,
	type TUI,
	type TuiMouseEvent,
	type TuiMouseEventResult,
	truncateToWidth,
	visibleWidth,
} from "@earendil-works/pi-tui";

import {
	type ChildRegistry,
	type ChildSummary,
	childElapsed,
	formatElapsed,
	isActive,
	messageText,
	type RawMessage,
	type SessionTail,
	titleCase,
} from "./children.ts";
import { isImageLine, sliceWithImages } from "./images.ts";
import { panelBackground, renderSubagentPanel } from "./panel.ts";

export interface ImageSettings {
	showImages: boolean;
	imageWidthCells: number;
}

export interface ChildActions {
	/** Steers a live child or continues a finished one; resolves to a short notice. */
	message(child: ChildSummary, text: string): Promise<string>;
	interrupt(child: ChildSummary): Promise<string>;
}

// biome-ignore lint/suspicious/noExplicitAny: tool definitions differ only in their schema generics.
type AnyToolDefinition = ToolDefinition<any, any, any>;

const TOOL_FACTORIES: Record<string, (cwd: string) => AnyToolDefinition> = {
	read: createReadToolDefinition,
	bash: createBashToolDefinition,
	edit: createEditToolDefinition,
	write: createWriteToolDefinition,
	grep: createGrepToolDefinition,
	find: createFindToolDefinition,
	ls: createLsToolDefinition,
};

export function statusGlyph(theme: Theme, child: ChildSummary, frame = 0): string {
	switch (child.status) {
		case "running":
			return theme.fg("warning", ["◐", "◓", "◑", "◒"][frame % 4] ?? "●");
		case "pending":
			return theme.fg("dim", "○");
		case "done":
			return theme.fg("success", "✓");
		case "failed":
			return theme.fg("error", "✗");
		case "paused":
			return theme.fg("warning", "‖");
		case "stopped":
			return theme.fg("muted", "■");
	}
}

interface ImagePart {
	data: string;
	mimeType: string;
}

function imageParts(content: unknown): ImagePart[] {
	if (!Array.isArray(content)) return [];
	return content.filter(
		(part): part is ImagePart =>
			part?.type === "image" && typeof part.data === "string" && typeof part.mimeType === "string",
	);
}

/** Images attached to a prompt; pi's user message component renders only text. */
class PromptImages implements Component {
	private readonly images: Image[];
	private readonly fallbackColor: (text: string) => string;

	constructor(
		private readonly parts: ImagePart[],
		private readonly settings: ImageSettings,
		theme: Theme,
	) {
		this.fallbackColor = (text) => theme.fg("muted", text);
		this.images = parts.map(
			(part) => new Image(part.data, part.mimeType, { fallbackColor: this.fallbackColor }, { maxWidthCells: settings.imageWidthCells }),
		);
	}

	invalidate(): void {
		for (const image of this.images) image.invalidate();
	}

	render(width: number): string[] {
		const lines: string[] = [];
		for (const [index, image] of this.images.entries()) {
			lines.push("");
			if (this.settings.showImages) {
				lines.push(...image.render(Math.max(1, width - 1)).map((line) => ` ${line}`));
			} else {
				const part = this.parts[index];
				if (part) lines.push(` ${this.fallbackColor(imageFallback(part.mimeType, getImageDimensions(part.data, part.mimeType) ?? undefined))}`);
			}
		}
		return lines;
	}
}

class Transcript {
	readonly items: Component[] = [];
	private readonly tools = new Map<string, ToolExecutionComponent>();
	private readonly assistants: AssistantMessageComponent[] = [];
	private readonly definitions = new Map<string, AnyToolDefinition | undefined>();
	private processed = 0;
	private builtVersion = -1;
	private expanded = false;

	constructor(
		private readonly tail: SessionTail,
		private readonly tui: TUI,
		private readonly theme: Theme,
		private readonly cwd: string,
		private readonly images: ImageSettings,
	) {}

	/** Appends components for new entries; returns whether anything changed. */
	sync(): boolean {
		if (this.builtVersion === this.tail.version && this.processed <= this.tail.entries.length) return false;
		if (this.processed > this.tail.entries.length) this.clear();
		const markdownTheme = getMarkdownTheme();
		for (; this.processed < this.tail.entries.length; this.processed++) {
			const entry = this.tail.entries[this.processed];
			if (!entry || entry.type !== "message") continue;
			const message = entry.message as RawMessage | undefined;
			if (!message) continue;
			if (message.role === "user") {
				const text = messageText(message.content).trim();
				if (text) this.items.push(new UserMessageComponent(text, markdownTheme));
				const images = imageParts(message.content);
				if (images.length > 0) this.items.push(new PromptImages(images, this.images, this.theme));
			} else if (message.role === "assistant") {
				const component = new AssistantMessageComponent(message as unknown as AssistantMessage, !this.expanded, markdownTheme);
				this.assistants.push(component);
				this.items.push(component);
				for (const part of Array.isArray(message.content) ? message.content : []) {
					const call = part as { type?: string; id?: string; name?: string; arguments?: unknown };
					if (call.type !== "toolCall" || !call.id || !call.name) continue;
					const tool = new ToolExecutionComponent(call.name, call.id, call.arguments ?? {}, this.images, this.definition(call.name), this.tui, this.cwd);
					tool.setArgsComplete();
					tool.markExecutionStarted();
					tool.setExpanded(this.expanded);
					this.tools.set(call.id, tool);
					this.items.push(tool);
				}
			} else if (message.role === "toolResult" && message.toolCallId) {
				this.tools.get(message.toolCallId)?.updateResult(
					{
						content: Array.isArray(message.content) ? (message.content as Array<{ type: string; text?: string }>) : [],
						details: message.details,
						isError: message.isError === true,
					},
					false,
				);
			}
		}
		this.builtVersion = this.tail.version;
		return true;
	}

	setExpanded(expanded: boolean): void {
		this.expanded = expanded;
		for (const tool of this.tools.values()) tool.setExpanded(expanded);
		for (const assistant of this.assistants) assistant.setHideThinkingBlock(!expanded);
	}

	private definition(name: string): AnyToolDefinition | undefined {
		if (!this.definitions.has(name)) {
			let definition: AnyToolDefinition | undefined;
			try {
				definition = TOOL_FACTORIES[name]?.(this.cwd);
			} catch {
				definition = undefined;
			}
			this.definitions.set(name, definition);
		}
		return this.definitions.get(name);
	}

	private clear(): void {
		this.items.length = 0;
		this.tools.clear();
		this.assistants.length = 0;
		this.processed = 0;
	}
}

function joinSides(left: string, right: string, width: number): string {
	if (!right) return truncateToWidth(left, width, "");
	const fitted = truncateToWidth(left, Math.max(0, width - visibleWidth(right) - 1), "…");
	return fitted + " ".repeat(Math.max(1, width - visibleWidth(fitted) - visibleWidth(right))) + right;
}

class ChildViewer implements Component, Focusable {
	private readonly input = new Input();
	private readonly transcripts = new Map<string, Transcript>();
	private children: ChildSummary[] = [];
	private current: string;
	private selected = 0;
	private activeOnly = false;
	private expanded = false;
	private scrollFromBottom = 0;
	private bodyHeight = 10;
	private notice: { text: string; tone: "dim" | "error" | "success" | "warning" } | undefined;
	private interruptArmedUntil = 0;
	private frame = 0;
	private cache: { width: number; key: string; lines: string[] } | undefined;
	private panelTop = 0;
	private targets = new Map<number, string>();
	private readonly timer: ReturnType<typeof setInterval>;
	private _focused = false;

	constructor(
		private readonly tui: TUI,
		private readonly theme: Theme,
		private readonly registry: ChildRegistry,
		private readonly actions: ChildActions,
		private readonly fallbackCwd: string,
		private readonly images: ImageSettings,
		start: string,
		private readonly close: (current: string) => void,
	) {
		this.current = start;
		this.input.onSubmit = (value) => this.submit(value);
		this.refresh();
		this.selectCurrent();
		this.timer = setInterval(() => {
			this.frame++;
			this.refresh();
			this.tui.requestRender();
		}, 400);
	}

	get focused(): boolean {
		return this._focused;
	}

	set focused(value: boolean) {
		this._focused = value;
		this.input.focused = value;
	}

	dispose(): void {
		clearInterval(this.timer);
	}

	private done(): void {
		this.close(this.current);
	}

	private get child(): ChildSummary | undefined {
		return this.children.find((child) => child.sessionFile === this.current);
	}

	private get listed(): ChildSummary[] {
		return this.activeOnly ? this.children.filter(isActive) : this.children;
	}

	private get composing(): boolean {
		return this.input.getValue().length > 0;
	}

	private transcript(child: ChildSummary): Transcript {
		let transcript = this.transcripts.get(child.sessionFile);
		if (!transcript) {
			transcript = new Transcript(this.registry.tail(child.sessionFile), this.tui, this.theme, child.cwd ?? this.fallbackCwd, this.images);
			transcript.setExpanded(this.expanded);
			this.transcripts.set(child.sessionFile, transcript);
		}
		return transcript;
	}

	private refresh(): void {
		this.registry.refresh();
		const focused = this.listed[this.selected]?.sessionFile;
		this.children = this.registry.list();
		const index = focused ? this.listed.findIndex((child) => child.sessionFile === focused) : -1;
		this.selected = index >= 0 ? index : Math.min(this.selected, Math.max(0, this.listed.length - 1));
		const child = this.child;
		if (!child) return;
		this.registry.tail(child.sessionFile);
		if (this.transcript(child).sync()) this.cache = undefined;
	}

	private selectCurrent(): void {
		const index = this.listed.findIndex((child) => child.sessionFile === this.current);
		if (index >= 0) this.selected = index;
	}

	private open(sessionFile: string): void {
		if (sessionFile === this.current) return;
		this.current = sessionFile;
		this.scrollFromBottom = 0;
		this.notice = undefined;
		this.cache = undefined;
		this.input.setValue("");
		this.refresh();
		this.selectCurrent();
	}

	private move(delta: number): void {
		if (this.children.length < 2) return;
		const index = this.children.findIndex((child) => child.sessionFile === this.current);
		const next = this.children[(index + delta + this.children.length) % this.children.length];
		if (next) this.open(next.sessionFile);
	}

	private scroll(delta: number): void {
		this.scrollFromBottom = Math.max(0, this.scrollFromBottom + delta);
	}

	private submit(value: string): void {
		const text = value.trim();
		const child = this.child;
		if (!text || !child) return;
		this.input.setValue("");
		this.notice = { text: isActive(child) ? "Sending to subagent…" : "Continuing subagent…", tone: "dim" };
		void this.actions
			.message(child, text)
			.then((notice) => {
				this.notice = { text: notice, tone: "success" };
			})
			.catch((error: unknown) => {
				this.notice = { text: error instanceof Error ? error.message : String(error), tone: "error" };
			})
			.finally(() => this.tui.requestRender());
	}

	private interrupt(): void {
		const child = this.listed[this.selected];
		if (!child || !isActive(child)) {
			this.notice = { text: "That subagent is not running.", tone: "dim" };
			return;
		}
		if (Date.now() > this.interruptArmedUntil) {
			this.interruptArmedUntil = Date.now() + 2500;
			this.notice = { text: `Press ctrl+d again to interrupt ${child.agent}.`, tone: "warning" };
			return;
		}
		this.interruptArmedUntil = 0;
		this.notice = { text: "Interrupting…", tone: "dim" };
		void this.actions
			.interrupt(child)
			.then((notice) => {
				this.notice = { text: notice, tone: "success" };
			})
			.catch((error: unknown) => {
				this.notice = { text: error instanceof Error ? error.message : String(error), tone: "error" };
			})
			.finally(() => this.tui.requestRender());
	}

	handleInput(data: string): void {
		if (this.composing) {
			if (matchesKey(data, Key.escape) || matchesKey(data, Key.ctrl("c"))) this.input.setValue("");
			else this.input.handleInput(data);
			this.tui.requestRender();
			return;
		}
		const listed = this.listed;
		if (matchesKey(data, Key.escape) || matchesKey(data, Key.ctrl("c"))) {
			this.done();
			return;
		}
		if (matchesKey(data, Key.up)) {
			if (this.selected <= 0) {
				this.done();
				return;
			}
			this.selected--;
		} else if (matchesKey(data, Key.down)) {
			if (listed.length > 0) this.selected = (this.selected + 1) % listed.length;
		} else if (matchesKey(data, Key.enter)) {
			const target = listed[this.selected];
			if (target) this.open(target.sessionFile);
		} else if (matchesKey(data, Key.left)) {
			this.move(-1);
		} else if (matchesKey(data, Key.right)) {
			this.move(1);
		} else if (matchesKey(data, Key.pageUp)) {
			this.scroll(Math.max(1, this.bodyHeight - 2));
		} else if (matchesKey(data, Key.pageDown)) {
			this.scroll(-Math.max(1, this.bodyHeight - 2));
		} else if (matchesKey(data, Key.shift("up")) || matchesKey(data, Key.ctrlAlt("y"))) {
			this.scroll(1);
		} else if (matchesKey(data, Key.shift("down")) || matchesKey(data, Key.ctrlAlt("e"))) {
			this.scroll(-1);
		} else if (matchesKey(data, Key.home) || matchesKey(data, Key.ctrl("home")) || matchesKey(data, Key.ctrl("g"))) {
			this.scrollFromBottom = Number.MAX_SAFE_INTEGER;
		} else if (matchesKey(data, Key.end) || matchesKey(data, Key.ctrlAlt("g"))) {
			this.scrollFromBottom = 0;
		} else if (matchesKey(data, Key.ctrl("o"))) {
			this.expanded = !this.expanded;
			for (const transcript of this.transcripts.values()) transcript.setExpanded(this.expanded);
			this.cache = undefined;
		} else if (matchesKey(data, Key.ctrl("d"))) {
			this.interrupt();
		} else if (matchesKey(data, Key.ctrl("a"))) {
			const focused = listed[this.selected]?.sessionFile;
			this.activeOnly = !this.activeOnly;
			const index = this.listed.findIndex((child) => child.sessionFile === focused);
			this.selected = 0;
			if (index >= 0) this.selected = index;
			else this.selectCurrent();
		} else if (!data.startsWith("\x1b") && !/[\x00-\x1f\x7f]/.test(data)) {
			// Typing starts a message to the subagent on screen, like steering from its own composer.
			this.notice = undefined;
			this.input.handleInput(data);
		} else {
			return;
		}
		this.tui.requestRender();
	}

	handleMouse(event: TuiMouseEvent): TuiMouseEventResult | undefined {
		if (event.wheelDelta) {
			this.scroll(-event.wheelDelta * 3);
			return { handled: true, render: true };
		}
		if (event.type === "click" && event.button === "left") {
			const target = this.targets.get(event.y - this.panelTop);
			if (target) {
				this.open(target);
				return { handled: true, render: true };
			}
		}
		return { handled: true };
	}

	invalidate(): void {
		this.cache = undefined;
		for (const transcript of this.transcripts.values()) for (const item of transcript.items) item.invalidate();
	}

	private body(width: number, child: ChildSummary): string[] {
		const key = `${child.sessionFile}:${this.expanded}`;
		if (this.cache && this.cache.width === width && this.cache.key === key) return this.cache.lines;
		const lines: string[] = [];
		for (const item of this.transcript(child).items) lines.push(...item.render(width));
		this.cache = { width, key, lines };
		return lines;
	}

	/** Like clean-ui's turn row: `▣  Agent · model · 6s`, or a spinner and the current tool while running. */
	private statusRow(child: ChildSummary, width: number): string {
		const theme = this.theme;
		const marker = isActive(child)
			? statusGlyph(theme, child, this.frame)
			: theme.fg(child.status === "failed" ? "error" : "accent", "▣");
		const details = isActive(child)
			? [child.currentTool ?? "working"]
			: [child.model, formatElapsed(childElapsed(child)), child.toolCount > 0 ? `${child.toolCount} tool${child.toolCount === 1 ? "" : "s"}` : undefined];
		let left = `     ${marker}  ${theme.fg("text", titleCase(child.agent))}${theme.fg("dim", details.filter(Boolean).map((part) => ` · ${part}`).join(""))}`;
		if (child.status === "failed" && child.error) left += theme.fg("error", ` · ${child.error.split("\n")[0]}`);
		const right = this.scrollFromBottom > 0 ? theme.fg("accent", "Jump to latest ↓ ") : "";
		return joinSides(left, right, width);
	}

	private footer(child: ChildSummary, width: number): string {
		const theme = this.theme;
		const dim = (text: string) => theme.fg("dim", text);
		const stats = [child.cost > 0 ? `$${child.cost.toFixed(2)}` : undefined, child.background ? "background" : undefined].filter(Boolean).join(" · ");
		const right = [stats ? dim(stats) : "", `${theme.fg("text", "ctrl+o")} ${dim("details")}`].filter(Boolean).join("  ");
		return joinSides(`   ${dim(child.cwd ?? this.fallbackCwd)}`, right, width);
	}

	render(width: number): string[] {
		const theme = this.theme;
		const rows = Math.max(12, this.tui.terminal.rows);
		const pad = (line: string) => {
			const fitted = truncateToWidth(line, width, "");
			return fitted + " ".repeat(Math.max(0, width - visibleWidth(fitted)));
		};
		const child = this.child;
		if (!child) {
			const lines = [pad(theme.fg("muted", "  Subagent session not found.")), pad(theme.fg("dim", "  esc back to parent"))];
			while (lines.length < rows) lines.push(pad(""));
			return lines;
		}

		const panel = renderSubagentPanel(theme, width, {
			children: this.listed,
			selected: this.selected,
			activeOnly: this.activeOnly,
			frame: this.frame,
			viewing: this.current,
			notice: this.notice,
			extraHints: [{ label: "type", shortcut: isActive(child) ? "to steer" : "to continue" }],
		});
		const compose = this.composing
			? [
					panelBackground(theme, pad(`${theme.fg("accent", "┃")} ${this.input.render(Math.max(1, width - 4))[0] ?? ""}`)),
					panelBackground(theme, pad(`${theme.fg("accent", "┃")}  ${theme.fg("dim", `enter ${isActive(child) ? "steers" : "continues"} ${child.agent} · esc cancels`)}`)),
				]
			: [];
		const below = [pad(this.statusRow(child, width)), pad(""), ...compose.map((line) => truncateToWidth(line, width, "")), ...panel.lines, pad(this.footer(child, width))];

		this.bodyHeight = Math.max(1, rows - below.length);
		const bodyWidth = Math.max(1, width - 2);
		const body = this.body(bodyWidth, child);
		const maxScroll = Math.max(0, body.length - this.bodyHeight);
		this.scrollFromBottom = Math.min(this.scrollFromBottom, maxScroll);
		const start = Math.max(0, body.length - this.bodyHeight - this.scrollFromBottom);
		const visible = sliceWithImages(body, start, this.bodyHeight);
		if (body.length === 0) visible.push(theme.fg("dim", "  Waiting for the subagent's first message…"));
		while (visible.length < this.bodyHeight) visible.push("");

		// OpenCode's scrollbar: a thumb sized to the visible share, shown only when the transcript overflows.
		const scrollable = maxScroll > 0;
		const thumbSize = scrollable ? Math.max(1, Math.round((this.bodyHeight * this.bodyHeight) / body.length)) : 0;
		const thumbStart = scrollable ? Math.round(((this.bodyHeight - thumbSize) * start) / maxScroll) : 0;
		const bodyLines = visible.map((line, row) => {
			if (isImageLine(line)) return line;
			const fitted = truncateToWidth(line, bodyWidth, "");
			const bar = !scrollable
				? " "
				: row >= thumbStart && row < thumbStart + thumbSize
					? theme.fg("scrollbarThumb", "┃")
					: theme.fg("scrollbarTrack", "│");
			return `${fitted}${" ".repeat(Math.max(0, bodyWidth - visibleWidth(fitted)))} ${bar}`;
		});

		this.panelTop = bodyLines.length + 2 + compose.length;
		this.targets = panel.targets;
		return [...bodyLines, ...below];
	}
}

export async function openChildViewer(
	ctx: ExtensionContext,
	registry: ChildRegistry,
	actions: ChildActions,
	sessionFile: string,
	images: ImageSettings,
): Promise<string> {
	let viewer: ChildViewer | undefined;
	try {
		return await ctx.ui.custom<string>(
			(tui, theme, _keybindings, done) => {
				viewer = new ChildViewer(tui, theme, registry, actions, ctx.cwd, images, sessionFile, done);
				return viewer;
			},
			{ overlay: true, overlayOptions: { anchor: "top-left", width: "100%", maxHeight: "100%", margin: 0 } },
		);
	} finally {
		viewer?.dispose();
	}
}
