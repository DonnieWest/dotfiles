import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

const modules = execFileSync("npm", ["root", "-g"], { encoding: "utf8" }).trim();
const { discoverAndLoadExtensions } = await import(join(modules, "@earendil-works/pi-coding-agent/dist/index.js"));

async function setup(t) {
	const cwd = await mkdtemp(join(tmpdir(), "pi-harness-"));
	const previous = process.env.PI_CODING_AGENT_DIR;
	process.env.PI_CODING_AGENT_DIR = cwd;
	t.after(async () => {
		if (previous === undefined) delete process.env.PI_CODING_AGENT_DIR;
		else process.env.PI_CODING_AGENT_DIR = previous;
		await rm(cwd, { recursive: true, force: true });
	});
	const loaded = await discoverAndLoadExtensions([join(import.meta.dirname, "index.ts")], cwd, cwd);
	assert.deepEqual(loaded.errors, []);
	const [ext] = loaded.extensions;
	const tool = name => ext.tools.get(name).definition;
	loaded.runtime.getAllTools = () => [...ext.tools.keys()].map(tool);
	loaded.runtime.getActiveTools = () => [...ext.tools.keys()];
	let notice;
	const ctx = {
		cwd, model: { provider: "test", id: "base" }, isIdle: () => true,
		scopedModels: [],
		ui: { notify: message => { notice = message; } },
	};
	const emit = async (name, event) => {
		if (name === "model_select") ctx.model = event.model;
		let result;
		for (const handler of ext.handlers.get(name)) result = await handler(event, ctx) ?? result;
		return result;
	};
	loaded.runtime.setModel = async model => { await emit("model_select", { model }); return true; };
	await writeFile(join(cwd, "coding-harness.json"), '{"models":{"test/alt":"hashline"}}');
	await emit("session_start", {});
	return {
		tool, emit, cwd, ctx,
		async command(args) {
			await ext.commands.get("harness").handler(args, ctx);
			return notice;
		},
		run: (name, args) => tool(name).execute("test", args, undefined, undefined, ctx),
	};
}

const copilot = { provider: "github-copilot", id: "gpt-6.3-astra" };
const boundary = { entries: [{ type: "custom", customType: "other" }], outcome: "completed", continue: false };

async function execute(emit, toolName, args, isError = false, text = "") {
	const event = { toolCallId: "id", toolName, args, isError, result: { content: [{ type: "text", text }] } };
	await emit("tool_execution_start", event);
	await emit("tool_execution_end", event);
}

test("one verification continuation, respects other entries, aborts and user opt-outs", async t => {
	const { emit, cwd } = await setup(t);
	await writeFile(join(cwd, "package.json"), JSON.stringify({ scripts: { test: "never run this" } }));
	await emit("model_select", { model: copilot });
	await emit("before_agent_start", { messageType: "user", prompt: "implement" });
	const settle = (extra = {}) => emit("agent_before_settle", { ...boundary, ...extra });
	await execute(emit, "edit", { path: "a" }, true);
	assert.equal(await settle(), undefined);
	await execute(emit, "write", { path: "a" });
	await execute(emit, "bash", { command: "npm test" }, true);
	await execute(emit, "bash", { command: "npm run lint" });
	assert.equal(await settle({ outcome: "aborted" }), undefined);
	assert.equal(await settle({ continue: true }), undefined);
	const result = await settle();
	assert.equal(result.continue, true);
	assert.deepEqual(result.entries[0], boundary.entries[0]);
	assert.match(result.entries[1].content, /scripts: test/);
	assert.doesNotMatch(result.entries[1].content, /never run/);
	assert.equal(await settle(), undefined);
	await emit("agent_settled", { aborted: false });
	await emit("before_agent_start", { messageType: "user", prompt: "skip tests" });
	await execute(emit, "edit", { path: "a" });
	assert.equal(await settle(), undefined);
});

test("checks must start after the latest mutation", async t => {
	const { emit } = await setup(t);
	await emit("model_select", { model: copilot });
	await execute(emit, "edit", { path: "a" });
	await execute(emit, "bash", { command: "cd app && pnpm run test" });
	assert.equal(await emit("agent_before_settle", boundary), undefined);
	const check = { toolCallId: "race", toolName: "bash", args: { command: "npm test" } };
	await emit("tool_execution_start", check);
	await execute(emit, "edit", { path: "b" });
	await emit("tool_execution_end", { ...check, isError: false });
	await execute(emit, "bash", { command: "echo npm test" });
	assert.ok((await emit("agent_before_settle", boundary)).continue);
});

