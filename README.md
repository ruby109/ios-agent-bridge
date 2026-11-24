# iOS Simulator Agent Bridge

A `#if DEBUG` bridge inside the app that exposes **snapshot / query / act / events** over `127.0.0.1:8765`, plus a stdio MCP server that turns them into tools for an AI agent. Add it as a Swift package (approach A), or inject it into any Simulator app with no source changes (approach B).

```
Agent ──MCP stdio──▶ tools/ios-bridge-mcp ──HTTP──▶ 127.0.0.1:8765 ──▶ AgentBridge (inside the Debug app, @MainActor)
```

| Path | What |
|---|---|
| `Packages/AgentBridge/` | Swift package. `BridgeServer` (NWListener HTTP/1.1), `ViewTreeInspector`, `ActionExecutor`, `Permissions`, `Events`, `Annotations`, `AgentExposable`, `AutoStart`, `AgentBridge` (entry + routing) |
| `Packages/AgentBridge/Injection/` | C constructor linked only into the injectable dylib |
| `tools/ios-bridge-mcp/` | MCP server (`ios_snapshot`, `ios_query`, `ios_act`, `ios_events`). Tests: `test/smoke.mjs`, `test/features.mjs` |
| `DemoApp/` | Test app (xcodegen). UIKit login, then a SwiftUI List home with an alert, swipe actions and annotations, then a UIKit settings table with a segmented control, picker, gesture view and swipe-to-delete. `DemoAppPlain` is the same app without the package. |
| `bench/` | Token/capability benchmark against sim-use and screenshots |
| `scripts/` | `run-demo.sh` (build and launch DemoApp), `build-dylib.sh`, `inject.sh <bundle-id>` |

## Use

