// One-off MCP call for debugging: node test/call.mjs ios_act '{"label":"OK"}'
import { fileURLToPath } from "node:url";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";

const c = new Client({ name: "call", version: "0" });
await c.connect(new StdioClientTransport({ command: "node", args: [fileURLToPath(new URL("../dist/index.js", import.meta.url))], env: process.env }));
const r = await c.callTool({ name: process.argv[2] ?? "ios_snapshot", arguments: JSON.parse(process.argv[3] ?? "{}") });
console.log(r.content[0].text);
await c.close();
