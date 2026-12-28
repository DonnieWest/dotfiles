import { readFileSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { isAbsolute, resolve } from "node:path";
import type { ExtensionAPI, ExtensionContext, Theme } from "@earendil-works/pi-coding-agent";
import { type Component, getImageDimensions, Image, imageFallback } from "@earendil-works/pi-tui";

/**
 * Draws images in the main transcript that pi otherwise leaves out:
 * - images attached to your own messages (pi's user message row is text only);
 * - image files read by Cursor-run tools, which reach pi only as `read <path>` trace text;
 * - local images an assistant links with Markdown `![alt](path)`.
 * Entries are display-only: they hold a reference, never image bytes, and are not sent to the model.
 */
const ENTRY_TYPE = "inline-images";
const MAX_FILE_BYTES = 25 * 1024 * 1024;
const FILE_CACHE_LIMIT = 32;
const MIME_BY_EXTENSION: Record<string, string> = {
	png: "image/png",
	jpg: "image/jpeg",
	jpeg: "image/jpeg",
	gif: "image/gif",
	webp: "image/webp",
};
const IMAGE_PATH = /\.(png|jpe?g|gif|webp)$/i;
const CURSOR_READ_TRACE = /^read (.+?)\s*$/;
const MARKDOWN_IMAGE = /!\[[^\]]*\]\(\s*<?([^)\s>]+)>?(?:\s+"[^"]*")?\s*\)/g;

interface InlineImagesData {
	/** Timestamp of the user message whose attachments to draw. */
	attachmentsOf?: number;
	/** Absolute paths of image files to load at render time. */
	files?: string[];
}

interface ImageSource {
	data: string;
	mimeType: string;
	label?: string;
}

interface Part {
	type?: string;
	text?: string;
	thinking?: string;
	data?: string;
	mimeType?: string;
}

interface MessageLike {
	role?: string;
	timestamp?: number;
	content?: unknown;
}

function parts(message: MessageLike): Part[] {
	return Array.isArray(message.content) ? (message.content as Part[]) : [];
}

function attachedImages(message: MessageLike): ImageSource[] {
	return parts(message).flatMap((part) =>
		part.type === "image" && typeof part.data === "string" && typeof part.mimeType === "string"
			? [{ data: part.data, mimeType: part.mimeType }]
			: [],
	);
}

function resolvePath(raw: string, cwd: string): string | undefined {
	let path = raw.trim();
	if (path.startsWith("file://")) path = decodeURIComponent(path.slice("file://".length));
	if (/^[a-z][a-z0-9+.-]*:/i.test(path)) return undefined;
	if (path === "~" || path.startsWith("~/")) path = `${homedir()}${path.slice(1)}`;
	return isAbsolute(path) ? path : resolve(cwd, path);
}

function isImageFile(path: string): boolean {
	if (!IMAGE_PATH.test(path)) return false;
	try {
		const stat = statSync(path);
		return stat.isFile() && stat.size > 0 && stat.size <= MAX_FILE_BYTES;
	} catch {
		return false;
	}
}

/** Image files named by Cursor `read` traces and Markdown image links in an assistant message. */
function referencedImageFiles(message: MessageLike, cwd: string): string[] {
	const candidates: string[] = [];
	for (const part of parts(message)) {
		if (part.type === "thinking" && typeof part.thinking === "string") {
			const firstLine = part.thinking.split("\n", 1)[0] ?? "";
			const match = CURSOR_READ_TRACE.exec(firstLine);
			if (match?.[1]) candidates.push(match[1]);
		} else if (part.type === "text" && typeof part.text === "string") {
			for (const match of part.text.matchAll(MARKDOWN_IMAGE)) if (match[1]) candidates.push(match[1]);
		}
	}
	const files: string[] = [];
	for (const candidate of candidates) {
		const path = resolvePath(candidate, cwd);
		if (path && !files.includes(path) && isImageFile(path)) files.push(path);
	}
	return files;
}

const fileCache = new Map<string, { mtimeMs: number; source: ImageSource }>();

