import { closeSync, existsSync, openSync, readdirSync, readFileSync, readSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";
import { StringDecoder } from "node:string_decoder";

export type ChildStatus = "pending" | "running" | "done" | "failed" | "stopped" | "paused";

export interface RawEntry {
	type: string;
	[key: string]: unknown;
}

export interface RawMessage {
	role: string;
	content?: unknown;
	stopReason?: string;
	errorMessage?: string;
	model?: string;
	usage?: { cost?: { total?: number } };
	toolCallId?: string;
	[key: string]: unknown;
}

export interface ChildSummary {
	/** Child session file; also the registry key. */
	sessionFile: string;
	runId: string;
	attempt: number;
	agent: string;
	task: string;
	cwd?: string;
	model?: string;
	status: ChildStatus;
	background: boolean;
	startedAt: number;
	updatedAt: number;
	endedAt?: number;
	toolCount: number;
	currentTool?: string;
	cost: number;
	error?: string;
	/** Async step index when the child belongs to a background run. */
	asyncIndex?: number;
}

/** Incrementally reads an append-only session JSONL file. */
export class SessionTail {
	readonly entries: RawEntry[] = [];
	header?: RawEntry;
	version = 0;
	mtimeMs = 0;
	private offset = 0;
	private rest = "";
	private decoder = new StringDecoder("utf8");

	constructor(readonly file: string) {}

	refresh(): boolean {
		let size: number;
		try {
			const stat = statSync(this.file);
			size = stat.size;
			this.mtimeMs = stat.mtimeMs;
		} catch {
			return false;
		}
		if (size < this.offset) this.reset();
		if (size === this.offset) return false;

		const length = size - this.offset;
		const buffer = Buffer.alloc(length);
		const fd = openSync(this.file, "r");
		try {
			readSync(fd, buffer, 0, length, this.offset);
		} finally {
			closeSync(fd);
		}
		this.offset = size;

		const lines = (this.rest + this.decoder.write(buffer)).split("\n");
		this.rest = lines.pop() ?? "";
		let added = false;
		for (const line of lines) {
			if (!line.trim()) continue;
			try {
				const entry = JSON.parse(line) as RawEntry;
				if (entry.type === "session") this.header = entry;
				else this.entries.push(entry);
				added = true;
			} catch {
				// A torn or foreign line; the next complete entry still parses.
			}
		}
		if (added) this.version++;
		return added;
	}

	private reset(): void {
		this.entries.length = 0;
		this.header = undefined;
		this.offset = 0;
		this.rest = "";
		this.decoder = new StringDecoder("utf8");
		this.version++;
	}
}

interface LiveProgress {
	agent?: string;
	task?: string;
	status?: string;
	currentTool?: string;
	currentToolArgs?: string;
	toolCount?: number;
	model?: string;
	error?: string;
	runId?: string;
	final?: boolean;
	exitCode?: number;
	stopped?: boolean;
	detached?: boolean;
}

interface AsyncStep {
	runId: string;
	index: number;
	state: string;
	agent?: string;
	model?: string;
	error?: string;
	mtimeMs: number;
}

const SESSION_NAME = /^subagent-(.+)-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}-\d+$/;
const FRESH_MS = 90_000;

export function messageText(content: unknown): string {
	if (typeof content === "string") return content;
	if (!Array.isArray(content)) return "";
	return content
		.map((part) => (part && typeof part === "object" && (part as { type?: string }).type === "text" ? String((part as { text?: unknown }).text ?? "") : ""))
		.filter(Boolean)
		.join("\n");
}

export function firstLine(text: string): string {
	return text.replace(/^\s*Task:\s*/i, "").split("\n").map((line) => line.trim()).find(Boolean) ?? "";
}

function toolCalls(content: unknown): Array<{ id: string; name: string; arguments?: unknown }> {
	if (!Array.isArray(content)) return [];
	return content.filter((part): part is { type: string; id: string; name: string; arguments?: unknown } =>
		Boolean(part && typeof part === "object" && (part as { type?: string }).type === "toolCall"),
	);
}

function mapAsyncState(state: string | undefined): ChildStatus | undefined {
	switch (state) {
		case "running":
			return "running";
		case "queued":
		case "pending":
			return "pending";
		case "complete":
		case "completed":
			return "done";
		case "failed":
			return "failed";
		case "paused":
			return "paused";
		case "stopped":
		case "stopping":
			return "stopped";
		default:
			return undefined;
	}
}

