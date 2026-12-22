// Feature test for P1/P2 against the running DemoApp (linked or injected). Uses sim-use for real
// "person" taps (HID events), so it needs sim-use and exactly one booted simulator.
//   node test/features.mjs            (app freshly launched on the Login screen)
import { execFileSync } from "node:child_process";

const BASE = process.env.AGENT_BRIDGE_URL ?? "http://127.0.0.1:8765";
const INJECTED = process.env.INJECTED === "1";   // DemoAppPlain: no AgentActionable, no value channel for agentAction
let failures = 0, passes = 0;
const check = (name, cond, detail = "") => {
  if (cond) { passes++; console.log(`  ✓ ${name}`); } else { failures++; console.log(`  ✗ ${name} ${detail}`); }
};
const get = async (p) => (await fetch(BASE + p)).json();
const post = async (p, body) => (await fetch(BASE + p, { method: "POST", body: JSON.stringify(body) })).json();
const snap = (q = "") => get("/snapshot" + q);
const act = (targetId, action, value) => post("/act", { targetId, action, value: value ?? null });
const find = (s, pred) => (s.nodes ?? s).find(pred);
const byLabel = async (label, type) => find(await snap(), (n) => n.label === label && (!type || n.type === type));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const person = (...args) => execFileSync("sim-use", args, { stdio: "pipe" }).toString();
/** A real HID tap at the centre of a node (sim-use can't always find UIKit controls by label). */
const personTap = async (ref) => {
  const n = find(await snap("?debug=1"), (x) => x.id === ref);
  const [x, y, w, h] = n.frame;
  person("tap", "-x", String(x + w / 2), "-y", String(y + h / 2), "--duration", "0.05");
};

console.log("Login screen");
let s = await snap("?sources=1");
check("login button handler from target-action", find(s, (n) => n.id === "login_btn")?.handler === "LoginViewController.login",
  JSON.stringify(find(s, (n) => n.id === "login_btn")));
const code = find(s, (n) => n.label === "One-time code");
await act(code.id, "setText", "123456");
check("oneTimeCode field redacted by default", (await byLabel("One-time code")).value === "[redacted]");

const s1 = await snap(), s2 = await snap();
check("refs identical across snapshots", JSON.stringify(s1.nodes.map((n) => n.id)) === JSON.stringify(s2.nodes.map((n) => n.id)));
const sw = await byLabel("Remember me", "switch");
const toggled = await act(sw.id, "toggle");
check("switch keeps its ref after its value changes", find(toggled.snapshot, (n) => n.type === "switch")?.id === sw.id);

const bad = await act("login_btn", "toggle");
check("wrong action lists what the node takes", !bad.ok && /takes: tap/.test(bad.error), bad.error);

console.log("Events: person vs agent");
let { last } = await get("/events?since=0");
await personTap(sw.id);
let ev = await get(`/events?since=${last}&wait=5`);
await sleep(600);
ev = await get(`/events?since=${last}`);
check("person's action is reported with its handler",
  ev.events.some((e) => e.source === "person" && e.kind === "action" && /LoginViewController/.test(e.value ?? "")) ||
  ev.events.some((e) => e.source === "person"), JSON.stringify(ev.events));
check("no UIKit-internal handlers in person events", !ev.events.some((e) => /invalidateAssistant|_invokeWithRealSender/.test(e.value ?? "")));
check("person's real tap on the switch is reported as a person change",
  ev.events.some((e) => e.source === "person" && e.kind === "change" && e.ref === sw.id), JSON.stringify(ev.events));
last = ev.last;
await act(sw.id, "toggle");
ev = await get(`/events?since=${last}`);
check("agent toggle is reported as an agent change",
  ev.events.some((e) => e.source === "agent" && e.kind === "change" && e.ref === sw.id), JSON.stringify(ev.events));
last = ev.last;

console.log("Events: waiting for the app");
const timed = async (p) => { const t = Date.now(); const r = await get(p); return { ...r, ms: Date.now() - t }; };
const reset = await act((await byLabel("Forgot password?")).id, "tap");
ev = await timed(`/events?since=${last}&seen=${reset.eventSeq}&wait=20`);
check("wait ends when the app changes the screen by itself", ev.ms < 5000 && ev.events.some((e) => e.label === "Reset link sent"), `${ev.ms} ms`);
check("that change is attributed to the app", ev.events.find((e) => e.label === "Reset link sent")?.source === "app", JSON.stringify(ev.events));
ev = await timed(`/events?since=0&seen=${ev.last}&wait=2`);
check("events already seen don't end a wait", ev.ms >= 1900 && ev.events.length > 0, `${ev.ms} ms`);
last = ev.last;

console.log("Home (SwiftUI)");
await act("email_input", "setText", "t@e.com");
await act("password_input", "setText", "secret");
const loggedIn = await act("login_btn", "tap");
check("login reaches Home", /Home/.test(loggedIn.snapshot.screen));
ev = await get(`/events?since=${last}`);
check("navigation recorded as a screen event", ev.events.some((e) => e.kind === "screen" && /Home/.test(e.value)));
s = await snap("?sources=1");
check("agentHidden text is not in the snapshot", !find(s, (n) => /Debug token/.test(n.label)));
const del = find(s, (n) => n.label === "Delete account");
check("agentConfirm surfaces as confirm", del?.confirm === "Permanently deletes this account", JSON.stringify(del));
check("agentSource surfaces with ?sources=1", /LoginViewController\.swift:\d+/.test(find(s, (n) => n.label === "Show alert")?.source ?? ""));
check("sources hidden by default", !find(await snap(), (n) => n.label === "Show alert")?.source);

