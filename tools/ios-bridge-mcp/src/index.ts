#!/usr/bin/env node
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";

const BASE = process.env.AGENT_BRIDGE_URL ?? "http://127.0.0.1:8765";
/** "text" (default): compact lines + diffs after actions. "json": raw bridge JSON, exactly as the HTTP contract. */
const FORMAT = process.env.AGENT_BRIDGE_FORMAT === "json" ? "json" : "text";
const NOT_RUNNING = "未检测到运行中的 iOS Simulator AgentBridge，请确认 Debug App 已启动 " +
  `(no AgentBridge reachable at ${BASE}; is the Debug app running in the Simulator?)`;

type Node = { id: string; type: string; label: string; value?: string; isEnabled?: boolean; actions?: string[] };
type Snapshot = { screen: string; nodes: Node[]; exposed?: Record<string, unknown> };
type ActResult = { ok: boolean; error: string | null; snapshot: Snapshot };
type ToolResult = { content: { type: "text"; text: string }[]; isError?: boolean };

class BridgeDown extends Error {}

async function bridge<T>(path: string, body?: unknown): Promise<T> {
  let res: Response;
  try {
    res = await fetch(BASE + path, {
      method: body === undefined ? "GET" : "POST",
      headers: body === undefined ? undefined : { "Content-Type": "application/json" },
      body: body === undefined ? undefined : JSON.stringify(body),
      signal: AbortSignal.timeout(15_000),
    });
  } catch (err) {
    const code = (err as { cause?: { code?: string } }).cause?.code;
    if (code === "ECONNREFUSED" || code === "ECONNRESET" || code === "EHOSTUNREACH") throw new BridgeDown(NOT_RUNNING);
    throw new Error(`AgentBridge request failed: ${String(err)}`);
  }
  const text = await res.text();
  try { return JSON.parse(text) as T; } catch { throw new Error(`AgentBridge returned non-JSON (${res.status}): ${text.slice(0, 200)}`); }
}

// ---------- compact text rendering ----------

const DEFAULT_ACTIONS: Record<string, string> = {
  button: "tap", cell: "tap", link: "tap", textField: "setText,clear,tap", textView: "setText,clear",
  switch: "toggle", slider: "setValue", segmented: "select", scroll: "scrollDown,scrollUp",
};

function line(n: Node): string {
  let s = `${n.id} ${n.type}`;
  if (n.label) s += ` "${n.label}"`;
  if (n.value !== undefined && n.value !== "") s += ` =${JSON.stringify(n.value)}`;
  if (n.isEnabled === false) s += " (disabled)";
  const acts = (n.actions ?? []).join(",");
  if (acts && acts !== DEFAULT_ACTIONS[n.type]) s += ` [${acts}]`;
  return s;
}

function renderFull(s: Snapshot): string {
  const out = [`screen: ${s.screen}`, ...s.nodes.map(line)];
  if (s.exposed) out.push(`exposed: ${JSON.stringify(s.exposed)}`);
  return out.join("\n");
}

let last: Snapshot | undefined;

/** After an action: if still on the same screen, return only what changed (when that is shorter). */
function renderAfterAction(next: Snapshot): string {
  const prev = last;
  last = next;
  const full = renderFull(next);
  if (!prev || prev.screen !== next.screen) return full;
  const before = new Set(prev.nodes.map(line));
  const after = new Set(next.nodes.map(line));
  const added = next.nodes.map(line).filter((l) => !before.has(l));
  const removed = prev.nodes.map(line).filter((l) => !after.has(l));
  const parts = [`screen: ${next.screen} (unchanged screen; diff vs previous)`];
  if (added.length) parts.push("+ " + added.join("\n+ "));
  if (removed.length) parts.push("- " + removed.join("\n- "));
  if (!added.length && !removed.length) parts.push("(no visible change)");
  if (JSON.stringify(prev.exposed) !== JSON.stringify(next.exposed)) parts.push(`exposed: ${JSON.stringify(next.exposed)}`);
  const diff = parts.join("\n");
  return diff.length < full.length * 0.7 ? diff : full;
}

// ---------- tools ----------

