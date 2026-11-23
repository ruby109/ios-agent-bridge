#!/usr/bin/env node
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";
const BASE = process.env.AGENT_BRIDGE_URL ?? "http://127.0.0.1:8765";
const NOT_RUNNING = "未检测到运行中的 iOS Simulator AgentBridge，请确认 Debug App 已启动 " +
    `(no AgentBridge reachable at ${BASE}; is the Debug app running in the Simulator?)`;
async function call(path, body) {
    try {
        const res = await fetch(BASE + path, {
            method: body === undefined ? "GET" : "POST",
            headers: body === undefined ? undefined : { "Content-Type": "application/json" },
            body: body === undefined ? undefined : JSON.stringify(body),
            signal: AbortSignal.timeout(15_000),
        });
        const text = await res.text();
        let isError = !res.ok;
        try {
            if (JSON.parse(text).ok === false)
                isError = true;
        }
        catch { /* non-JSON body */ }
        return { content: [{ type: "text", text }], isError };
    }
    catch (err) {
        const code = err.cause?.code;
        const refused = code === "ECONNREFUSED" || code === "ECONNRESET" || code === "EHOSTUNREACH";
        return { content: [{ type: "text", text: refused ? NOT_RUNNING : `AgentBridge request failed: ${String(err)}` }], isError: true };
    }
}
const server = new McpServer({ name: "ios-bridge", version: "0.1.0" });
server.registerTool("ios_snapshot", {
    description: "Get the current iOS Simulator screen as a compact list of semantic nodes " +
        "{id,type,label,value?,isEnabled?,actions?}. Use node ids with ios_act. Ids are regenerated on every snapshot.",
    inputSchema: {},
}, async () => call("/snapshot"));
server.registerTool("ios_query", {
    description: "Filter nodes on the current screen (cheaper than a full snapshot on long lists). All fields optional.",
    inputSchema: {
        id: z.string().optional().describe("exact node id"),
        labelContains: z.string().optional().describe("case-insensitive substring of label or value"),
        type: z.string().optional().describe("button | textField | textView | switch | slider | segmented | cell | text | header | scroll | link | image"),
    },
}, async (args) => call("/query", args));
server.registerTool("ios_act", {
    description: "Perform an action on a node, wait for the UI to settle, and return {ok,error,snapshot} with the new screen. " +
        "Actions: tap, setText(value), clear, toggle, setValue(value), select(value), increment, decrement, scrollDown, scrollUp. " +
        "Use the node's `actions` list. targetId may also name an `exposed` app-state object.",
    inputSchema: {
        targetId: z.string().describe("node id from ios_snapshot / ios_query"),
        action: z.string().describe("one of the node's actions"),
        value: z.union([z.string(), z.number(), z.boolean()]).optional().describe("text for setText, number for setValue, etc."),
    },
}, async ({ targetId, action, value }) => call("/act", { targetId, action, value: value ?? null }));
await server.connect(new StdioServerTransport());
