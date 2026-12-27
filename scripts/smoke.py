#!/usr/bin/env python3
"""smoke.py: smoke test of the 1P1D pair through the balancer, with real acceptance (scripts/start_pd.sh without AL).
stdlib only; temperature 0.

usage: python3 scripts/smoke.py --url http://<decode IP>:8000 --model-dir <checkpoint dir> [--out smoke.json]

Checks (each prints one line; the last line is SMOKE_OK or SMOKE_FAILED):
  models       GET /v1/models lists the served model
  gsm8k 0-4    the first 5 GSM8K test questions (data/gsm8k_test_first5.json), final answer correct
  long 1, 2    a ~100K-token prompt (the checkpoint's README and code, repeated) and its next turn
  tool history a conversation with an assistant tool call (arguments as a JSON string) and its tool result
  agentx shape the AgentX/aiperf tool-call shape (name recorded_tool, arguments "{}", no tools list)
  tools        three parallel tool calls parsed into message.tool_calls (finish_reason tool_calls), non-streamed
  tools stream the same, streamed (tool_calls deltas)
  thinking     chat_template_kwargs.thinking=true: reasoning in message.reasoning_content, answer in content
  effort       reasoning_effort 0.9 (turns thinking on): reasoning_content present
"""
import argparse, json, os, re, time, urllib.error, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ap = argparse.ArgumentParser()
ap.add_argument("--url", required=True, help="the balancer, http://<decode IP>:8000")
ap.add_argument("--model", default="deepseek-ai/DeepSeek-V4.1-Flash", help="served model name")
ap.add_argument("--model-dir", required=True, help="checkpoint directory (text for the long prompt)")
ap.add_argument("--long-tokens", type=int, default=100000)
ap.add_argument("--out", default="smoke.json")
a = ap.parse_args()

results, ok_all = [], True