test("profile rules and codemode routing leave unavailable tools alone", async t => {
	const { emit, command, tool, cwd } = await setup(t);
	await writeFile(join(cwd, "coding-harness.json"), JSON.stringify({ profiles: {
		"github-copilot/astra": { mask: false, verify: false },
		"github-copilot/gpt-6.3-astra": { verify: true, mode: "invalid" },
	} }));
	await emit("session_start", {});
	await emit("model_select", { model: copilot });
	assert.match(await command(""), /verify on, mask off, tools on/);
	const prepare = tool("read").prepareLoadout;
	const callable = ["read", "web_search", "edit", "symbol_search"].map(name => ({ name }));
	const declared = [...callable, { name: "codemode" }, { name: "fetch_content" }];
	assert.deepEqual(prepare({ declared, callable }).hiddenDeclarations, ["web_search"]);
	assert.equal(prepare({ declared: callable, callable }), undefined);
	await command("tools off");
	assert.equal(prepare({ declared, callable }), undefined);
	await emit("model_select", { model: { provider: "cursor", id: "gpt-6.3-astra@272k" } });
	assert.match(await command(""), /verify off, mask off, tools off/);
	await emit("model_select", { model: copilot });
	assert.match(await command(""), /verify on, mask off, tools off/);
});

test("masking freezes batches, preserves errors, recent outputs, images and raw history", async t => {
	const { emit, ctx } = await setup(t);
	await emit("model_select", { model: copilot });
	let percent = 69;
	ctx.getContextUsage = () => ({ percent });
	const output = i => ({ role: "toolResult", toolName: "read", toolCallId: String(i), isError: false,
		content: [{ type: "text", text: "x".repeat(4000) }] });
	const messages = [{ role: "system" }, { role: "user" }, output(0), { ...output(1), isError: true },
		{ ...output(2), content: [{ type: "image" }] }, { ...output(3), toolName: "edit" },
		...Array.from({ length: 12 }, (_, i) => output(i + 4))];
	const project = () => emit("context_with_system", { messages });
	assert.equal(await project(), undefined);
	percent = 70;
	const result = (await project()).messages;
	assert.match(result[2].content[0].text, /omitted/);
	assert.equal(messages[2].content[0].text.length, 4000);
	for (const i of [0, 1, 3, 4, 5, 6]) assert.deepEqual(result[i], messages[i]);
	messages.push(output(16));
	percent = 65;
	assert.deepEqual((await project()).messages.slice(0, -1), result);
	percent = 80;
	assert.match((await project()).messages[6].content[0].text, /omitted/);
	await emit("session_compact", { compactionEntry: {} });
	percent = 20;
	assert.equal(await project(), undefined);
});

test("metrics persist across sessions without paths, commands or source", async t => {
	const { emit, command, cwd } = await setup(t);
	await emit("model_select", { model: copilot });
	await emit("before_agent_start", { messageType: "user", prompt: "private prompt" });
	await execute(emit, "read", { path: "private.ts" }, false, "[Outline only; ...]");
	await execute(emit, "read", { path: "private.ts", offset: 1 });
	await execute(emit, "read", { path: "private.ts", offset: 1 });
	await execute(emit, "write", { path: "private.ts" });
	await execute(emit, "bash", { command: "node --test private.test.js" });
	await emit("message_end", { message: { role: "assistant", usage: { input: 12, output: 5, cacheRead: 300, cacheWrite: 42 } } });
	await emit("message_end", { message: { role: "toolResult", toolName: "read", content: [{ type: "text", text: "private!" }] } });
	await emit("session_compact", { compactionEntry: { usage: { totalTokens: 1000 } } });
	await emit("agent_settled", { aborted: false });
	const report = await command("stats");
	assert.match(report, /1 identical requests, 1\/1 outlines revisited/);
	assert.match(report, /300\/42 read\/write, 1 compactions \(1000 tokens\)/);
	assert.match(report, /1\/1 changed runs/);
	assert.match(report, /read=2/);
	assert.doesNotMatch(await readFile(join(cwd, "coding-harness-stats.jsonl"), "utf8"), /private|node --test/);
	await emit("session_start", {});
	assert.match(await command("stats"), /No measurements/);
	assert.equal(await command("stats all"), report);
});