function mapLiveState(live: LiveProgress): ChildStatus | undefined {
	if (live.final) {
		if (live.detached) return "running";
		if (live.stopped) return "stopped";
		return live.exitCode === 0 && !live.error ? "done" : "failed";
	}
	switch (live.status) {
		case "pending":
			return "pending";
		case "running":
		case "detached":
			return "running";
		case "completed":
			return "done";
		case "failed":
			return "failed";
		default:
			return undefined;
	}
}

function asyncRoots(): string[] {
	const configured = process.env.PI_SUBAGENTS_TEMP_ROOT?.trim();
	if (configured) return [join(configured, "async-subagent-runs")];
	const root = tmpdir();
	try {
		return readdirSync(root)
			.filter((name) => name.startsWith("pi-subagents-"))
			.map((name) => join(root, name, "async-subagent-runs"))
			.filter((dir) => existsSync(dir));
	} catch {
		return [];
	}
}

/**
 * Discovers the current session's child sessions and their state.
 *
 * Children are found the way pi-subagents lays them out on disk
 * (`<parent>/<runId>/run-<n>/session.jsonl`), plus any session file reported by
 * live foreground progress or a background run's status.json.
 */
export class ChildRegistry {
	private parentFile: string | undefined;
	private parentId: string | undefined;
	private readonly tails = new Map<string, SessionTail>();
	private readonly live = new Map<string, LiveProgress>();
	private readonly asyncSteps = new Map<string, AsyncStep>();
	private readonly asyncCache = new Map<string, number>();
	private readonly known = new Set<string>();
	private lastScan = 0;
	private lastAsyncScan = 0;

	setSession(parentFile: string | undefined, parentId: string | undefined): void {
		if (parentFile === this.parentFile && parentId === this.parentId) return;
		this.parentFile = parentFile;
		this.parentId = parentId;
		this.tails.clear();
		this.live.clear();
		this.asyncSteps.clear();
		this.asyncCache.clear();
		this.known.clear();
		this.lastScan = 0;
		this.lastAsyncScan = 0;
	}

	tail(sessionFile: string): SessionTail {
		let tail = this.tails.get(sessionFile);
		if (!tail) {
			tail = new SessionTail(sessionFile);
			this.tails.set(sessionFile, tail);
		}
		tail.refresh();
		return tail;
	}

	/** Records foreground progress carried by a `subagent` tool update or result. */
	recordToolDetails(details: unknown, final: boolean): boolean {
		if (!details || typeof details !== "object") return false;
		const record = details as { runId?: string; progress?: unknown[]; results?: unknown[]; asyncId?: string };
		let changed = false;
		const rows: Array<Record<string, unknown>> = [];
		for (const row of record.progress ?? []) if (row && typeof row === "object") rows.push(row as Record<string, unknown>);
		for (const row of record.results ?? []) {
			if (!row || typeof row !== "object") continue;
			const result = row as Record<string, unknown>;
			const progress = (result.progress ?? {}) as Record<string, unknown>;
			rows.push({ ...progress, ...result, sessionFile: result.sessionFile ?? progress.sessionFile, final });
		}
		for (const row of rows) {
			const sessionFile = typeof row.sessionFile === "string" ? row.sessionFile : undefined;
			if (!sessionFile) continue;
			const previous = this.live.get(sessionFile) ?? {};
			const next: LiveProgress = {
				...previous,
				agent: typeof row.agent === "string" ? row.agent : previous.agent,
				task: typeof row.task === "string" ? row.task : previous.task,
				status: typeof row.status === "string" ? row.status : previous.status,
				currentTool: typeof row.currentTool === "string" ? row.currentTool : row.final ? undefined : previous.currentTool,
				currentToolArgs: typeof row.currentToolArgs === "string" ? row.currentToolArgs : undefined,
				toolCount: typeof row.toolCount === "number" ? row.toolCount : previous.toolCount,
				model: typeof row.model === "string" ? row.model : previous.model,
				error: typeof row.error === "string" ? row.error : previous.error,
				runId: typeof row.runId === "string" ? row.runId : (record.runId ?? previous.runId),
			};
			if (row.final === true && !record.asyncId) {
				next.final = true;
				next.exitCode = typeof row.exitCode === "number" ? row.exitCode : undefined;
				next.stopped = row.stopped === true || row.interrupted === true;
				next.detached = row.detached === true;
			}
			this.live.set(sessionFile, next);
			this.known.add(sessionFile);
			changed = true;
		}
		return changed;
	}

