import type { ExtensionContext, Theme } from "@earendil-works/pi-coding-agent";
import { type Component, Key, matchesKey, type TUI, type TuiMouseEvent, type TuiMouseEventResult } from "@earendil-works/pi-tui";

import { type ChildRegistry, type ChildSummary, isActive } from "./children.ts";
import { renderSubagentPanel } from "./panel.ts";
import type { ChildActions } from "./viewer.ts";

class ChildPicker implements Component {
	private targets = new Map<number, string>();
	private children: ChildSummary[] = [];
	private selected = 0;
	private activeOnly = false;
	private frame = 0;
	private notice: string | undefined;
	private interruptArmedUntil = 0;
	private readonly timer: ReturnType<typeof setInterval>;

	constructor(
		private readonly tui: TUI,
		private readonly theme: Theme,
		private readonly registry: ChildRegistry,
		private readonly actions: ChildActions,
		private readonly done: (sessionFile: string | undefined) => void,
		activeOnly: boolean,
	) {
		this.activeOnly = activeOnly;
		this.refresh();
		const running = this.children.findLastIndex(isActive);
		this.selected = running >= 0 ? running : Math.max(0, this.children.length - 1);
		this.timer = setInterval(() => {
			this.frame++;
			this.refresh();
			this.tui.requestRender();
		}, 400);
	}

	dispose(): void {
		clearInterval(this.timer);
	}

	private refresh(): void {
		this.registry.refresh();
		const current = this.children[this.selected]?.sessionFile;
		const all = this.registry.list();
		this.children = this.activeOnly ? all.filter(isActive) : all;
		const index = current ? this.children.findIndex((child) => child.sessionFile === current) : -1;
		this.selected = index >= 0 ? index : Math.min(this.selected, Math.max(0, this.children.length - 1));
	}

	handleInput(data: string): void {
		const child = this.children[this.selected];
		if (matchesKey(data, Key.escape) || matchesKey(data, Key.ctrl("c"))) {
			this.done(undefined);
			return;
		}
		if (matchesKey(data, Key.up)) {
			if (this.selected === 0) {
				this.done(undefined);
				return;
			}
			this.selected--;
		} else if (matchesKey(data, Key.down)) {
			if (this.children.length > 0) this.selected = (this.selected + 1) % this.children.length;
		} else if (matchesKey(data, Key.enter)) {
			if (child) this.done(child.sessionFile);
			return;
		} else if (matchesKey(data, Key.ctrl("a"))) {
			this.activeOnly = !this.activeOnly;
			this.selected = 0;
			this.refresh();
		} else if (matchesKey(data, Key.ctrl("d")) && child) {
			if (!isActive(child)) this.notice = `${child.agent} is not running.`;
			else if (Date.now() > this.interruptArmedUntil) {
				this.interruptArmedUntil = Date.now() + 2500;
				this.notice = `Press ctrl+d again to interrupt ${child.agent}.`;
			} else {
				this.interruptArmedUntil = 0;
				this.notice = "Interrupting…";
				void this.actions
					.interrupt(child)
					.then((notice) => {
						this.notice = notice;
					})
					.catch((error: unknown) => {
						this.notice = error instanceof Error ? error.message : String(error);
					})
					.finally(() => this.tui.requestRender());
			}
		} else {
			return;
		}
		this.tui.requestRender();
	}

	invalidate(): void {}

	handleMouse(event: TuiMouseEvent): TuiMouseEventResult | undefined {
		if (event.type !== "click" || event.button !== "left") return undefined;
		const target = this.targets.get(event.y);
		if (!target) return undefined;
		this.done(target);
		return { handled: true };
	}

	render(width: number): string[] {
		const panel = renderSubagentPanel(this.theme, width, {
			children: this.children,
			selected: this.selected,
			activeOnly: this.activeOnly,
			frame: this.frame,
			notice: this.notice ? { text: this.notice, tone: "warning" } : undefined,
		});
		this.targets = panel.targets;
		return panel.lines;
	}
}

export async function pickChild(
	ctx: ExtensionContext,
	registry: ChildRegistry,
	actions: ChildActions,
	activeOnly = false,
): Promise<string | undefined> {
	let picker: ChildPicker | undefined;
	try {
		return await ctx.ui.custom<string | undefined>((tui, theme, _keybindings, done) => {
			picker = new ChildPicker(tui, theme, registry, actions, done, activeOnly);
			return picker;
		});
	} finally {
		picker?.dispose();
	}
}