async function run(fn: () => Promise<string | { text: string; isError: boolean }>): Promise<ToolResult> {
  try {
    const r = await fn();
    return typeof r === "string" ? { content: [{ type: "text", text: r }] } : { content: [{ type: "text", text: r.text }], isError: r.isError };
  }
  catch (err) { return { content: [{ type: "text", text: (err as Error).message }], isError: true }; }
}

const server = new McpServer({ name: "ios-bridge", version: "0.2.0" });

server.registerTool("ios_snapshot", {
  description: "Current iOS Simulator screen as one line per node: `id type \"label\" =value [actions]`. " +
    "Default actions by type: button/cell→tap, textField→setText,clear,tap, switch→toggle, scroll→scrollDown,scrollUp.",
  inputSchema: {},
}, () => run(async () => {
  const s = await bridge<Snapshot>("/snapshot");
  last = s;
  return FORMAT === "json" ? JSON.stringify(s) : renderFull(s);
}));

server.registerTool("ios_query", {
  description: "Filter nodes on the current screen (cheaper than ios_snapshot on long lists). All fields optional.",
  inputSchema: {
    id: z.string().optional().describe("exact node id"),
    labelContains: z.string().optional().describe("case-insensitive substring of label or value"),
    type: z.string().optional().describe("button|textField|switch|slider|segmented|cell|text|header|scroll|link|image"),
  },
}, (args) => run(async () => {
  const r = await bridge<{ nodes: Node[] }>("/query", args);
  return FORMAT === "json" ? JSON.stringify(r) : (r.nodes.map(line).join("\n") || "(no match)");
}));

const step = z.object({
  targetId: z.string().optional().describe("node id"),
  label: z.string().optional().describe("alternative to targetId: exact node label (falls back to substring)"),
  action: z.string().describe("tap|setText|clear|toggle|setValue|select|increment|decrement|scrollDown|scrollUp"),
  value: z.union([z.string(), z.number(), z.boolean()]).optional().describe("for setText / setValue / select"),
});
type Step = z.infer<typeof step>;

async function resolveTarget(s: Step): Promise<string> {
  if (s.targetId) return s.targetId;
  if (!s.label) throw new Error("each step needs targetId or label");
  const { nodes } = await bridge<{ nodes: Node[] }>("/query", { labelContains: s.label });
  const want = s.label.toLowerCase();
  const exact = nodes.filter((n) => n.label.toLowerCase() === want);
  const pick = (exact.length ? exact : nodes).find((n) => n.actions?.includes(s.action)) ?? (exact[0] ?? nodes[0]);
  if (!pick) throw new Error(`no node with label "${s.label}" on screen`);
  return pick.id;
}

server.registerTool("ios_act", {
  description: "Act on the UI and get the resulting screen (diff when the screen did not change). " +
    "Pass one action (targetId|label, action, value) or `steps` to run several in order; stops at the first failure. " +
    "Ids come from the latest snapshot/act result; `label` targets by visible text instead.",
  inputSchema: {
    ...step.shape,
    action: step.shape.action.optional(),
    steps: z.array(step).optional().describe("batch: executed sequentially"),
  },
}, (args) => run(async () => {
  const steps: Step[] = args.steps?.length ? args.steps : [{ ...args, action: args.action ?? "tap" }];
  let result: ActResult | undefined;
  const log: string[] = [];
  for (const [i, st] of steps.entries()) {
    let targetId: string;
    try { targetId = await resolveTarget(st); }
    catch (e) { log.push(`step ${i + 1} failed: ${(e as Error).message}`); break; }
    result = await bridge<ActResult>("/act", { targetId, action: st.action, value: st.value ?? null });
    if (!result.ok) { log.push(`step ${i + 1} (${st.action} ${targetId}) failed: ${result.error}`); break; }
  }
  if (!result) result = { ok: false, error: log.join("; "), snapshot: await bridge<Snapshot>("/snapshot") };
  if (FORMAT === "json") return JSON.stringify(log.length ? { ...result, ok: false, error: log.join("; ") } : result);
  const head = log.length ? `ERROR ${log.join("; ")}` : steps.length > 1 ? `ok (${steps.length} steps)` : "ok";
  return { text: `${head}\n${renderAfterAction(result.snapshot)}`, isError: log.length > 0 };
}));

await server.connect(new StdioServerTransport());
