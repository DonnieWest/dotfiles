import { homedir } from "node:os";
import {
	createBashToolDefinition,
	createEditToolDefinition,
	createFindToolDefinition,
	createGrepToolDefinition,
	createLsToolDefinition,
	createReadToolDefinition,
	createWriteToolDefinition,
	DEFAULT_MAX_BYTES,
	type ExtensionAPI,
	type Theme,
} from "@earendil-works/pi-coding-agent";
import { Container, Text } from "@earendil-works/pi-tui";
import { Type } from "typebox";
import { harness, type Mode } from "./harness.ts";
import { absolute, anchored, snapshot } from "./hashline.ts";
import { outline } from "./structure.ts";

interface TextResult {
	content: Array<{ type: string; text?: string }>;
}

function shortPath(path: string): string {
	const home = homedir();
	return path.startsWith(home) ? `~${path.slice(home.length)}` : path;
}

function oneLine(value: string, limit = 110): string {
	const compact = value.replace(/\s+/g, " ").trim();
	return compact.length > limit ? `${compact.slice(0, limit - 1)}…` : compact;
}

function compactResult(
	result: TextResult,
	expanded: boolean,
	isError: boolean,
	color: (name: "error" | "toolOutput", text: string) => string,
) {
	const text = result.content
		.flatMap((part) => (part.type === "text" && typeof part.text === "string" ? [part.text] : []))
		.join("\n")
		.trim();

	if (!text || (!expanded && !isError)) return new Container();
	const visible = isError && !expanded ? text.split("\n").slice(0, 6).join("\n") : text;
	return new Text(color(isError ? "error" : "toolOutput", visible), 2, 0);
}

function toolLine(label: string, detail: string, theme: { fg(name: "toolTitle" | "accent" | "muted", text: string): string }) {
	const marker = theme.fg("muted", "›");
	const name = theme.fg("toolTitle", label);
	const value = detail ? ` ${theme.fg("accent", detail)}` : "";
	return new Text(`${marker} ${name}${value}`, 1, 0);
}