test("nested factories expose callback signatures and recoverable leaf ranges", async t => {
	const { cwd, run } = await setup(t);
	const body = "    work();\n".repeat(50);
	const source = `function extension(pi) {\n  function helper() {\n${body}  }\n  pi.on("event", () => {\n${body}  });\n}\n`;
	await writeFile(join(cwd, "nested.ts"), source);
	const outline = (await run("read", { path: "nested.ts" })).content[0].text;
	assert.match(outline, /function helper\(\) \{\n… read offset=3 limit=50/);
	assert.match(outline, /pi\.on\("event".*\n… read offset=55 limit=50/);
	const range = await run("read", { path: "nested.ts", offset: 55, limit: 50 });
	assert.equal(range.content[0].text.split("\n").slice(0, 50).join("\n"), body.trimEnd());
	assert.match(range.content[0].text, /offset=105/);
});

test("preferred picker respects scope, numeric releases, provider order and cancellation", async t => {
	const { ctx, command } = await setup(t);
	ctx.scopedModels = [
		"claude-ai-gw/claude-opus-5-5", "claude-ai-gw/claude-sonnet-5-5", "claude-ai-gw/claude-sonnet-4-6",
		"cursor/gpt-6.3-astra@272k", "github-copilot/gpt-6-luna", "github-copilot/gpt-6.3-astra",
		"github-copilot/gpt-6.10-astra", "litellm-vertex/claude-opus-5-6", "cursor/gpt-6.2-luna",
	].map(name => {
		const [provider, id] = name.split("/");
		return { model: { provider, id } };
	});
	ctx.ui.select = (_, choices) => {
		assert.deepEqual(choices, [
			"github-copilot/gpt-6.10-astra", "github-copilot/gpt-6-luna",
			"cursor/gpt-6.3-astra@272k", "cursor/gpt-6.2-luna",
			"claude-ai-gw/claude-sonnet-5-5", "claude-ai-gw/claude-opus-5-5",
		]);
		return choices[0];
	};
	await command("models");
	assert.equal(ctx.model.id, "gpt-6.10-astra");
	ctx.ui.select = () => undefined;
	await command("models");
	assert.equal(ctx.model.id, "gpt-6.10-astra");
});

test("compact native schemas and model-local overrides survive provider switches", async t => {
	const { emit, tool, command, cwd, run } = await setup(t);
	const select = (provider, id) => emit("model_select", { model: { provider, id } });
	const size = () => JSON.stringify(tool("edit").parameters).length;
	const baseline = size();
	await select("github-copilot", "gpt-6-luna");
	assert.ok(size() < baseline);
	await writeFile(join(cwd, "x"), "before");
	await run("edit", { path: "x", edits: [{ oldText: "before", newText: "after" }] });
	assert.equal(await readFile(join(cwd, "x"), "utf8"), "after");
	await command("edit hashline");
	await select("claude-ai-gw", "claude-opus-5-5");
	assert.ok(tool("edit").parameters.properties.edits.items.properties.oldText);
	assert.ok(size() < baseline);
	await select("cursor", "gpt-6.3-astra@272k");
	assert.equal(size(), baseline);
	await select("github-copilot", "gpt-6-luna");
	assert.ok(tool("edit").parameters.properties.snapshot);
	await command("edit auto");
	assert.ok(size() < baseline);
});

test("exact rules win over family rules and new versions follow the family", async t => {
	const { emit, tool, cwd } = await setup(t);
	await writeFile(join(cwd, "coding-harness.json"), JSON.stringify({
		models: { "github-copilot/astra": "hashline", "github-copilot/gpt-6.3-astra": "native" },
	}));
	await emit("session_start", {});
	await emit("model_select", { model: { provider: "github-copilot", id: "gpt-6.3-astra" } });
	assert.ok(!tool("edit").parameters.properties.snapshot);
	await emit("model_select", { model: { provider: "github-copilot", id: "gpt-6.4-astra" } });
	assert.ok(tool("edit").parameters.properties.snapshot);
	await emit("model_select", { model: { provider: "cursor", id: "gpt-6.4-astra@272k" } });
	assert.ok(!tool("edit").parameters.properties.snapshot);
});

test("native fallback, model rules, manual override and telemetry", async t => {
	const { tool, emit, command, run, cwd } = await setup(t);
	assert.ok(tool("edit").parameters.properties.edits.items.properties.oldText);
	assert.ok(tool("read").promptGuidelines.length);
	await writeFile(join(cwd, "x"), "one");
	await run("edit", { path: "x", edits: [{ oldText: "one", newText: "two" }] });
	assert.equal(await readFile(join(cwd, "x"), "utf8"), "two");
	await emit("model_select", { model: { provider: "test", id: "alt" } });
	assert.ok(tool("edit").parameters.properties.snapshot);
	await command("edit native");
	await emit("model_select", { model: { provider: "test", id: "alt" } });
	assert.ok(!tool("edit").parameters.properties.snapshot);
	for (const isError of [true, false]) {
		const event = { toolCallId: "x", toolName: "edit", args: { path: "x" }, isError };
		await emit("tool_execution_start", event);
		await emit("tool_execution_end", event);
	}
	assert.match(await command("stats"), /2 edits, 1 failed, 1 retries, 1 recovered/);
	assert.match(await command("reset"), /native.*structure off/);
});

test("outline hides bodies only; explicit range returns source", async t => {
	const { run, cwd, command } = await setup(t);
	const path = "source.ts";
	const source = `function sum() {\n${"  increment();\n".repeat(105)}  return total;\n}\n`;
	await writeFile(join(cwd, path), source);
	const result = await run("read", { path });
	const summary = result.content[0].text;
	assert.equal(result.structuredContent, source);
	assert.match(summary, /function sum\(\) \{\n… read offset=2 limit=106/);
	assert.equal((await run("read", { path, offset: 1 })).content[0].text, source);
	await command("structure off");
	assert.equal((await run("read", { path })).content[0].text, source);
});

test("read and grep agree; reject unseen, overlapping, cross-file and stale edits", async t => {
	const { cwd, command, run } = await setup(t);
	await command("edit hashline");
	const path = "a.txt";
	const original = "same\nmiddle\nsame\n";
	for (const name of [path, "b.txt"]) await writeFile(join(cwd, name), original);
	const read = await run("read", { path, offset: 3, limit: 1 });
	const snapshot = read.content[0].text.match(/#(\w+)/)[1];
	const change = { start: 3, end: 3, lines: ["new"] };
	const edit = (edits, name = path) => run("edit", { path: name, snapshot, edits });
	await assert.rejects(edit([{ ...change, start: 1 }]), /Unseen/);
	await assert.rejects(edit([change, change]), /overlapping/);
	await assert.rejects(edit([change], "b.txt"), /stale/);
	assert.equal(await readFile(join(cwd, path), "utf8"), original);
	assert.ok((await run("grep", { path, pattern: "middle" })).content[0].text.includes(`#${snapshot}:2:`));
	await writeFile(join(cwd, path), ` ${original}`);
	await assert.rejects(edit([change]), /stale/);
	assert.equal(await readFile(join(cwd, path), "utf8"), ` ${original}`);
});

test("grep-only edits require a matching observed row; preserves missing final newline", async t => {
	const { cwd, command, run } = await setup(t);
	await command("edit hashline");
	const path = "file.ts";
	await writeFile(join(cwd, path), "const a = 1;\nconst b = 2;");
	const match = (await run("grep", { pattern: "const b" })).content[0].text;
	const snapshot = match.match(/file\.ts#(\w+):2:/)[1];
	const edits = [{ start: 2, end: 2, lines: ["const b = 3;"] }];
	await assert.rejects(run("edit", { path, snapshot: "invalid", edits }), /stale/);
	await run("edit", { path, snapshot, edits });
	assert.equal(await readFile(join(cwd, path), "utf8"), "const a = 1;\nconst b = 3;");
	await assert.rejects(run("edit", { path, snapshot, edits }), /stale/);
});

test("unsupported source and syntax errors fall back without fabricating anchors", async t => {
	const { cwd, command, run } = await setup(t);
	const path = "broken.ts";
	const source = `function broken() {\n${"  x();\n".repeat(105)}}\nconst = ;\n`;
	await writeFile(join(cwd, path), source);
	assert.equal((await run("read", { path })).content[0].text, source);
	await command("edit hashline");
	await writeFile(join(cwd, path), "one\r\ntwo\n");
	assert.match((await run("read", { path })).content[0].text, /No anchor/);
});

test("batch insert/delete/replace, BOM and CRLF; competing snapshots cannot both win", async t => {
	const { cwd, command, run } = await setup(t);
	await command("edit hashline");
	const path = "dup.txt";
	await writeFile(join(cwd, path), "\uFEFFsame\r\nother\r\nsame\r\n");
	const snapshot = (await run("read", { path })).content[0].text.match(/#(\w+)/)[1];
	const edit = () => run("edit", { path, snapshot, edits: [
		{ start: 3, end: 3, lines: ["last"] },
		{ start: 1, end: 0, lines: ["first"] },
		{ start: 2, end: 2, lines: [] },
	] });
	const results = await Promise.allSettled([edit(), edit()]);
	assert.equal(results.filter(r => r.status === "fulfilled").length, 1);
	assert.ok(results.find(r => r.status === "fulfilled").value.details.patch);
	assert.equal(await readFile(join(cwd, path), "utf8"), "\uFEFFfirst\r\nsame\r\nlast\r\n");
});
