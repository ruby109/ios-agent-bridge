// WKWebView test over real MCP stdio (app freshly launched with the -web argument): node test/web.mjs
import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";

const c = new Client({ name: "web", version: "0" });
await c.connect(new StdioClientTransport({ command: "node", args: [fileURLToPath(new URL("../dist/index.js", import.meta.url))], env: process.env }));
const call = async (name, args = {}) => {
  const started = Date.now();
  const r = await c.callTool({ name, arguments: args });
  const text = r.content[0].text;
  console.log(`\n### ${name} ${JSON.stringify(args)}${r.isError ? "  [isError]" : ""} ${Date.now() - started} ms\n${text}`);
  return text;
};
const act = (label, action = "tap", value) => call("ios_act", { label, action, value });

let s = await call("ios_snapshot");
for (const want of ['header "Sign in"', "Use your work account.", "i0116 textField", 'next button "Next" (disabled)',
  "Can’t access your account?", "Sign-in options", 'in_frame button "Privacy"', "Inside a frame"]) assert.ok(s.includes(want), want);
for (const no of ["Hidden text", "Footer far below", "SECRET_STATE"]) assert.ok(!s.includes(no), no);

assert.match(await act("Sign-in options"), /Options opened/);
await call("ios_act", { targetId: "i0116", action: "setText", value: "nobody" });
assert.match(await act("Next"), /form not submitted, "Email/); // browser validation
await call("ios_act", { targetId: "i0116", action: "setText", value: "a@b" });
assert.match(await act("Next"), /Enter a valid email address/); // the page's own validation
s = await call("ios_act", { steps: [{ targetId: "i0116", action: "setText", value: "t@e.com" }, { label: "Next", action: "tap" }] });
for (const want of ["Enter password", 'pw textField "Password"', 'kmsi switch "Keep me signed in" ="off"', "items=Japan|United States"])
  assert.ok(s.includes(want), want);

assert.match(await act("Why?"), /Because\./); // page JS is blocked while its alert is up
assert.match(await act("OK"), /Enter password/);
s = await call("ios_act", { steps: [{ targetId: "pw", action: "setText", value: "secret" }, { targetId: "kmsi", action: "toggle" },
  { targetId: "region", action: "select", value: "United States" }] });
assert.ok(s.includes("[redacted]") && !s.includes("secret"));
assert.match(s, /kmsi switch .*"on"/);
s = await call("ios_act", { targetId: "pw", action: "submit" });
assert.match(s, /"email":"t@e.com"/);
await c.close();
console.log("\nweb test passed");
