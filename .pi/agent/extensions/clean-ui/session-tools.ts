import type { AssistantMessage } from "@earendil-works/pi-ai";
import type { ExtensionAPI, ExtensionCommandContext } from "@earendil-works/pi-coding-agent";

interface Hit {
	entryId: string;
	role: string;
	text: string;
}

function messageText(content: unknown): string {
	if (typeof content === "string") return content;
	if (!Array.isArray(content)) return "";
	return content
		.map((part) => (part && typeof part === "object" && (part as { type?: string }).type === "text" ? String((part as { text?: string }).text ?? "") : ""))
		.join(" ");
}

function oneLine(text: string, max = 90): string {
	const flat = text.replace(/\s+/g, " ").trim();
	return flat.length > max ? `${flat.slice(0, max - 1)}…` : flat;
}

function collect(ctx: ExtensionCommandContext, roles: readonly string[]): Hit[] {
	const hits: Hit[] = [];
	for (const entry of ctx.sessionManager.getBranch()) {
		if (entry.type !== "message" || !roles.includes(entry.message.role)) continue;
		const text = messageText((entry.message as { content?: unknown }).content);
		if (text.trim()) hits.push({ entryId: entry.id, role: entry.message.role, text });
	}
	return hits;
}

async function pickAndJump(ctx: ExtensionCommandContext, title: string, hits: Hit[]): Promise<void> {
	const labels = hits.map((hit, index) => `${index + 1}. ${hit.role === "user" ? "you" : "pi "} ${oneLine(hit.text)}`);
	const choice = await ctx.ui.select(title, labels);
	if (!choice) return;
	const hit = hits[labels.indexOf(choice)];
	if (!hit) return;
	const action = await ctx.ui.select(oneLine(hit.text, 60), ["Navigate here", "Fork from here"]);
	if (action === "Navigate here") await ctx.navigateTree(hit.entryId);
	else if (action === "Fork from here") await ctx.fork(hit.entryId, { position: "at" });
}

export function registerSessionTools(pi: ExtensionAPI): void {
	pi.registerCommand("timeline", {
		description: "Jump to or fork from an earlier message",
		handler: async (_args, ctx) => {
			const hits = collect(ctx, ["user"]);
			if (hits.length === 0) return void ctx.ui.notify("No messages yet.", "info");
			await pickAndJump(ctx, "Timeline", hits);
		},
	});

	pi.registerCommand("find", {
		description: "Search this session's messages",
		handler: async (args, ctx) => {
			const query = args.trim().toLowerCase();
			if (!query) return void ctx.ui.notify("Usage: /find <text>", "info");
			const hits = collect(ctx, ["user", "assistant"]).filter((hit) => hit.text.toLowerCase().includes(query));
			if (hits.length === 0) return void ctx.ui.notify(`No matches for "${args.trim()}".`, "info");
			await pickAndJump(ctx, `${hits.length} match${hits.length === 1 ? "" : "es"}`, hits);
		},
	});

	pi.registerCommand("stats", {
		description: "Show session statistics",
		handler: async (_args, ctx) => {
			let user = 0;
			let assistant = 0;
			let input = 0;
			let output = 0;
			let read = 0;
			let write = 0;
			let cost = 0;
			const tools = new Map<string, number>();
			for (const entry of ctx.sessionManager.getEntries()) {
				if (entry.type !== "message") continue;
				if (entry.message.role === "user") user++;
				if (entry.message.role !== "assistant") continue;
				assistant++;
				const message = entry.message as AssistantMessage;
				input += message.usage.input;
				output += message.usage.output;
				read += message.usage.cacheRead ?? 0;
				write += message.usage.cacheWrite ?? 0;
				cost += message.usage.cost.total;
				for (const part of message.content) {
					if (part.type === "toolCall") tools.set(part.name, (tools.get(part.name) ?? 0) + 1);
				}
			}
			const prompt = input + read + write;
			const topTools = [...tools.entries()]
				.sort((a, b) => b[1] - a[1])
				.slice(0, 6)
				.map(([name, count]) => `${name} ${count}`)
				.join(", ");
			ctx.ui.notify(
				[
					`Messages: ${user} user, ${assistant} assistant`,
					`Tokens: ${input} in, ${output} out, ${read} cache read, ${write} cache write`,
					`Cache hit: ${prompt > 0 ? ((read / prompt) * 100).toFixed(1) : "0.0"}%`,
					`Cost: $${cost.toFixed(2)}`,
					`Tools: ${topTools || "none"}`,
				].join("\n"),
				"info",
			);
		},
	});

	pi.registerCommand("diff", {
		description: "View uncommitted changes",
		handler: async (_args, ctx) => {
			const status = await pi.exec("git", ["status", "--porcelain"], { cwd: ctx.cwd });
			const files = status.stdout
				.split("\n")
				.filter(Boolean)
				.map((line) => ({ code: line.slice(0, 2), path: line.slice(3) }));
			if (status.code !== 0 || files.length === 0) return void ctx.ui.notify("No uncommitted changes.", "info");
			const labels = files.map((file) => `${file.code} ${file.path}`);
			const choice = await ctx.ui.select(`${files.length} changed file${files.length === 1 ? "" : "s"}`, labels);
			const file = choice ? files[labels.indexOf(choice)] : undefined;
			if (!file) return;
			const untracked = file.code === "??";
			const diff = untracked
				? await pi.exec("git", ["diff", "--no-index", "--", "/dev/null", file.path], { cwd: ctx.cwd })
				: await pi.exec("git", ["diff", "HEAD", "--", file.path], { cwd: ctx.cwd });
			await ctx.ui.editor(file.path, diff.stdout || "(no textual diff)");
		},
	});
}
