import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { getAgentDir, type ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Snapshots } from "./hashline.ts";
import { performanceHooks, type Profile } from "./performance.ts";

export type Mode = "native" | "hashline";
type Model = { provider: string; id: string };

const preferred = [
	"github-copilot/astra", "github-copilot/luna", "cursor/astra", "cursor/luna",
	"claude-ai-gw/sonnet", "claude-ai-gw/opus",
];

function family({ provider, id }: Model) {
	const match = provider === "claude-ai-gw"
		? /^claude-(sonnet|opus)-\d+(?:[.-]\d+)*$/.exec(id)
		: /^gpt-\d+(?:[.-]\d+)*-(astra|luna)(?:@\d+k)?$/.exec(id);
	const name = `${provider}/${match?.[1]}`;
	return preferred.includes(name) ? name : undefined;
}

function latest<T extends Model>(available: readonly T[]) {
	const choices = new Map<string, T>();
	const version = (id: string) => id.split("@")[0].match(/\d+/g)?.join(".") ?? "";
	for (const candidate of available) {
		const key = family(candidate);
		if (!key) continue;
		const current = choices.get(key);
		if (!current || version(candidate.id).localeCompare(version(current.id), "en", { numeric: true }) > 0) {
			choices.set(key, candidate);
		}
	}
	return preferred.flatMap(key => choices.get(key) ?? []);
}

