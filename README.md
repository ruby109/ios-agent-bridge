# iOS Simulator Agent Bridge (MVP)

A `#if DEBUG` bridge inside the app that exposes **snapshot / query / act** over `127.0.0.1:8765`, plus a stdio MCP server that turns them into three tools for an AI agent.

```
Agent ──MCP stdio──▶ tools/ios-bridge-mcp ──HTTP──▶ 127.0.0.1:8765 ──▶ AgentBridge (inside the Debug app, @MainActor)
```

| Path | What |
|---|---|
| `Packages/AgentBridge/` | Swift package. `BridgeServer` (NWListener HTTP/1.1), `ViewTreeInspector`, `ActionExecutor`, `AgentExposable`, `AgentBridge` (entry + routing) |
| `tools/ios-bridge-mcp/` | MCP server (`ios_snapshot`, `ios_query`, `ios_act`) |
| `DemoApp/` | Test app: UIKit login → SwiftUI List home (+ alert) → UIKit table settings (xcodegen) |
| `bench/` | Token/capability benchmark against sim-use and screenshots |
| `scripts/run-demo.sh` | Build, install and launch DemoApp on a simulator, then wait for the bridge |

## Use

```swift
// App target, e.g. application(_:didFinishLaunchingWithOptions:)
#if DEBUG
import AgentBridge
AgentBridge.shared.start(port: 8765)
AgentBridge.shared.expose("cart", cartStore)   // optional white-box state (AgentExposable)
#endif
```

```bash
scripts/run-demo.sh                                   # build + launch the demo app
curl localhost:8765/snapshot
curl -X POST localhost:8765/query -d '{"labelContains":"登录"}'
curl -X POST localhost:8765/act   -d '{"targetId":"login_btn","action":"tap"}'
curl 'localhost:8765/snapshot?debug=1'         # adds class + frame per node

cd tools/ios-bridge-mcp && npm install && npm run build
claude mcp add ios-bridge -- node "$PWD/dist/index.js"
node test/smoke.mjs                            # MCP stdio end-to-end test (app on the Login screen)
```

### HTTP contract (as specified)
- `GET /snapshot` → `{screen, nodes:[{id,type,label,value?,isEnabled?,actions?}], exposed?}`. Nodes come in reading order. Null fields are omitted.
- `POST /query {id?,labelContains?,type?}` → `{nodes}`
- `POST /act {targetId, action, value}` → `{ok, error, snapshot}`, returned after the UI settles: 150 ms plus however long a push/present transition is still running, up to 1.2 s.

Actions: `tap`, `setText`, `clear`, `toggle`, `setValue` (slider), `select` (segmented), `increment`/`decrement` (adjustable), `scrollDown`/`scrollUp` (scroll views). Node types: `button textField textView switch slider segmented cell text header image link scroll`.

### MCP layer (v2)
The HTTP side stays the JSON contract above. By default the MCP server makes it cheaper for agents:
- **Text format**: one line per node, `id type "label" ="value"`. Actions are listed only when they differ from the type's default. Set `AGENT_BRIDGE_FORMAT=json` to get raw JSON instead.
- **Diff after acting**: if the screen didn't change, `ios_act` returns only the `+`/`-` lines (it falls back to the full snapshot when the diff isn't shorter).
- **Batching**: `ios_act({steps:[…]})` runs several actions in one tool call and stops at the first failure.
- **Label targeting**: pass `label` instead of `targetId` to skip the snapshot that would otherwise be needed to find an id.

## Implementation notes
- **SwiftUI**: SwiftUI only builds its accessibility tree while an assistive client is active. `start()` calls `_AXSSetAutomationEnabled(1)` from `libAccessibility` (DEBUG only; private symbol). Without it, SwiftUI List rows have no labels. The same call also gives UIKit bar buttons, including the back button, proper labels.
- **Walk**: real `UIView`s go through UIKit-specific handling (controls, text fields, cells with their labels folded in). Only synthetic AX elements (SwiftUI nodes, bar-button proxies) take the accessibility path. A view is skipped when it, or any ancestor, is hidden or has alpha < 0.01. UIKit's AX mirror elements for table cells are skipped. The UIKit view behind a SwiftUI control (for example the `UISwitch` behind a `Toggle`) is deduplicated by frame.
- **Modals**: when something is presented, only the topmost presented controller's container is walked, matching what a user can reach.
- **Ids**: `accessibilityIdentifier` when set. Otherwise `btn_0`, `cell_3`, … numbered in reading order, so the same screen gets the same ids. The id→object table holds views weakly and SwiftUI AX proxies strongly, because only the AX system retains them; the table is replaced on every snapshot. `/act` re-snapshots once if an id is unknown.
- **Back button**: `UIAccessibilityBackButtonElement` refuses `accessibilityActivate()`, so the bridge pops the visible navigation controller instead.
- **Main Thread Checker**: launched with `libMainThreadChecker.dylib` injected (confirmed loaded with `lsof`), driven through login, toggle, search, tap, scroll and back, and query. **0 warnings.**

