import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

const ENTRY_TYPE = "compact-edit";
const PREFIX = "The conversation history before this point was compacted into the following summary:\n\n<summary>\n";
const SUFFIX = "\n</summary>";

interface CompactEditData {
	compactionId: string;
	summary: string;
}

interface LatestCompaction {
	id: string;
	summary: string;
	edited: boolean;
}

/** Latest compaction on the active branch, with the newest edit overlay for it if any. */
function latestCompaction(ctx: ExtensionContext): LatestCompaction | undefined {
	const branch = ctx.sessionManager.getBranch();
	let compaction: { id: string; summary: string } | undefined;
	for (const entry of branch) {
		if (entry.type === "compaction") compaction = { id: entry.id, summary: entry.summary };
	}
	if (!compaction) return undefined;
	let edited: string | undefined;
	for (const entry of branch) {
		if (entry.type !== "custom" || entry.customType !== ENTRY_TYPE) continue;
		const data = entry.data as CompactEditData | undefined;
		if (data?.compactionId === compaction.id && typeof data.summary === "string") edited = data.summary;
	}
	return { id: compaction.id, summary: edited ?? compaction.summary, edited: edited !== undefined };
}

function textOf(content: unknown): string | undefined {
	if (typeof content === "string") return content;
	if (Array.isArray(content) && content.length === 1 && content[0]?.type === "text") return content[0].text;
	return undefined;
}

export default function editCompactExtension(pi: ExtensionAPI): void {
	pi.registerCommand("edit-compact", {
		description: "Edit the current compaction summary: /edit-compact [reset]",
		handler: async (args, ctx) => {
			const current = latestCompaction(ctx);
			if (!current) {
				ctx.ui.notify("No compaction on the current branch.", "warning");
				return;
			}
			if (args.trim() === "reset") {
				const original = ctx.sessionManager.getEntry(current.id);
				if (original?.type !== "compaction") return;
				pi.appendEntry<CompactEditData>(ENTRY_TYPE, { compactionId: current.id, summary: original.summary });
				ctx.ui.notify("Compaction summary reset to original.", "info");
				return;
			}
			const next = await ctx.ui.editor("Edit compacted context", current.summary);
			if (next === undefined || next === current.summary) {
				ctx.ui.notify("Compaction summary unchanged.", "info");
				return;
			}
			pi.appendEntry<CompactEditData>(ENTRY_TYPE, { compactionId: current.id, summary: next });
			ctx.ui.notify("Compaction summary updated; it applies from the next request.", "info");
		},
	});

	// Non-destructive overlay: the raw compaction entry is untouched; edits are branch-relative.
	pi.on("context", async (event, ctx) => {
		const current = latestCompaction(ctx);
		if (!current?.edited) return;
		let changed = false;
		const messages = event.messages.map((message) => {
			const m = message as { role: string; summary?: string; content?: unknown };
			if (m.role === "compactionSummary") {
				changed = true;
				return { ...message, summary: current.summary };
			}
			const text = m.role === "user" ? textOf(m.content) : undefined;
			if (text?.startsWith(PREFIX) && text.endsWith(SUFFIX)) {
				changed = true;
				const content = [{ type: "text", text: PREFIX + current.summary + SUFFIX }];
				return { ...message, content };
			}
			return message;
		});
		return changed ? { messages } : undefined;
	});
}