### A: Swift package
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
node test/features.mjs                         # P1/P2 feature suite: 42 checks, uses sim-use for real "person" taps
```

### B: Injection, with no source changes
```bash
scripts/inject.sh com.example.MyApp            # builds build/AgentBridge.dylib if needed, launches the app with it
AGENT_BRIDGE_PORT=9000 scripts/inject.sh com.example.MyApp
```
`scripts/build-dylib.sh` builds a universal (arm64 + x86_64) Simulator dylib from the same sources, plus `Injection/constructor.c`. `inject.sh` launches the app with `SIMCTL_CHILD_DYLD_INSERT_LIBRARIES`. The constructor waits for `didFinishLaunching` before starting the bridge. Environment variables: `AGENT_BRIDGE_PORT`, and `AGENT_BRIDGE_DISABLE=1` to load without starting. Injection works for any Simulator build, Release included.

The app doesn't need to know about the bridge. It can still opt into SwiftUI annotations through the raw convention `.accessibilityCustomContent(Text(verbatim: "agent.confirm"), Text(verbatim: "…"))`, using the keys `agent.confirm`, `agent.hidden`, `agent.secret` and `agent.source` (see `DemoApp/DemoApp/AgentShim.swift`). Verified with `DemoAppPlain`, which has no bridge symbols: `INJECTED=1 node test/features.mjs` passes 39/39; 3 checks need the package (2 `AgentActionable`, 1 `agentAction` value). Don't inject into an app that already links the package: both copies would compete for the port.

### HTTP contract
- `GET /snapshot[?sources=1][&debug=1]` → `{screen, nodes:[…], exposed?}`.
  - Each node: `{id, type, label, value?, isEnabled?, actions?, confirm?, items?, totalItems?, min?, max?}`. `sources=1` adds `handler?` and `source?`.
  - Nodes come in reading order and null fields are omitted. Past 100 nodes the list is cut and ends with `{id:"more", …}`.
- `POST /query {id?, labelContains?, type?, within?, offPage?}` → `{nodes, container?, more?}`.
- `POST /act {targetId, action, value}` → `{ok, error, snapshot}`, returned after the UI settles: 150 ms plus however long a push/present transition is still running, up to 1.2 s. Calls are serialized.
- `GET /events?since=<seq>&wait=<s>` → `{events, last}`. Long-polls for up to 60 s.

Actions:
- Built-in: `tap`, `setText`, `clear`, `toggle`, `setValue` (slider), `select` (segmented or picker; value is an index or a title), `increment`/`decrement` (adjustable), `scrollDown`/`scrollUp`, `scrollTo` (lists; value is an item index or a label).
- Custom, discovered automatically: accessibility custom actions, which covers SwiftUI `.swipeActions`, `.accessibilityAction(named:)` and `.agentAction`; UIKit table swipe actions; and `AgentActionable` views.

Node types: `button textField textView switch slider segmented picker cell text header image link scroll control`.

## P1: safety and stable refs
- **Confirmations**:
  - A node with `confirm` needs a person. The default `AgentBridge.shared.allow = AgentBridge.askPerson` runs ordinary steps. For confirm steps it shows **Allow / Deny** in the Simulator, in a separate `AgentConfirmWindow` that the agent can't see or act on, and `/act` waits for the answer (up to 5 min by default, `allowTimeout`).
  - A denial returns `"The person said no to …"`. With `allow = nil`, confirm steps fail with "Needs a person". Use `denyConfirmations` for headless runs, or write your own `(AgentStep) async -> Bool`.
  - What needs confirmation:
    - `view.agentConfirm = "…"` (UIKit; inherited by subviews);
    - `.agentConfirm("…")` (SwiftUI);
    - by default, `UIButton.role == .destructive` and destructive `UIAlertAction`s.
- **Hidden and secret**:
  - `agentHidden` (UIKit) and `.agentHidden()` (SwiftUI) remove a node, or a whole UIKit subtree.
  - `agentSecret` and `.agentSecret()` redact values. Redaction is on by default for secure entry and for `textContentType` password, new password, one-time code and card fields.
- **Release builds**: the annotation API exists in every configuration and compiles to no-ops in Release. The bridge itself is still DEBUG-only. Verified: a Release build of DemoApp has 0 bridge symbols.
- **Stable refs**:
  - A node keeps its ref across snapshots: `accessibilityIdentifier` when set, otherwise the type, label and occurrence index, with the 500 most recent remembered.
  - Cells use their first text as the label and the rest as the value, so toggling a row doesn't change its ref.
  - A node whose label changes in place (SwiftUI `Text("Rating: \(n)")`) keeps its ref when type, position and the label without numbers match. This is skipped when more than 4 nodes are new at once (scrolling), so a different row landing in the same spot never inherits a ref. The change shows up as `~ txt_2 text "Rating: 4"` in the MCP diff and as a `label` change event.
  - Content under the navigation bar, tab bar, toolbar or status bar is left out: the person can't tap it, and it would otherwise sort above the bar.
  - Nodes that leave the screen are remembered (50). Acting on one says `"… is no longer on screen (last seen on Home)"`, and `query {offPage:true}` lists them.
- **Long lists**:
  - Snapshots are cut at 100 nodes.
  - `query {within: <list id or label>}` returns only the nodes inside that list, plus its `totalItems` from the data source.
  - `scrollTo` jumps to an index, or pages from the top until a row with that label appears (exact match first, then substring), so it works on SwiftUI lists whose off-screen rows don't exist yet. Segmented controls and pickers report `items`.

## P2: events, custom actions, sources
- **Events**:
  - Swizzled `UIApplication.sendEvent` and `sendAction`, plus text notifications, trigger a debounced re-snapshot. The diff is logged as `person` events: value changes, screens, appeared/gone, and person-triggered handlers such as `LoginViewController.openSettings`.
  - `/act` logs its own diff as `agent` events, and confirm decisions are logged too.
  - Read events with `GET /events`, `ios_events`, or `AgentBridge.shared.subscribe { }`. Turn the hooks off with `start(hooks: false)`.
- **Custom actions**:
  - Anything VoiceOver can do as a custom action becomes an agent action. That covers SwiftUI swipe actions and `.agentAction("rate") { value in … }`, which receives the `/act` value.
  - UIKit swipe actions come from the table delegate's `UIContextualAction.handler`.
  - Gesture-only UIKit views can adopt `AgentActionable`.
  - Calling an action a node doesn't have returns the actions it does have: `"cell … has no action 'toggle'; it takes: tap, Delete."`
- **Sources** (`?sources=1`, or `ios_snapshot {sources:true}`):
  - `handler` is filled in automatically: target-action pairs (`SettingsViewController.deleteAll`) and list delegates (`SettingsViewController.tableView(_:didSelectRowAt:)`). UIKit and SwiftUI internals are filtered out.
  - `source` is `File.swift:line`, from `.agentSource()`, `.agentConfirm(…)` or `view.agentMarkSource()`.

### MCP layer
The HTTP side stays the JSON contract above. By default the MCP server makes it cheaper for agents:
- **Text format**: one line per node, `id type "label" ="value"`. Actions are listed only when they differ from the type's default. Set `AGENT_BRIDGE_FORMAT=json` to get raw JSON instead.
- **Diff after acting**: if the screen didn't change, `ios_act` returns only the `+`/`-` lines (it falls back to the full snapshot when the diff isn't shorter).
- **Batching**: `ios_act({steps:[…]})` runs several actions in one tool call and stops at the first failure.
- **Label targeting**: pass `label` instead of `targetId` to skip the snapshot that would otherwise be needed to find an id.
- **Extra node fields** render in the same line: `!confirm="…"`, `items=a|b`, `totalItems=N`, `@handler`, `<file:line>`.
- **`ios_events`** returns the change log, one line per event; it remembers where the last call stopped.
- **Timeouts**: `ios_act` allows up to 330 s, because a step may be waiting for a person.

## Implementation notes
- **SwiftUI**: SwiftUI only builds its accessibility tree while an assistive client is active. `start()` calls `_AXSSetAutomationEnabled(1)` from `libAccessibility` (DEBUG only; private symbol). Without it, SwiftUI List rows have no labels. The same call also gives UIKit bar buttons, including the back button, proper labels.
- **Walk**: real `UIView`s go through UIKit-specific handling (controls, text fields, cells with their labels folded in). Only synthetic AX elements (SwiftUI nodes, bar-button proxies) take the accessibility path. A view is skipped when it, or any ancestor, is hidden or has alpha < 0.01. UIKit's AX mirror elements for table cells are skipped. The UIKit view behind a SwiftUI control (for example the `UISwitch` behind a `Toggle`) is deduplicated by frame.
- **Modals**: when something is presented, only the topmost presented controller's container is walked, matching what a user can reach.
- **Ids**: see "Stable refs" above. The ref→object table holds views weakly and SwiftUI AX proxies strongly, because only the AX system retains them; the table is rebuilt on every walk. `/act` always re-walks before resolving.
- **SwiftUI annotations** are stored as accessibility custom content. SwiftUI's AX nodes implement `accessibilityCustomContent` without formally conforming to `AXCustomContentProvider`, so they're read through the selector.
- **Back button**: `UIAccessibilityBackButtonElement` refuses `accessibilityActivate()`, so the bridge pops the visible navigation controller instead.
- **Main Thread Checker**: launched with `libMainThreadChecker.dylib` injected (confirmed loaded with `lsof`). With the hooks installed, the full `test/features.mjs` suite (38 checks at the time, including real HID taps) ran with **0 warnings**.

## Benchmark: bridge vs sim-use 0.16.1 vs screenshots

Run with `bench/run.sh <mode> <n>` and summarised by `bench/report.py` (committed as `bench/summary.json`; raw transcripts stay local in `bench/results/`). The task is the same 5-step flow each time: log in, turn off a SwiftUI toggle, search, tap Item 12 and read the result, then go back, open the UIKit Settings table, tap Option 3, scroll, and tap Option 30. Each run uses `claude -p --model sonnet` with only that approach's tools, starts from a fresh app launch, and is checked against app state afterwards.

| Approach | Runs | Correct | Tool calls | Tool output chars | Input tokens (all turns) | Cost | Time |
|---|---|---|---|---|---|---|---|
| **Bridge MCP v2** (text + diff + batch) | 3 | 3/3 | 11.3 | 4.2k | **104k** | **$0.060** | **34 s** |
| Bridge MCP v1 (raw spec JSON, one action per call) | 3 | 3/3 | 14.0 | 17.8k | 161k | $0.094 | 47 s |
| sim-use CLI + its SKILL.md | 4 | 4/4 | 9.5 | 8.4k | 196k (median 158k) | $0.106 (median $0.095) | 76 s |
| Screenshots + coordinate taps | 1 | 1/1 | 27 (13 images) | — | 412k | $0.237 | 81 s |

### Rerun after P1/P2 (current demo app, `*-p12-*`)
The demo screens grew in this branch (extra rows, a Settings header with a segmented control, picker and destructive button, and swipe actions), so both tools were rerun on the same app with the same task and model:

| Approach | Runs | Correct | Tool calls | Tool output chars | Input tokens | Output tokens | Cost | Time |
|---|---|---|---|---|---|---|---|---|
| **Bridge MCP 0.3** | 3 | 3/3 | 10.3 | 5.2k | **97k** | 960 | **$0.061** | **23 s** |
| sim-use CLI + its SKILL.md | 3 | 3/3 | 10.3 | 9.8k | 204k | 1,414 | $0.111 | 71 s |

The bridge used 52% fewer input tokens, cost 45% less, and finished 3× faster with the same number of calls. About 70k of sim-use's input is its SKILL.md being re-sent every turn: 6.3k tokens, cached, over roughly 11 turns. Without that, the gap would be about 30%.

A fifth sim-use run was excluded. sim-use correctly flagged my harness's app relaunch as a crash and stopped to ask, which is a harness artifact; fixed with `sim-use app-state --reset`.

**Tokens for one screen** (measured with `bench/count_tokens.sh`, Sonnet tokenizer):

| Screen | Bridge text (MCP v2) | Bridge JSON (HTTP) | sim-use `ui` text | sim-use `--json --no-raw` | sim-use `--json` | Screenshot* |
|---|---|---|---|---|---|---|
| Login (UIKit) | **150** | 410 | 455 | 2,013 | 5,266 | ~1,500 |
| Home (SwiftUI List) | **352** | 732 | 669 | 2,874 | 7,654 | ~1,500 |
| Alert | **82** | 134 | 260 | 1,029 | 3,000 | ~1,500 |
| Settings (UITableView) | **467** | 842 | 717 | 3,141 | 8,484 | ~1,500 |

Measured on the current demo app. The Settings line costs more than before because nodes now carry `items`, `!confirm`, swipe actions and `totalItems`, information sim-use doesn't report.

\*1206×2622 px, which Claude scales to about 721×1568 ≈ 1.5k tokens (estimated from the documented formula, not measured).

**Fixed overhead**: the MCP tool schemas cost 857 tokens (3 tools, v2); with `ios_events` and the new parameters (0.3) they cost 1,293. sim-use's SKILL.md costs 6,320, and its references add 28 KB more when loaded.

## What the bridge can't do (sim-use can)
- **Real touches**: `sendActions` and `accessibilityActivate` skip hit-testing, so a button hidden under an overlay still "taps".
  - Swipe actions are now covered through custom actions and UIKit's swipe-action configuration, and gesture-only views through `AgentActionable`.
  - Unannotated gesture-only views, long-press, drag, pinch and pull-to-refresh are still out of reach.
- **Anything outside the app process**: system permission alerts, SpringBoard, other apps, the share sheet, and WKWebView content.
- **Keyboard**: no keyboard input or IME. `setText` writes through `UITextInput`.
- **No visuals**: screenshots, video and visual regressions aren't covered, and neither are hardware buttons or crash detection.
- **Coverage**: Debug builds via the package, or any Simulator build via injection. iOS Simulator only. No Android or physical devices (with the port reachable on a device, the package would work there too).
- **The confirmation prompt is in-app**: it keeps the agent from approving itself through the bridge. A tool that sends real HID events, such as sim-use, can still tap Allow; that's out of scope.

What the bridge adds:
- Semantic ids such as `accessibilityIdentifier`, with no coordinates.
- Transition-aware settling instead of `sleep`.
- Redaction of secure text fields.
- One round trip per action, with the new state in the response.
- White-box app state through `AgentExposable`.
- Person-in-the-loop confirmation, and person/agent change events.
- `handler` and `source` locations, so a coding agent can go from the UI to the code.

## Not done yet
- Network and animation idling: settling still uses a timer plus transition checks, not `URLSession`/`CALayer` tracking.
- `UIMenu` items, which need the menu opened, or a `UIAction` handler hook.
- `WKWebView` content.
- Synthesized touches for gesture-only views that aren't annotated.
- Steps, ambiguity errors and diffs inside the Swift `/act` itself; today they live in the MCP layer.