	/** Marks live foreground children as no longer streaming, e.g. after the parent turn was aborted. */
	settleForeground(): void {
		for (const live of this.live.values()) {
			if (!live.final && live.status !== "detached") live.status = undefined;
		}
	}

	private scanDisk(): void {
		if (!this.parentFile) return;
		const root = join(dirname(this.parentFile), basename(this.parentFile, ".jsonl"));
		let runDirs: string[];
		try {
			runDirs = readdirSync(root, { withFileTypes: true })
				.filter((entry) => entry.isDirectory() && entry.name !== "forks")
				.map((entry) => entry.name);
		} catch {
			return;
		}
		for (const runDir of runDirs) {
			let attempts: string[];
			try {
				attempts = readdirSync(join(root, runDir)).filter((name) => /^run-\d+$/.test(name));
			} catch {
				continue;
			}
			for (const attempt of attempts) {
				const file = join(root, runDir, attempt, "session.jsonl");
				if (existsSync(file)) this.known.add(file);
			}
		}
	}

	private scanAsync(): void {
		const ids = new Set([this.parentFile, this.parentId].filter((value): value is string => Boolean(value)));
		if (ids.size === 0) return;
		const cutoff = Date.now() - 7 * 24 * 60 * 60 * 1000;
		for (const root of asyncRoots()) {
			let runs: string[];
			try {
				runs = readdirSync(root);
			} catch {
				continue;
			}
			for (const run of runs) {
				const statusFile = join(root, run, "status.json");
				let mtimeMs: number;
				try {
					mtimeMs = statSync(statusFile).mtimeMs;
				} catch {
					continue;
				}
				if (mtimeMs < cutoff) continue;
				if (this.asyncCache.get(statusFile) === mtimeMs) continue;
				let status: {
					runId?: string;
					sessionId?: string;
					state?: string;
					error?: string;
					steps?: Array<{ agent?: string; status?: string; sessionFile?: string; model?: string; error?: string }>;
				};
				try {
					status = JSON.parse(readFileSync(statusFile, "utf8"));
				} catch {
					continue;
				}
				const sessionMatch = typeof status.sessionId === "string" && ids.has(status.sessionId);
				this.asyncCache.set(statusFile, mtimeMs);
				if (!sessionMatch) continue;
				(status.steps ?? []).forEach((step, index) => {
					if (typeof step.sessionFile !== "string") return;
					const existing = this.asyncSteps.get(step.sessionFile);
					if (existing && existing.mtimeMs > mtimeMs && existing.runId !== (status.runId ?? run)) return;
					this.asyncSteps.set(step.sessionFile, {
						runId: status.runId ?? run,
						index,
						state: step.status ?? status.state ?? "",
						agent: step.agent,
						model: step.model,
						error: step.error ?? status.error,
						mtimeMs,
					});
					this.known.add(step.sessionFile);
				});
			}
		}
	}

	/** Rescans disk and background status; cheap enough to call on every UI tick. */
	refresh(force = false): void {
		const now = Date.now();
		if (force || now - this.lastScan > 2000) {
			this.lastScan = now;
			this.scanDisk();
		}
		if (force || now - this.lastAsyncScan > 1500) {
			this.lastAsyncScan = now;
			this.scanAsync();
		}
	}

	list(): ChildSummary[] {
		const children: ChildSummary[] = [];
		for (const file of this.known) {
			const summary = this.summarize(file);
			if (summary) children.push(summary);
		}
		return children.sort((a, b) => a.startedAt - b.startedAt || a.sessionFile.localeCompare(b.sessionFile));
	}

