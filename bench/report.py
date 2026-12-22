"""Summarise bench/results/*.jsonl (claude -p stream-json transcripts)."""
import json, glob, os, re, sys
rows = []
for path in sorted(glob.glob(os.path.join(os.path.dirname(__file__), "results", "*.jsonl"))):
    name = os.path.basename(path)[:-6]
    events = [json.loads(l) for l in open(path) if l.strip()]
    res = next((e for e in events if e.get("type") == "result"), {})
    u = res.get("usage", {})
    tool_calls, tool_result_chars, images = 0, 0, 0
    for e in events:
        msg = e.get("message") if isinstance(e.get("message"), dict) else {}   # some system events carry a plain string
        for c in msg.get("content", []) if isinstance(msg.get("content"), list) else []:
            if c.get("type") == "tool_use": tool_calls += 1
            if c.get("type") == "tool_result":
                body = c.get("content")
                if isinstance(body, list):
                    for b in body:
                        if b.get("type") == "text": tool_result_chars += len(b["text"])
                        if b.get("type") == "image": images += 1
                elif isinstance(body, str): tool_result_chars += len(body)
    total_in = u.get("input_tokens", 0) + u.get("cache_creation_input_tokens", 0) + u.get("cache_read_input_tokens", 0)
    rows.append(dict(run=name, turns=res.get("num_turns"), tool_calls=tool_calls, images=images,
                     tool_result_chars=tool_result_chars, input_total=total_in,
                     cache_write=u.get("cache_creation_input_tokens", 0), uncached=u.get("input_tokens", 0),
                     output=u.get("output_tokens", 0), cost=round(res.get("total_cost_usd", 0), 4),
                     secs=round(res.get("duration_ms", 0) / 1000), answer=(res.get("result") or "").strip()[:160]))
json.dump(rows, sys.stdout, indent=1, ensure_ascii=False)
