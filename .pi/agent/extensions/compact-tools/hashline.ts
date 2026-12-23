import { createHash } from "node:crypto";
import { constants } from "node:fs";
import { access, readFile, realpath, stat, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { basename, resolve } from "node:path";
import { createEditToolDefinition, DEFAULT_MAX_BYTES, type ExtensionToolContext } from "@earendil-works/pi-coding-agent";
import { Type, type Static } from "typebox";

export const anchored = Type.Object({
	path: Type.String(),
	snapshot: Type.String({ description: "ID from read or grep, without #" }),
	edits: Type.Array(Type.Object({
		start: Type.Integer({ minimum: 1 }),
		end: Type.Integer({ minimum: 1, description: "Inclusive; use start-1 to insert before start" }),
		lines: Type.Array(Type.String(), { description: "Replacement lines without numbers or newlines; [] deletes" }),
	}, { additionalProperties: false }), { minItems: 1 }),
}, { additionalProperties: false });

export function absolute(cwd: string, path: string) {
	return resolve(cwd, path.startsWith("~/") ? homedir() + path.slice(1) : path);
}

export async function snapshot(path: string) {
	const target = await realpath(path);
	const info = await stat(target);
	if (!info.isFile() || info.size > 1024 * 1024) return;
	const bytes = await readFile(target);
	const raw = bytes.toString("utf8");
	if (!Buffer.from(raw).equals(bytes) || raw.includes("\0") || /\r(?!\n)/.test(raw)) return;
	if (raw.includes("\r\n") && /(?<!\r)\n/.test(raw)) return;
	const id = createHash("sha256").update(target).update("\0").update(bytes).digest("hex").slice(0, 16);
	const text = raw.replace(/^\uFEFF/, "").replaceAll("\r\n", "\n");
	const lines = text.replace(/\n$/, "").split("\n");
	return { target, id, bytes, text, lines };
}

type File = NonNullable<Awaited<ReturnType<typeof snapshot>>>;
const stale = "Unknown or stale snapshot. Read the target range again before editing.";

export class Snapshots {
	private seen = new Map<string, Set<number>>();

	observe(file: File, line: number) {
		let numbers = this.seen.get(file.id);
		if (!numbers) {
			if (this.seen.size >= 32) this.seen.delete(this.seen.keys().next().value!);
			numbers = new Set();
			this.seen.set(file.id, numbers);
		}
		numbers.add(line);
	}

	numbered(file: File, offset: number, limit?: number) {
		if (!file.text || !Number.isSafeInteger(offset) || offset < 1 ||
			(limit !== undefined && (!Number.isSafeInteger(limit) || limit < 1))) return;
		const out = [`[snapshot #${file.id}]`];
		let size = 128;
		let n = offset;
		for (; n <= file.lines.length && n - offset < Math.min(limit ?? 1998, 1998); n++) {
			const row = `${n}:${file.lines[n - 1]}`;
			size += Buffer.byteLength(row) + 1;
			if (size > DEFAULT_MAX_BYTES) break;
			out.push(row);
			this.observe(file, n);
		}
		if (n === offset) return;
		if (n <= file.lines.length) out.push(`[Continue with read offset=${n}]`);
		return out.join("\n");
	}

	async grep(path: string, output: string) {
		const directory = (await stat(path)).isDirectory();
		const files = new Map<string, File | undefined>();
		const rows = output.split("\n");
		let budget = DEFAULT_MAX_BYTES - Buffer.byteLength(output);
		for (const [i, row] of rows.entries()) {
			const match = /^([^:]+):(\d+): (.*)$/.exec(row);
			if (!match || budget < 17) continue;
			const [, name, number, text] = match;
			if (name.startsWith("/") || name.split("/").includes("..") || (!directory && name !== basename(path))) continue;
			if (!files.has(name)) {
				if (files.size >= 16) continue;
				files.set(name, await snapshot(directory ? resolve(path, name) : path).catch(() => undefined));
			}
			const file = files.get(name);
			if (!file || file.lines[Number(number) - 1] !== text) continue;
			this.observe(file, Number(number));
			rows[i] = `${name}#${file.id}:${number}: ${text}`;
			budget -= 17;
		}
		return rows.join("\n");
	}

	async edit(id: string, input: Static<typeof anchored>, signal: AbortSignal | undefined, ctx: ExtensionToolContext) {
		const seen = this.seen.get(input.snapshot);
		if (!seen) throw new Error(stale);
		const file = await snapshot(absolute(ctx.cwd, input.path));
		if (!file || file.id !== input.snapshot) throw new Error(stale);
		if (!file.text) throw new Error("Empty file: use write.");
		const output: string[] = [];
		let cursor = 1;
		let previous = 0;
		for (const { start, end, lines } of [...input.edits].sort((a, b) => a.start - b.start)) {
			if (start <= previous || start < cursor || end < start - 1 || end > file.lines.length ||
				lines.some(line => /[\r\n\0]/.test(line))) throw new Error("Invalid or overlapping line edits.");
			const first = Math.min(start, file.lines.length);
			for (let n = first; n <= Math.max(first, end); n++) {
				if (!seen.has(n)) throw new Error(`Unseen line ${n}. Read offset=${n} limit=${Math.max(1, end - n + 1)}.`);
			}
			for (let n = cursor; n < start; n++) output.push(file.lines[n - 1]);
			for (const line of lines) output.push(line);
			cursor = end + 1;
			previous = start;
		}
		const lines = output.concat(file.lines.slice(cursor - 1));
		const next = lines.join("\n") + (lines.length && file.text.endsWith("\n") ? "\n" : "");
		if (next === file.text) throw new Error("No changes.");

		// Pi owns the mutation queue and produces its normal diff/patch. Verify the
		// exact bytes inside that queue before Pi can attempt fuzzy matching.
		const native = createEditToolDefinition(ctx.cwd, { operations: {
			access: path => access(path, constants.R_OK | constants.W_OK),
			async readFile(path) {
				const current = await readFile(path);
				if (path !== file.target || !current.equals(file.bytes)) throw new Error(stale);
				return current;
			},
			async writeFile(path, content) {
				if (!(await readFile(path)).equals(file.bytes)) throw new Error(stale);
				signal?.throwIfAborted();
				await writeFile(path, content);
			},
		} });
		const result = await native.execute(id, {
			path: file.target, edits: [{ oldText: file.text, newText: next }],
		}, signal, undefined, ctx);
		this.seen.delete(file.id);
		return { ...result, content: [{ type: "text" as const, text: `Applied ${input.edits.length} edit(s). Read again for fresh anchors.` }] };
	}
}