export default function compactToolsExtension(pi: ExtensionAPI): void {
	const cwd = process.cwd();
	const read = createReadToolDefinition(cwd);
	const bash = createBashToolDefinition(cwd);
	const edit = createEditToolDefinition(cwd);
	const write = createWriteToolDefinition(cwd);
	const grep = createGrepToolDefinition(cwd);
	const find = createFindToolDefinition(cwd);
	const ls = createLsToolDefinition(cwd);
	const state = harness(pi, registerEdit);
	const specialists = new Set(["web_search", "fetch_content", "get_search_content", "lens_diagnostic_mark"]);
	const readDescription = "Read text (2000 lines/50KB; continue with offset) or image attachments (jpg/png/gif/webp/bmp). Large JS/TS may show outlines; set offset=1 for source.";

	pi.registerTool({
		...read,
		description: readDescription,
		prepareLoadout({ declared, callable }) {
			if (!state.tools || !declared.some(t => t.name === "codemode")) return;
			const names = declared.map(t => t.name).filter(name =>
				specialists.has(name) && callable.some(t => t.name === name));
			if (!names.length) return;
			return {
				hiddenDeclarations: names,
				descriptions: { read: `${readDescription} Discover ${names.join(", ")} via codemode api(name); invoke there.` },
			};
		},
		async execute(id, args, signal, update, ctx) {
			const result = await read.execute(id, args, signal, update, ctx);
			const source = result.structuredContent;
			if (typeof source !== "string" || result.isError) return result;
			const full = state.structure && args.offset === undefined && args.limit === undefined &&
				/\.[cm]?[jt]sx?$/.test(args.path);
			const hash = state.mode === "hashline";
			const file = hash || (full && result.details?.truncation)
				? await snapshot(absolute(ctx.cwd, args.path)).catch(() => undefined) : undefined;
			const text = full && (!result.details?.truncation || file) ? outline(args.path, file?.text ?? source) : undefined;
			if (text && Buffer.byteLength(text) <= DEFAULT_MAX_BYTES) {
				// Codemode consumes structuredContent and must still receive source.
				return { ...result, content: [{ type: "text", text }], details: undefined };
			}
			if (!hash) return result;
			const numbered = file && state.snapshots.numbered(file, args.offset ?? 1, args.limit);
			const display = numbered ?? `${source}\n[No anchor available. Use native editing for this file.]`;
			return { ...result, content: [{ type: "text", text: display }] };
		},
		renderShell: "self",
		renderCall: (args, theme) => toolLine("read", shortPath(args.path || ""), theme),
		renderResult: (result, options, theme, context) =>
			compactResult(result, options.expanded, context.isError, (name, text) => theme.fg(name, text)),
	});

	pi.registerTool({
		...bash,
		renderShell: "self",
		renderCall: (args, theme, context) =>
			toolLine("$", context.expanded ? (args.command || "").trim() : oneLine(args.command || ""), theme),
		renderResult: (result, options, theme, context) =>
			compactResult(result, options.expanded, context.isError, (name, text) => theme.fg(name, text)),
	});

	const editView = {
		renderShell: "self" as const,
		renderCall: (args: { path?: string; edits?: unknown[] }, theme: Theme) => {
			let count = "";
			if (Array.isArray(args.edits)) {
				const noun = args.edits.length === 1 ? "change" : "changes";
				count = ` · ${args.edits.length} ${noun}`;
			}
			return toolLine("edit", `${shortPath(args.path || "")}${count}`, theme);
		},
		renderResult: (result: TextResult, options: { expanded: boolean }, theme: Theme, context: { isError: boolean }) =>
			compactResult(result, options.expanded, context.isError, (name, text) => theme.fg(name, text)),
	};
	function registerEdit(mode: Mode, compact = false) {
		if (mode === "native") {
			// Keep native validation, argument repair and execution. The guidelines
			// already describe unique matches, batching and merging nearby edits.
			const parameters = compact ? Type.Object({
				path: Type.String({ description: "Relative or absolute file path" }),
				edits: Type.Array(Type.Object({
					oldText: Type.String({ description: "Exact original text" }),
					newText: Type.String({ description: "Replacement" }),
				}), { minItems: 1 }),
			}) : edit.parameters;
			pi.registerTool({
				...edit, ...editView, parameters,
				description: compact ? "Apply disjoint replacements against one original file."
					: "Batch short, unique, disjoint exact replacements against one original file. Merge nearby changes.",
			});
			return;
		}
		pi.registerTool({
			name: "edit", label: "edit", ...editView,
			description: "Replace observed 1-based line ranges from one read/grep snapshot. Batch disjoint edits against original lines. Re-read after edits or stale IDs.",
			promptSnippet: "Edit lines by snapshot ID and range",
			parameters: anchored,
			execute: (id, args, signal, _update, ctx) => state.snapshots.edit(id, args, signal, ctx),
		});
	}
	registerEdit(state.mode);

	pi.registerTool({
		...write,
		renderShell: "self",
		renderCall: (args, theme) => toolLine("write", shortPath(args.path || ""), theme),
		renderResult: (result, options, theme, context) =>
			compactResult(result, options.expanded, context.isError, (name, text) => theme.fg(name, text)),
	});

	pi.registerTool({
		...grep,
		async execute(id, args, signal, update, ctx) {
			const result = await grep.execute(id, args, signal, update, ctx);
			const part = result.content[0];
			if (state.mode === "hashline" && part?.type === "text" && !result.isError) {
				part.text = await state.snapshots.grep(absolute(ctx.cwd, args.path ?? "."), part.text).catch(() => part.text);
			}
			return result;
		},
		renderShell: "self",
		renderCall: (args, theme) => toolLine("grep", `${oneLine(args.pattern || "", 72)} · ${shortPath(args.path || ".")}`, theme),
		renderResult: (result, options, theme, context) =>
			compactResult(result, options.expanded, context.isError, (name, text) => theme.fg(name, text)),
	});

	pi.registerTool({
		...find,
		renderShell: "self",
		renderCall: (args, theme) => toolLine("find", `${args.pattern || "*"} · ${shortPath(args.path || ".")}`, theme),
		renderResult: (result, options, theme, context) =>
			compactResult(result, options.expanded, context.isError, (name, text) => theme.fg(name, text)),
	});

	pi.registerTool({
		...ls,
		renderShell: "self",
		renderCall: (args, theme) => toolLine("ls", shortPath(args.path || "."), theme),
		renderResult: (result, options, theme, context) =>
			compactResult(result, options.expanded, context.isError, (name, text) => theme.fg(name, text)),
	});
}
