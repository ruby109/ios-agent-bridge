// App tools: schema, argument checks, instance pinning, locks, foreground rule, browser refusal.
// Needs the linked DemoApp freshly launched on the Login screen, and its simulator's UDID:
//   SIM_UDID=<udid> node test/tools.mjs
// It backgrounds and relaunches the app, so run it last.
import { execFileSync } from "node:child_process";
import { request } from "node:http";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";

const BASE = process.env.AGENT_BRIDGE_URL ?? "http://127.0.0.1:8765";
const UDID = process.env.SIM_UDID;
if (!UDID) { console.error("set SIM_UDID"); process.exit(2); }
const BUNDLE = "dev.agentbridge.demo";
let failures = 0, passes = 0;
const check = (name, cond, detail = "") => {
  if (cond) { passes++; console.log(`  ✓ ${name}`); } else { failures++; console.log(`  ✗ ${name} ${detail}`); }
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const get = async (p) => (await fetch(BASE + p)).json();
const post = async (p, body) => {
  const res = await fetch(BASE + p, { method: "POST", body: JSON.stringify(body) });
  return { status: res.status, ...(await res.json()) };
};
const simctl = (...a) => execFileSync("xcrun", ["simctl", ...a], { stdio: "pipe" }).toString();
const waitForBridge = async (notInstance) => {
  for (let i = 0; i < 40; i++) {
    try { const h = await get("/health"); if (h.instanceId !== notInstance && h.foreground) return h; } catch {}
    await sleep(250);
  }
  throw new Error("bridge did not come back");
};
/** Raw HTTP so we can send any Host / Origin header (fetch forbids both). */
const raw = (path, headers) => new Promise((resolve, reject) => {
  const u = new URL(BASE + path);
  const req = request({ host: u.hostname, port: u.port, path, method: "GET", headers, setHost: !("Host" in headers) },
    (res) => { let b = ""; res.on("data", (d) => (b += d)); res.on("end", () => resolve({ status: res.statusCode, body: b })); });
  req.on("error", reject); req.end();
});

console.log("Listing");
const listing = await get("/tools");
const names = listing.tools.map((t) => t.name);
check("tools listed with instance and bundle", listing.instanceId && listing.bundleId === BUNDLE, JSON.stringify(listing).slice(0, 200));
check("three demo tools", ["get_debug_state", "set_debug_location", "set_api_mock"].every((n) => names.includes(n)), names.join());
const loc = listing.tools.find((t) => t.name === "set_debug_location");
check("schema: additionalProperties false, required enabled, latitude range",
  loc.inputSchema.additionalProperties === false && loc.inputSchema.required.includes("enabled") &&
  loc.inputSchema.properties.latitude.minimum === -90 && loc.inputSchema.properties.latitude.maximum === 90);
check("get_debug_state is read-only", listing.tools.find((t) => t.name === "get_debug_state").readOnly === true);
const health = await get("/health");
check("/health carries the same instance", health.instanceId === listing.instanceId);
const inst = listing.instanceId;
const call = (name, args, instanceId = inst) => post("/tools/call", { name, arguments: args, instanceId });

console.log("Argument checks");
let r = await call("set_debug_location", { enabled: true, latitude: 100, longitude: 0 });
check("out of range refused", r.status === 400 && r.code === "bad_arguments" && /latitude must be ≤ 90/.test(r.error), JSON.stringify(r));
r = await call("set_debug_location", { enabled: true, latitude: 35, longitude: 139, altitude: 3 });
check("unknown argument refused, lists what it takes", r.code === "bad_arguments" && /unknown argument 'altitude'.*takes: enabled, latitude, longitude/.test(r.error), r.error);
r = await call("set_debug_location", { latitude: 35 });
check("missing required refused", r.code === "bad_arguments" && /enabled is required/.test(r.error), r.error);
r = await call("set_debug_location", { enabled: "yes" });
check("wrong type refused", r.code === "bad_arguments" && /enabled must be true or false/.test(r.error), r.error);
r = await call("set_debug_location", { enabled: 1 });
check("number is not a boolean", r.code === "bad_arguments", r.error);
r = await call("set_api_mock", { endpoint: "login", response: "maybe" });
check("enum refused with choices", r.code === "bad_arguments" && /one of: live, success, failure/.test(r.error), r.error);
r = await call("set_debug_location", { enabled: true, latitude: 35 });
check("handler-level check (longitude needed when enabled)", r.ok === false && r.code === "failed" && /longitude is required/.test(r.error), JSON.stringify(r));
r = await call("nope", {});
check("unknown tool lists tools", r.status === 404 && /get_debug_state/.test(r.error), r.error);

console.log("Applying");
r = await call("set_debug_location", { enabled: true, latitude: 35.681, longitude: 139.767 });
check("location applied, returns state in effect", r.ok && r.result.enabled === true && r.result.latitude === 35.681, JSON.stringify(r));
r = await post("/tools/call", { name: "get_debug_state" });
check("read-only tool needs no instance id", r.ok && r.result.location.latitude === 35.681 && r.result.instance_id === inst, JSON.stringify(r));
r = await post("/tools/call", { name: "set_api_mock", arguments: { endpoint: "login", response: "failure" } });
check("write tool without instance id refused", r.status === 400 && /instanceId is required/.test(r.error), JSON.stringify(r));
r = await call("set_api_mock", { endpoint: "login", response: "failure" });
check("mock applied", r.ok && r.result.login === "failure", JSON.stringify(r));
const act = await post("/act", { targetId: "login_btn", action: "tap", value: null, instanceId: inst });
check("business flow on the UI sees the mock", act.snapshot.nodes.some((n) => n.label === "Server error (mocked)"),
  JSON.stringify(act.snapshot.nodes.map((n) => n.label)));
await call("set_api_mock", { endpoint: "login", response: "live" });
const ev = await get("/events?since=0");
check("tool calls are logged as agent events", ev.events.some((e) => e.source === "agent" && e.kind === "tool" && e.label === "set_api_mock"));

console.log("Browser refusal");
let h = await raw("/health", { Origin: "https://evil.example" });
check("Origin header → 403", h.status === 403 && /Origin/.test(h.body), JSON.stringify(h));
h = await raw("/health", { Host: "evil.example:8765" });
check("non-loopback Host → 403", h.status === 403 && /loopback/.test(h.body), JSON.stringify(h));
h = await raw("/health", { Host: "localhost:8765" });
check("localhost Host accepted", h.status === 200, JSON.stringify(h));

console.log("Lock while the debug menu is open");
let a = await post("/act", { targetId: "Debug", action: "tap", value: null });
if (!a.ok) {
  const d = (await get("/snapshot")).nodes.find((n) => n.label === "Debug");
  a = await post("/act", { targetId: d.id, action: "tap", value: null });
}
check("opened debug menu", a.snapshot?.screen?.includes("Debug"), a.snapshot?.screen);
r = await call("set_debug_location", { enabled: false });
check("write tool refused while menu is open", r.code === "locked" && /debug menu is open/.test(r.error), JSON.stringify(r));
r = await call("get_debug_state", {});
check("read-only tool still works while locked", r.ok, JSON.stringify(r));
const back = (await get("/snapshot")).nodes.find((n) => /back|Login/i.test(n.label) && n.type === "button");
await post("/act", { targetId: back.id, action: "tap", value: null });
await sleep(400);
r = await call("set_debug_location", { enabled: false });
check("lock released after leaving the menu", r.ok && r.result.enabled === false, JSON.stringify(r));

console.log("Foreground only");
simctl("launch", UDID, "com.apple.Preferences");
// iOS suspends a backgrounded app; the bridge closes its port first, so calls fail at once instead of hanging.
let refused = false;
for (let i = 0; i < 20 && !refused; i++) {
  await sleep(250);
  try { await fetch(BASE + "/health", { signal: AbortSignal.timeout(1000) }); }
  catch (e) { refused = e.cause?.code === "ECONNREFUSED"; }
}
check("port closed while the app is in the background (refused, not hanging)", refused);
simctl("launch", UDID, BUNDLE);
await waitForBridge(undefined);
r = await call("set_debug_location", { enabled: false });
check("port reopens in the foreground, same instance", r.ok, JSON.stringify(r));

console.log("Restart: stale instance");
simctl("terminate", UDID, BUNDLE);
simctl("launch", UDID, BUNDLE);
const fresh = await waitForBridge(inst);
check("new instance id after relaunch", fresh.instanceId !== inst);
r = await call("set_debug_location", { enabled: true, latitude: 1, longitude: 1 });
check("old instance id refused, names the new one", r.status === 409 && r.code === "stale_instance" && r.instanceId === fresh.instanceId, JSON.stringify(r));
check("…and nothing was applied", (await post("/tools/call", { name: "get_debug_state" })).result.location.enabled === false);
r = await post("/act", { targetId: "login_btn", action: "tap", value: null, instanceId: inst });
check("/act with an old instance id refused", r.code === "stale_instance", JSON.stringify(r));

console.log("MCP layer");
const client = new Client({ name: "tools-test", version: "0" });
await client.connect(new StdioClientTransport({ command: "node", args: ["dist/index.js"], env: { ...process.env } }));
const mcpTools = (await client.listTools()).tools;
const mloc = mcpTools.find((t) => t.name === "app_set_debug_location");
check("app tools registered as app_*", mloc && mcpTools.some((t) => t.name === "app_get_debug_state"), mcpTools.map((t) => t.name).join());
check("MCP schema keeps ranges and additionalProperties:false",
  mloc?.inputSchema.properties.latitude.maximum === 90 && mloc?.inputSchema.additionalProperties === false, JSON.stringify(mloc?.inputSchema));
check("read-only hint", mcpTools.find((t) => t.name === "app_get_debug_state")?.annotations?.readOnlyHint === true);
const text = (res) => res.content[0].text;
let m = await client.callTool({ name: "app_set_debug_location", arguments: { enabled: true, latitude: 35.681, longitude: 139.767 } });
check("app tool call via MCP", !m.isError && JSON.parse(text(m)).latitude === 35.681, text(m));
m = await client.callTool({ name: "app_set_debug_location", arguments: { enabled: true, latitude: 300, longitude: 0 } });
check("MCP rejects out-of-range", m.isError, text(m));
m = await client.callTool({ name: "ios_app_tools", arguments: {} });
check("ios_app_tools lists tools and instance", /instance /.test(text(m)) && /app_set_api_mock/.test(text(m)), text(m));

simctl("terminate", UDID, BUNDLE);
simctl("launch", UDID, BUNDLE);
const third = await waitForBridge(fresh.instanceId);
m = await client.callTool({ name: "app_set_debug_location", arguments: { enabled: false } });
check("MCP: call after restart is refused, not applied", m.isError && /Not applied: the app restarted/.test(text(m)), text(m));
m = await client.callTool({ name: "app_set_debug_location", arguments: { enabled: false } });
check("MCP: re-pinned to the new run, next call works", !m.isError, text(m));
check("MCP pinned the right instance", JSON.parse(text(await client.callTool({ name: "app_get_debug_state", arguments: {} }))).instance_id === third.instanceId);
await client.close();

console.log(`\n${passes} passed, ${failures} failed`);
process.exit(failures ? 1 : 0);