function loadImageFile(path: string): ImageSource | undefined {
	const mimeType = MIME_BY_EXTENSION[path.split(".").pop()?.toLowerCase() ?? ""];
	if (!mimeType) return undefined;
	try {
		const stat = statSync(path);
		if (!stat.isFile() || stat.size > MAX_FILE_BYTES) return undefined;
		const cached = fileCache.get(path);
		if (cached?.mtimeMs === stat.mtimeMs) return cached.source;
		const source = { data: readFileSync(path).toString("base64"), mimeType, label: path };
		fileCache.delete(path);
		fileCache.set(path, { mtimeMs: stat.mtimeMs, source });
		if (fileCache.size > FILE_CACHE_LIMIT) fileCache.delete(fileCache.keys().next().value as string);
		return source;
	} catch {
		return undefined;
	}
}

class InlineImages implements Component {
	private readonly images: Image[];
	private readonly color: (text: string) => string;

	constructor(
		private readonly sources: ImageSource[],
		private readonly missing: string[],
		private readonly showImages: boolean,
		widthCells: number,
		theme: Theme,
	) {
		this.color = (text) => theme.fg("muted", text);
		this.images = sources.map(
			(source) =>
				new Image(source.data, source.mimeType, { fallbackColor: this.color }, { maxWidthCells: widthCells, filename: source.label }),
		);
	}

	invalidate(): void {
		for (const image of this.images) image.invalidate();
	}

	render(width: number): string[] {
		const lines: string[] = [];
		const inner = Math.max(1, width - 1);
		for (const [index, image] of this.images.entries()) {
			if (index > 0) lines.push("");
			const source = this.sources[index];
			if (source?.label) lines.push(` ${this.color(source.label)}`);
			if (this.showImages) {
				lines.push(...image.render(inner).map((line) => ` ${line}`));
			} else if (source) {
				const dimensions = getImageDimensions(source.data, source.mimeType) ?? undefined;
				lines.push(` ${this.color(imageFallback(source.mimeType, dimensions))}`);
			}
		}
		for (const path of this.missing) lines.push(` ${this.color(`[image no longer available: ${path}]`)}`);
		return lines;
	}
}

export default function inlineImages(pi: ExtensionAPI): void {
	let context: ExtensionContext | undefined;

	function findAttachments(entryParentId: string | null, timestamp: number): ImageSource[] {
		const session = context?.sessionManager;
		let id = entryParentId;
		for (let step = 0; id && session && step < 8; step++) {
			const entry = session.getEntry(id);
			if (!entry) break;
			if (entry.type === "message") {
				const message = entry.message as MessageLike;
				if (message.role === "user" && message.timestamp === timestamp) return attachedImages(message);
			}
			id = entry.parentId;
		}
		return [];
	}

	pi.registerEntryRenderer<InlineImagesData>(ENTRY_TYPE, (entry, _options, theme) => {
		const data = entry.data ?? {};
		const sources: ImageSource[] = [];
		const missing: string[] = [];
		if (typeof data.attachmentsOf === "number") sources.push(...findAttachments(entry.parentId, data.attachmentsOf));
		for (const path of data.files ?? []) {
			const source = loadImageFile(path);
			if (source) sources.push(source);
			else missing.push(path);
		}
		if (sources.length === 0 && missing.length === 0) return undefined;
		const terminal = pi.getSettings().terminal;
		return new InlineImages(sources, missing, terminal?.showImages ?? true, terminal?.imageWidthCells ?? 60, theme);
	});

	// Extensions see message_end before pi saves the message, and pi finishes each event before the
	// next one starts, so entries wait for the next event to land below their message.
	let pending: InlineImagesData[] = [];
	function flush(): void {
		for (const data of pending.splice(0)) pi.appendEntry(ENTRY_TYPE, data);
	}

	pi.on("session_start", (_event, ctx) => {
		context = ctx;
		pending = [];
	});

	pi.on("message_end", (event, ctx) => {
		context = ctx;
		if (ctx.mode !== "tui") return;
		const message = event.message as MessageLike;
		if (message.role === "user" && typeof message.timestamp === "number" && attachedImages(message).length > 0) {
			pending.push({ attachmentsOf: message.timestamp });
		} else if (message.role === "assistant") {
			const files = referencedImageFiles(message, ctx.cwd);
			if (files.length > 0) pending.push({ files });
		}
	});

	pi.on("message_start", flush);
	pi.on("turn_end", flush);
	pi.on("agent_end", flush);

	pi.on("session_shutdown", () => {
		context = undefined;
		pending = [];
		fileCache.clear();
	});
}