export function harness(pi: ExtensionAPI, register: (mode: Mode, compact: boolean) => void) {
	const state = { mode: "native" as Mode, structure: true, verify: false, mask: false, tools: false, snapshots: new Snapshots() };
	let model = "unknown";
	let compact = false;
	const overrides = new Map<string, Mode>();
	const rules = new Map<string, Mode>();
	const pending = new Map<string, string>();
	const failures = new Set<string>();
	const profiles = new Map<string, Partial<Profile>>();
	const switches = new Map<string, Partial<Profile>>();
	const features = ["structure", "verify", "mask", "tools"] as const;
	const { totals, report } = performanceHooks(pi, state, () =>
		`${model} ${state.mode} [${features.filter(f => state[f]).join(",")}]`);
	let structure = true;
	let current: Model | undefined;
	function select(selected?: Model) {
		current = selected;
		model = selected ? `${selected.provider}/${selected.id}` : "unknown";
		const profile = selected && family(selected);
		const enabled = !!profile && selected?.provider !== "cursor";
		const previousTools = state.tools;
		Object.assign(state, { structure, verify: enabled, mask: enabled, tools: enabled },
			profiles.get(profile ?? ""), profiles.get(model), switches.get(model));
		const mode = overrides.get(model) ?? rules.get(model) ?? (profile ? rules.get(profile) : undefined) ?? "native";
		const useCompact = !!profile && selected?.provider !== "cursor" && mode === "native";
		if (mode === state.mode && compact === useCompact && previousTools === state.tools) return;
		compact = useCompact;
		state.mode = mode;
		state.snapshots = new Snapshots();
		register(mode, compact);
	}
	pi.on("session_start", async (_, ctx) => {
		profiles.clear();
		switches.clear();
		failures.clear();
		pending.clear();
		rules.clear();
		overrides.clear();
		structure = true;
		state.snapshots = new Snapshots();
		try {
			const config = JSON.parse(await readFile(join(getAgentDir(), "coding-harness.json"), "utf8"));
			structure = config.structure !== false;
			for (const [key, value] of Object.entries(config.profiles ?? {})) {
				if (!value || typeof value !== "object") continue;
				const options: Partial<Profile> = {};
				for (const feature of features) {
					const flag = (value as Record<string, unknown>)[feature];
					if (typeof flag === "boolean") options[feature] = flag;
				}
				profiles.set(key, options);
			}
			for (const [key, mode] of Object.entries(config.models ?? {})) {
				if (mode === "native" || mode === "hashline") rules.set(key, mode);
				else ctx.ui.notify(`Ignoring invalid edit mode for ${key}`, "warning");
			}
		} catch (error) {
			if ((error as NodeJS.ErrnoException).code !== "ENOENT") ctx.ui.notify("Cannot load coding-harness.json", "warning");
		}
		select(ctx.model);
	});
	pi.on("model_select", event => select(event.model));
	pi.on("before_agent_start", () => { failures.clear(); });
	pi.on("tool_execution_start", event => {
		if (event.toolName === "edit" && typeof event.args?.path === "string") pending.set(event.toolCallId, event.args.path);
	});
	pi.on("tool_execution_end", event => {
		if (event.toolName === "read") totals().reads++;
		if (event.toolName !== "edit") return;
		const counts = totals();
		counts.edits++;
		counts.ms += event.durationMs ?? 0;
		if (event.isError) {
			counts.errors++;
			const message = event.result?.content?.[0]?.text;
			if (typeof message === "string" && message.includes("Unknown or stale snapshot")) counts.stale++;
		}
		const path = pending.get(event.toolCallId);
		pending.delete(event.toolCallId);
		if (!path) return;
		const key = `${model}:${state.mode}:${path}`;
		if (failures.has(key)) {
			counts.retries++;
			if (!event.isError) counts.recovered++;
		}
		if (event.isError) failures.add(key);
		else failures.delete(key);
	});
	const usage = "/harness [models | stats [all] | edit auto|native|hashline | structure|verify|mask|tools on|off | reset]";
	pi.registerCommand("harness", {
		description: usage,
		async handler(args, ctx) {
			const command = args.trim();
			if (command === "stats" || command === "stats all") {
				ctx.ui.notify(await report(command === "stats all"), "info");
				return;
			}
			if (command && !ctx.isIdle()) return ctx.ui.notify("Wait for Pi to finish before switching tools.", "warning");
			if (command === "models") {
				const available = ctx.scopedModels.length ? ctx.scopedModels.map(entry => entry.model) : ctx.modelRegistry.getAvailable();
				const choices = latest(available).map(m => [`${m.provider}/${m.id}`, m] as const);
				if (!choices.length) return ctx.ui.notify("No preferred models available in this session.", "warning");
				const picked = await ctx.ui.select("Latest available models", choices.map(([name]) => name));
				const target = choices.find(([name]) => name === picked)?.[1];
				if (target && !(await pi.setModel(target))) ctx.ui.notify(`Cannot select ${picked}`, "warning");
				return;
			}
			switch (command) {
				case "reset":
					overrides.set(model, "native");
					switches.set(model, { structure: false, verify: false, mask: false, tools: false });
					break;
				case "edit auto": overrides.delete(model); break;
				case "edit native": overrides.set(model, "native"); break;
				case "edit hashline": overrides.set(model, "hashline"); break;
				case "": break;
				default: {
					const feature = features.find(f => command === `${f} on` || command === `${f} off`);
					if (!feature) return ctx.ui.notify(usage, "warning");
					switches.set(model, { ...switches.get(model), [feature]: command.endsWith(" on") });
				}
			}
			select(current);
			const edit = pi.getAllTools().find(tool => tool.name === "edit");
			const schema = JSON.stringify(edit?.parameters ?? {});
			const active = pi.getActiveTools().includes("edit");
			const contract = schema.includes('"snapshot"') ? "hashline" : schema.includes('"oldText"') ? "native" : "unknown";
			const note = ctx.model?.provider === "cursor" ? "\nPi tools only; Cursor host tools are independent." : "";
			const flags = features.map(f => `${f} ${state[f] ? "on" : "off"}`).join(", ");
			ctx.ui.notify(`${model}: edit ${active ? contract : "inactive"} (${overrides.get(model) ?? "auto"}${compact ? ", compact" : ""}), ${flags}${note}\n${usage}`,
				active && contract !== state.mode ? "warning" : "info");
		},
	});
	return state;
}
