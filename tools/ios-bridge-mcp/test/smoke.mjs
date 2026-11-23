// End-to-end smoke test over real MCP stdio (app must be on the Login screen): node test/smoke.mjs
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";

async function connect(env = {}) {
  const client = new Client({ name: "smoke", version: "0" });
  await client.connect(new StdioClientTransport({ command: "node", args: ["dist/index.js"], env: { ...process.env, ...env } }));
  return client;
}
const call = async (c, name, args = {}) => {
  const r = await c.callTool({ name, arguments: args });
  console.log(`\n### ${name} ${JSON.stringify(args)}${r.isError ? "  [isError]" : ""}\n${r.content[0].text}`);
  return r;
};

const c = await connect();
console.log("tools:", (await c.listTools()).tools.map((t) => t.name).join(", "));
await call(c, "ios_snapshot");
await call(c, "ios_query", { labelContains: "登录" });
await call(c, "ios_act", { targetId: "switch_0", action: "toggle" });
await call(c, "ios_act", { steps: [
  { targetId: "email_input", action: "setText", value: "t@e.com" },
  { targetId: "password_input", action: "setText", value: "secret" },
  { label: "登录", action: "tap" },
] });
await call(c, "ios_act", { label: "Item 3", action: "tap" });
await call(c, "ios_act", { label: "Does not exist", action: "tap" });
await call(c, "ios_act", { label: "Login", action: "tap" });
await c.close();

const off = await connect({ AGENT_BRIDGE_URL: "http://127.0.0.1:8799" });
await call(off, "ios_snapshot");
await off.close();