## Benchmark: bridge vs sim-use 0.16.1 vs screenshots

Run with `bench/run.sh <mode> <n>` and summarised by `bench/report.py` (committed as `bench/summary.json`; raw transcripts stay local in `bench/results/`). The task is the same 5-step flow each time: log in, turn off a SwiftUI toggle, search, tap Item 12 and read the result, then go back, open the UIKit Settings table, tap Option 3, scroll, and tap Option 30. Each run uses `claude -p --model sonnet` with only that approach's tools, starts from a fresh app launch, and is checked against app state afterwards.

| Approach | Runs | Correct | Tool calls | Tool output chars | Input tokens (all turns) | Cost | Time |
|---|---|---|---|---|---|---|---|
| **Bridge MCP v2** (text + diff + batch) | 3 | 3/3 | 11.3 | 4.2k | **104k** | **$0.060** | **34 s** |
| Bridge MCP v1 (raw spec JSON, one action per call) | 3 | 3/3 | 14.0 | 17.8k | 161k | $0.094 | 47 s |
| sim-use CLI + its SKILL.md | 4 | 4/4 | 9.5 | 8.4k | 196k (median 158k) | $0.106 (median $0.095) | 76 s |
| Screenshots + coordinate taps | 1 | 1/1 | 27 (13 images) | — | 412k | $0.237 | 81 s |

A fifth sim-use run was excluded. sim-use correctly flagged my harness's app relaunch as a crash and stopped to ask, which is a harness artifact; fixed with `sim-use app-state --reset`.

**Tokens for one screen** (measured with `bench/count_tokens.sh`, Sonnet tokenizer):

| Screen | Bridge text (MCP v2) | Bridge JSON (HTTP) | sim-use `ui` text | sim-use `--json --no-raw` | sim-use `--json` | Screenshot* |
|---|---|---|---|---|---|---|
| Login (UIKit) | **137** | 362 | 520 | 1,876 | 4,942 | ~1,500 |
| Home (SwiftUI List) | **271** | 733 | 654 | 2,844 | 7,520 | ~1,500 |
| Alert | **82** | 134 | 260 | 1,029 | 3,000 | ~1,500 |
| Settings (UITableView) | **273** | 637 | 676 | 2,896 | 7,964 | ~1,500 |

\*1206×2622 px, which Claude scales to about 721×1568 ≈ 1.5k tokens (estimated from the documented formula, not measured).

**Fixed overhead**: the 3 MCP tool schemas cost 857 tokens. sim-use's SKILL.md costs 6,320, and its references add 28 KB more when loaded.

## What the bridge can't do (sim-use can)
- **Real touches**: `sendActions` and `accessibilityActivate` skip hit-testing, so a button hidden under an overlay still "taps". Plain `UIView`s driven only by gesture recognizers, swipe-to-delete, long-press, drag, pinch, and pull-to-refresh are out of reach.
- **Anything outside the app process**: system permission alerts, SpringBoard, other apps, the share sheet, and WKWebView content.
- **Keyboard**: no keyboard input or IME. `setText` writes through `UITextInput`.
- **No visuals**: screenshots, video and visual regressions aren't covered, and neither are hardware buttons or crash detection.
- **Coverage**: only Debug builds the source can be changed for; iOS Simulator only. No Android or physical devices (with the port reachable on a device, it would work there too).

What the bridge adds:
- Semantic ids such as `accessibilityIdentifier`, with no coordinates.
- Transition-aware settling instead of `sleep`.
- Redaction of secure text fields.
- One round trip per action, with the new state in the response.
- White-box app state through `AgentExposable`.

## Not done yet
- Approach B (`.dylib` injected with `SIMCTL_CHILD_DYLD_INSERT_LIBRARIES`).
- Off-screen list items: the agent has to scroll; there is no `scrollTo(label)` yet.
- `WKWebView` content.
- Synthesized touches (a KIF-style fallback for gesture-only views).