	summarize(sessionFile: string): ChildSummary | undefined {
		const tail = this.tail(sessionFile);
		const live = this.live.get(sessionFile);
		const asyncStep = this.asyncSteps.get(sessionFile);
		if (!tail.header && !live && !asyncStep) return undefined;

		const runDir = basename(dirname(dirname(sessionFile)));
		const attemptMatch = /^run-(\d+)$/.exec(basename(dirname(sessionFile)));
		let agent = asyncStep?.agent ?? live?.agent;
		let task = "";
		let model = asyncStep?.model ?? live?.model;
		let toolCount = 0;
		let cost = 0;
		let lastMessage: RawMessage | undefined;
		let lastTimestamp = 0;
		const openCalls = new Map<string, string>();

		for (const entry of tail.entries) {
			const timestamp = typeof entry.timestamp === "string" ? Date.parse(entry.timestamp) : NaN;
			if (Number.isFinite(timestamp)) lastTimestamp = timestamp;
			if (entry.type === "session_info" && !agent && typeof entry.name === "string") {
				agent = SESSION_NAME.exec(entry.name)?.[1];
			} else if (entry.type === "model_change" && typeof entry.modelId === "string") {
				model ??= entry.modelId;
			} else if (entry.type === "message") {
				const message = entry.message as RawMessage | undefined;
				if (!message || message.role === "system") continue;
				lastMessage = message;
				if (message.role === "user" && !task) task = firstLine(messageText(message.content));
				if (message.role === "assistant") {
					cost += message.usage?.cost?.total ?? 0;
					if (typeof message.model === "string") model = message.model;
					for (const call of toolCalls(message.content)) {
						toolCount++;
						openCalls.set(call.id, call.name);
					}
				}
				if (message.role === "toolResult" && message.toolCallId) openCalls.delete(message.toolCallId);
			}
		}

		if (!task && live?.task && !/^\[.*redacted\]$/i.test(live.task.trim())) task = firstLine(live.task);
		const startedAt = tail.header && typeof tail.header.timestamp === "string" ? Date.parse(tail.header.timestamp) : tail.mtimeMs || Date.now();
		let status = mapAsyncState(asyncStep?.state) ?? (live ? mapLiveState(live) : undefined);
		if (!status) {
			const fresh = Date.now() - tail.mtimeMs < FRESH_MS;
			if (!lastMessage) status = fresh ? "pending" : "stopped";
			else if (lastMessage.role === "assistant" && lastMessage.stopReason !== "toolUse") {
				status = lastMessage.stopReason === "error" ? "failed" : lastMessage.stopReason === "aborted" ? "stopped" : "done";
			} else status = fresh ? "running" : "stopped";
		}
		const terminal = status === "done" || status === "failed" || status === "stopped";
		const error =
			asyncStep?.error ?? live?.error ?? (lastMessage?.role === "assistant" && lastMessage.stopReason === "error" ? lastMessage.errorMessage : undefined);

		return {
			sessionFile,
			runId: asyncStep?.runId ?? live?.runId ?? runDir,
			attempt: attemptMatch ? Number(attemptMatch[1]) : 0,
			agent: agent || "subagent",
			task: task || "(no task)",
			cwd: typeof tail.header?.cwd === "string" ? tail.header.cwd : undefined,
			model,
			status,
			background: asyncStep !== undefined,
			startedAt: Number.isFinite(startedAt) ? startedAt : Date.now(),
			updatedAt: Math.max(lastTimestamp, tail.mtimeMs),
			endedAt: terminal ? Math.max(lastTimestamp, 0) || tail.mtimeMs : undefined,
			toolCount: Math.max(toolCount, live?.toolCount ?? 0),
			currentTool: terminal ? undefined : (live?.currentTool ?? [...openCalls.values()].at(-1)),
			cost,
			error: status === "failed" ? error : undefined,
			asyncIndex: asyncStep?.index,
		};
	}
}

export function isActive(child: ChildSummary): boolean {
	return child.status === "running" || child.status === "pending";
}

export function formatElapsed(ms: number): string {
	const seconds = Math.max(0, Math.round(ms / 1000));
	if (seconds < 60) return `${seconds}s`;
	const minutes = Math.floor(seconds / 60);
	if (minutes < 60) return `${minutes}m${String(seconds % 60).padStart(2, "0")}s`;
	return `${Math.floor(minutes / 60)}h${String(minutes % 60).padStart(2, "0")}m`;
}

export function childElapsed(child: ChildSummary): number {
	return (child.endedAt ?? Date.now()) - child.startedAt;
}

export function titleCase(value: string): string {
	return value
		.split(/[-_\s]+/)
		.filter(Boolean)
		.map((part) => part.charAt(0).toUpperCase() + part.slice(1))
		.join(" ");
}