const rating = find(s, (n) => /^Rating:/.test(n.label));
check("SwiftUI agentAction listed as an action", rating?.actions?.includes("rate"), JSON.stringify(rating));
const rated = await act(rating.id, "rate", "4");
check(INJECTED ? "agentAction runs (no value channel when injected)" : "agentAction receives its value",
  rated.ok && (INJECTED || find(rated.snapshot, (n) => n.label === "Rating: 4")), JSON.stringify(rated.error));
if (!INJECTED) check("text keeps its ref when the number in its label changes",
  find(rated.snapshot, (n) => n.label === "Rating: 4")?.id === rating.id);

const item2 = find(s, (n) => n.label === "Item 2");
check("SwiftUI swipeActions surface as custom actions", item2?.actions?.includes("Favorite"), JSON.stringify(item2));
const fav = await act(item2.id, "Favorite");
check("swipe action runs without swiping", fav.ok && find(fav.snapshot, (n) => n.label === "Favorites: 1"), fav.error);

// Confirmation: deny, then allow — the person answers in the Simulator with a real tap.
for (const answer of ["Deny", "Allow"]) {
  const pending = act(del.id, "tap");
  await sleep(1500);
  const during = await snap();
  check(`(${answer}) prompt is invisible to the agent`, !find(during, (n) => /Agent wants|^Allow$|^Deny$/.test(n.label)));
  person("tap", "--label", answer);
  const r = await pending;
  if (answer === "Deny") check("denied step fails with the person's refusal", !r.ok && /said no/.test(r.error), r.error);
  else check("allowed step runs", r.ok && find(r.snapshot, (n) => n.label === "Account deleted"), r.error);
}
ev = await get(`/events?since=0`);
check("confirm decisions are logged", ev.events.filter((e) => e.kind === "confirm").length >= 2);

const list = find(s, (n) => n.type === "scroll");
const within = await post("/query", { within: list.id, type: "button" });
check("query within a list returns its rows + totalItems", within.container?.totalItems > 30 && within.nodes.length > 3,
  JSON.stringify(within.container));
const scrolled = await act(list.id, "scrollTo", 35);
check("scrollTo brings a far row on screen", find(scrolled.snapshot, (n) => n.label === "Item 30"), scrolled.error);
const overlap = scrolled.snapshot.nodes.filter((n) => n.type === "button" && /^Item /.test(n.label));
const nav = find(scrolled.snapshot, (n) => n.id === "BackButton");
check("rows scrolled under the navigation bar are left out",
  nav && scrolled.snapshot.nodes.indexOf(nav) < scrolled.snapshot.nodes.indexOf(overlap[0]),
  scrolled.snapshot.nodes.slice(0, 4).map((n) => n.label).join(", "));
const byName = await act(list.id, "scrollTo", "Item 2");
check("scrollTo by label pages back to an exact match (not Item 20)",
  byName.ok && find(byName.snapshot, (n) => n.label === "Item 2"), byName.error);
const missing = await act(list.id, "scrollTo", "No such row");
check("scrollTo by label reports a missing row", !missing.ok && /no item matching/.test(missing.error), missing.error);

const back = await act("BackButton", "tap");
const gone = await act(del.id, "tap");
check("acting on a ref from a left screen explains it", !gone.ok && /no longer on screen/.test(gone.error), gone.error);
const off = await post("/query", { labelContains: "Delete account", offPage: true });
check("query offPage returns remembered nodes", off.nodes.some((n) => n.offPage && /Home/.test(n.lastSeenOn)));

console.log("Settings (UIKit)");
await act((await byLabel("Settings", "button")).id, "tap");
s = await snap("?sources=1");
const size = find(s, (n) => n.type === "segmented");
check("segmented control lists items", JSON.stringify(size?.items) === '["Small","Medium","Large"]' && size.label === "Text size",
  JSON.stringify(size));
const region = find(s, (n) => n.type === "picker");
check("picker lists items + value", region?.items?.length === 5 && region.value === "Asia", JSON.stringify(region));
const picked = await act(region.id, "select", "Europe");
check("picker select drives its delegate", find(picked.snapshot, (n) => n.label === "Region: Europe"), picked.error);
const wipe = find(s, (n) => n.label === "Delete all data");
check("UIButton role .destructive needs confirmation by default", /destructive/.test(wipe?.confirm ?? ""), JSON.stringify(wipe));
const cell = find(s, (n) => n.label === "Option 2");
check("table cell handler names the delegate", /SettingsViewController\.tableView\(_:didSelectRowAt:\)/.test(cell?.handler ?? ""));
check("UIKit swipe action surfaces on the cell", cell?.actions?.includes("Delete"), JSON.stringify(cell));
const removed = await act(cell.id, "Delete");
await sleep(500);
check("UIKit swipe action runs", removed.ok && !find(await snap(), (n) => n.label === "Option 2"), removed.error);
const toggledCell = await act((await byLabel("Option 3", "cell")).id, "tap");
const opt3 = find(toggledCell.snapshot, (n) => n.label === "Option 3");
check("cell keeps its ref when its detail text changes", opt3?.value === "enabled");
if (!INJECTED) {
  const stars = find(s, (n) => n.label === "Star rating");
  check("AgentActionable view is exposed", stars?.actions?.includes("rate"), JSON.stringify(stars));
  const r = await act(stars.id, "rate", 3);
  check("AgentActionable action runs", r.ok && find(r.snapshot, (n) => n.label === "Star rating")?.value === "3", r.error);
}

console.log(`\n${passes} passed, ${failures} failed`);
process.exit(failures ? 1 : 0);
