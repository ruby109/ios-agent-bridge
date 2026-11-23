// Render a bridge /snapshot JSON (stdin) the way ios-bridge-mcp v2 does (text format).
const DEFAULT_ACTIONS = { button: "tap", cell: "tap", link: "tap", textField: "setText,clear,tap", textView: "setText,clear",
  switch: "toggle", slider: "setValue", segmented: "select", scroll: "scrollDown,scrollUp" };
let raw = ""; for await (const c of process.stdin) raw += c;
const s = JSON.parse(raw);
const line = (n) => {
  let t = `${n.id} ${n.type}`;
  if (n.label) t += ` "${n.label}"`;
  if (n.value !== undefined && n.value !== "") t += ` =${JSON.stringify(n.value)}`;
  if (n.isEnabled === false) t += " (disabled)";
  const a = (n.actions ?? []).join(",");
  if (a && a !== DEFAULT_ACTIONS[n.type]) t += ` [${a}]`;
  return t;
};
const out = [`screen: ${s.screen}`, ...s.nodes.map(line)];
if (s.exposed) out.push(`exposed: ${JSON.stringify(s.exposed)}`);
console.log(out.join("\n"));
