import { createRequire } from "node:module";
import { extname } from "node:path";

type Parser = typeof import("../../npm/node_modules/@ast-grep/napi");
let parser: Parser | undefined;
const functions = new Set([
	"function_declaration", "function_expression", "arrow_function", "method_definition",
	"generator_function", "generator_function_declaration",
]);

// Use pi-lens's installed parser if present. Only hide complete interior lines.
export function outline(path: string, source: string): string | undefined {
	const ext = extname(path);
	if (!/^\.(?:[cm]?[jt]s|[jt]sx)$/.test(ext) || source.length > 512_000) return;
	const lines = source.split("\n");
	if (lines.length < 100) return;
	try {
		parser ??= createRequire(new URL("../../npm/package.json", import.meta.url))("@ast-grep/napi") as Parser;
		const lang = ext === ".tsx" ? parser.Lang.Tsx : ext.endsWith("ts") ? parser.Lang.TypeScript : parser.Lang.JavaScript;
		const root = parser.parse(lang, source).root();
		if (root.find({ rule: { kind: "ERROR" } })) return;
		const result = ["[Outline only; read offset=1 for source or use the ranges below.]"];
		let cursor = 0;
		const blocks = root.findAll({ rule: { kind: "statement_block" } })
			.filter(block => functions.has(String(block.parent()?.kind())));
		for (const [index, block] of blocks.entries()) {
			const { start, end } = block.range();
			const count = end.line - start.line - 1;
			if (start.line < cursor || count < 6) continue;
			// Leave container functions open so nested declarations, registrations
			// and callback signatures remain navigable. Fold their leaves instead.
			const next = blocks[index + 1];
			if (next && next.range().start.index < end.index) continue;
			result.push(...lines.slice(cursor, start.line + 1), `… read offset=${start.line + 2} limit=${count}`);
			cursor = end.line;
		}
		if (!cursor) return;
		const text = result.concat(lines.slice(cursor)).join("\n");
		if (text.length < source.length * 0.85 && result.length + lines.length - cursor <= 2000) return text;
	} catch {
		// Missing native bindings or unsupported syntax must never prevent a normal read.
		return;
	}
}