def post(path, body, stream=False, timeout=900):
    req = urllib.request.Request(a.url + path, data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
    t = time.time()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            if not stream:
                return {"status": r.status, "s": round(time.time() - t, 3), "resp": json.loads(r.read())}
            chunks = []
            for line in r:
                line = line.decode().strip()
                if line.startswith("data: ") and line != "data: [DONE]":
                    chunks.append(json.loads(line[6:]))
            return {"status": r.status, "s": round(time.time() - t, 3), "chunks": chunks}
    except urllib.error.HTTPError as e:
        return {"status": e.code, "s": round(time.time() - t, 3), "error": e.read().decode()[:2000]}
    except Exception as e:  # noqa: BLE001
        return {"status": None, "s": round(time.time() - t, 3), "error": repr(e)[:2000]}


def chat(messages, max_tokens=1024, stream=False, **extra):
    body = {"model": a.model, "messages": messages, "max_tokens": max_tokens, "temperature": 0, "stream": stream}
    body.update(extra)
    return post("/v1/chat/completions", body, stream=stream)


def msg(r):
    try:
        return r["resp"]["choices"][0]["message"]
    except Exception:  # noqa: BLE001
        return {}


def record(name, ok, r, note=""):
    global ok_all
    ok_all &= bool(ok)
    results.append({"check": name, "ok": bool(ok), "status": r.get("status"), "s": r.get("s"), "note": note,
                    "usage": r.get("resp", {}).get("usage"), "error": r.get("error")})
    print(f"{'ok  ' if ok else 'FAIL'} {name:13s} status={r.get('status')} {r.get('s')}s {note}"
          + (f" error={r.get('error')[:300]}" if r.get("error") else ""), flush=True)


# models
t = time.time()
try:
    with urllib.request.urlopen(a.url + "/v1/models", timeout=30) as r:
        ids = [m.get("id") for m in json.loads(r.read()).get("data", [])]
        rm = {"status": r.status, "s": round(time.time() - t, 3)}
except Exception as e:  # noqa: BLE001
    ids, rm = [], {"status": None, "s": round(time.time() - t, 3), "error": repr(e)}
record("models", a.model in ids, rm, f"ids={ids}")

# GSM8K first 5
for i, q in enumerate(json.load(open(os.path.join(HERE, "..", "data", "gsm8k_test_first5.json")))):
    r = chat([{"role": "user", "content": q["question"] + "\nPlease reason step by step, and put your final answer after '####'."}])
    txt = msg(r).get("content") or ""
    m = re.findall(r"####\s*\$?\s*([-0-9.,]+)", txt) or re.findall(r"([-0-9][0-9,]*\.?[0-9]*)", txt)
    got = m[-1].replace(",", "").rstrip(".") if m else None
    try:
        good = got is not None and float(got) == float(q["answer"])
    except ValueError:
        good = False
    record(f"gsm8k {i}", r.get("status") == 200 and good, r, f"expected {q['answer']} got {got}")

# ~100K-token prompt and its next turn
parts = []
for rel in ("README.md", "inference/model.py", "inference/README.md", "encoding/encoding.py"):
    p = os.path.join(a.model_dir, rel)
    if os.path.isfile(p):
        parts.append(open(p, encoding="utf-8", errors="ignore").read())
base = "\n\n".join(parts)
need = int(a.long_tokens * 3.6)  # about 3.6 characters a token for this text; usage.prompt_tokens reports the truth
text = (base * (need // max(1, len(base)) + 1))[:need]
msgs = [{"role": "user", "content": "Here is a long document.\n\n" + text + "\n\nQuestion: In one sentence, what is this document mainly about?"}]
r = chat(msgs, max_tokens=200)
c1 = msg(r).get("content") or ""
record("long 1", r.get("status") == 200 and c1, r, f"prompt_tokens={r.get('resp', {}).get('usage', {}).get('prompt_tokens')}")
msgs += [{"role": "assistant", "content": c1}, {"role": "user", "content": "Now name one specific technical term that appears in the document."}]
r = chat(msgs, max_tokens=200)
u = r.get("resp", {}).get("usage", {}) or {}
record("long 2", r.get("status") == 200 and (msg(r).get("content") or ""), r,
       f"prompt_tokens={u.get('prompt_tokens')} cached={(u.get('prompt_tokens_details') or {}).get('cached_tokens')}")

# tool-call history: arguments as a JSON string (the OpenAI wire format)
weather = {"type": "function", "function": {"name": "get_weather", "description": "Get the current weather of a city.",
           "parameters": {"type": "object", "properties": {"city": {"type": "string"},
                          "unit": {"type": "string", "enum": ["celsius", "fahrenheit"]}}, "required": ["city"]}}}
ltime = {"type": "function", "function": {"name": "get_local_time", "description": "Get the current local time of a city.",
         "parameters": {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]}}}
r = chat([{"role": "system", "content": "You are a helpful assistant."},
          {"role": "user", "content": "What's the weather in Paris right now? Answer with the temperature."},
          {"role": "assistant", "content": "", "tool_calls": [{"id": "call_1", "type": "function",
           "function": {"name": "get_weather", "arguments": "{\"city\": \"Paris\"}"}}]},
          {"role": "tool", "tool_call_id": "call_1", "content": "{\"city\": \"Paris\", \"temp_c\": 17, \"sky\": \"cloudy\"}"}],
         max_tokens=300, tools=[weather])
record("tool history", r.get("status") == 200 and "17" in (msg(r).get("content") or ""), r, repr((msg(r).get("content") or "")[:80]))
r = chat([{"role": "user", "content": "List the files in the repository and tell me how many there are."},
          {"role": "assistant", "content": "I'll check.", "tool_calls": [{"id": "call_1", "type": "function",
           "function": {"name": "recorded_tool", "arguments": "{}"}}]},
          {"role": "tool", "tool_call_id": "call_1", "content": "README.md\nsetup.py\nsrc/main.py"}], max_tokens=200)
record("agentx shape", r.get("status") == 200 and (msg(r).get("content") or ""), r, repr((msg(r).get("content") or "")[:80]))

# parallel tool calls, parsed by --tool-call-parser deepseekv41
ask = [{"role": "user", "content": "What is the weather in Beijing and in Shanghai right now, and what time is it in Tokyo? "
                                   "Use the tools; call them all at once."}]


def args_ok(calls):
    try:
        return all(isinstance(json.loads(c["function"]["arguments"]), dict) for c in calls)
    except Exception:  # noqa: BLE001
        return False


r = chat(ask, max_tokens=2048, tools=[weather, ltime])
calls = msg(r).get("tool_calls") or []
fin = (r.get("resp", {}).get("choices") or [{}])[0].get("finish_reason")
record("tools", r.get("status") == 200 and fin == "tool_calls" and len(calls) >= 2 and args_ok(calls), r,
       f"finish_reason={fin} calls={[(c['function']['name'], c['function']['arguments']) for c in calls]}")
r = chat(ask, max_tokens=2048, stream=True, tools=[weather, ltime])
acc, fin = {}, None
for ch in r.get("chunks", []):
    for c in ch.get("choices", []):
        fin = c.get("finish_reason") or fin
        for d in (c.get("delta") or {}).get("tool_calls") or []:
            e = acc.setdefault(d.get("index", 0), {"function": {"name": "", "arguments": ""}})
            f = d.get("function") or {}
            e["function"]["name"] += f.get("name") or ""
            e["function"]["arguments"] += f.get("arguments") or ""
scalls = [acc[k] for k in sorted(acc)]
record("tools stream", r.get("status") == 200 and fin == "tool_calls" and len(scalls) >= 2 and args_ok(scalls), r,
       f"finish_reason={fin} calls={[(c['function']['name'], c['function']['arguments']) for c in scalls]}")

# thinking and reasoning_effort, parsed by --reasoning-parser deepseek-v41
q = [{"role": "user", "content": "A train leaves at 9:40 and arrives at 13:15. How long is the trip in minutes? Answer briefly."}]
r = chat(q, max_tokens=2048, chat_template_kwargs={"thinking": True})
m = msg(r)
record("thinking", r.get("status") == 200 and (m.get("reasoning_content") or "") and "215" in (m.get("content") or ""), r,
       f"reasoning_content {len(m.get('reasoning_content') or '')} chars, content={(m.get('content') or '')[:60]!r}")
r = chat(q, max_tokens=4096, reasoning_effort=0.9)
m = msg(r)
record("effort", r.get("status") == 200 and (m.get("reasoning_content") or "") and "215" in (m.get("content") or ""), r,
       f"reasoning_content {len(m.get('reasoning_content') or '')} chars, content={(m.get('content') or '')[:60]!r}")

os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
json.dump({"url": a.url, "model": a.model, "ok": bool(ok_all), "results": results}, open(a.out, "w"), indent=1, ensure_ascii=False)
print("SMOKE_OK" if ok_all else "SMOKE_FAILED")
