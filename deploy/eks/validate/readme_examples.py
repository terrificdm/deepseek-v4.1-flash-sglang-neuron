#!/usr/bin/env python3
"""readme_examples.py: every request example of the repository README, sent to one URL and checked.

  python3 readme_examples.py --url <balancer or ALB URL> --image <carrots.jpeg> --out <dir> [--only id,id,...]

The request bodies are the README's (Step 7, "Images on or off", "Anthropic Messages", "OpenAI Responses"), only the
address changes. The follow-up turns (tool results back to the model) are built from the previous reply as the README
describes. The py_* cases run the README's Python examples with the openai / anthropic SDKs (the README's tested
versions: openai 3.76.1, anthropic 2.25.0; other versions fail those cases unless --any-sdk-version). The other cases
need only the standard library, so `--only chat,chat_image` runs on a node without a venv.

The test image is the checkpoint's inference/examples/images/carrots.jpeg (checked by sha256), so the image answers
must mention carrots. Writes <out>/readme_examples.json (requests, replies, checks); the last line is
README_EXAMPLES_OK <n>/<n> or README_EXAMPLES_FAILED <ids>.
"""
import argparse
import base64
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from vcommon import chat_finish, chat_text, now, post_json, post_sse, sha256_file, write_json  # noqa: E402

M = "deepseek-ai/DeepSeek-V4.1-Flash"
CARROTS_SHA256 = "5df896a4a07e127281c60fc957f8b3d73f4735b3258a0bf762b4383557f8fa9a"
SDK_VERSIONS = {"openai": "3.76.1", "anthropic": "2.25.0"}
GREAT_WALL = "Introduce the Great Wall in three sentences."
TRAIN = "A train leaves at 9:40 and arrives at 13:15. How long is the trip in minutes? Answer briefly."
WEATHER = ("What is the weather in Beijing and in Shanghai right now, and what time is it in Tokyo? Use the tools; "
           "call them all at once.")
PARIS = "What is the capital of France? Answer in one word."
SUM = "What is 17 + 26? Answer with just the number."
PICTURE = "What is in this picture? Answer in one sentence."
WEATHER_PARAMS = {"type": "object", "properties": {"city": {"type": "string"},
                                                   "unit": {"type": "string", "enum": ["celsius", "fahrenheit"]}},
                  "required": ["city"]}
TIME_PARAMS = {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]}
TOOLS_CHAT = [
    {"type": "function", "function": {"name": "get_weather", "description": "Get the current weather of a city.",
                                      "parameters": WEATHER_PARAMS}},
    {"type": "function", "function": {"name": "get_local_time", "description": "Get the current local time of a city.",
                                      "parameters": TIME_PARAMS}}]
TOOLS_MSG = [
    {"name": "get_weather", "description": "Get the current weather of a city.", "input_schema": WEATHER_PARAMS},
    {"name": "get_local_time", "description": "Get the current local time of a city.", "input_schema": TIME_PARAMS}]
TOOLS_RESP = [
    {"type": "function", "name": "get_weather", "description": "Get the current weather of a city.",
     "parameters": WEATHER_PARAMS},
    {"type": "function", "name": "get_local_time", "description": "Get the current local time of a city.",
     "parameters": TIME_PARAMS}]
EXPECT_TOOLS = ["get_local_time", "get_weather", "get_weather"]
EXPECT_CITIES = {"Beijing", "Shanghai", "Tokyo"}
# made-up tool results for the follow-up turns
RESULTS = {"Beijing": '{"city": "Beijing", "temperature": 3, "unit": "celsius", "condition": "sunny"}',
           "Shanghai": '{"city": "Shanghai", "temperature": 9, "unit": "celsius", "condition": "cloudy"}',
           "Tokyo": '{"city": "Tokyo", "local_time": "2027-01-02 15:04"}'}

ORDER = ["chat", "chat_stream", "thinking", "effort_float", "effort_tier", "effort_kwargs", "effort_int400", "tools",
         "tools_followup", "py_chat", "chat_image", "msg", "msg_stream", "msg_thinking", "msg_tools",
         "msg_tools_followup", "msg_image", "py_msg", "count_tokens", "resp", "resp_stream", "resp_reasoning",
         "resp_tools", "resp_replay", "resp_image", "py_resp"]


def strip_word(s):
    return re.sub(r"[\s.]", "", s or "")


def has(s, word):
    return word.lower() in (s or "").lower()


def city_of(args):
    try:
        return json.loads(args).get("city")
    except (ValueError, AttributeError):
        return None


class Runner:
    def __init__(self, a):
        self.a = a
        self.url = a.url.rstrip("/")
        self.results = {}
        self.state = {}
        self.img = None

    def image_b64(self):
        if self.img is None:
            got = sha256_file(self.a.image)
            if got != self.a.image_sha256:
                raise RuntimeError(f"test image sha256 {got} != {self.a.image_sha256}")
            self.img = base64.b64encode(open(self.a.image, "rb").read()).decode()
        return self.img

    # ---- chat
    def c_chat(self):
        body = {"model": M, "max_tokens": 512, "messages": [{"role": "user", "content": GREAT_WALL}]}
        r = post_json(self.url, "/v1/chat/completions", body)
        ch = ((r["json"] or {}).get("choices") or [{}])[0]
        msg = ch.get("message") or {}
        checks = {"status_200": r["status"] == 200, "content_nonempty": bool(msg.get("content")),
                  "finish_stop_or_length": ch.get("finish_reason") in ("stop", "length")}
        return body, r, checks

    def c_chat_stream(self):
        body = {"model": M, "max_tokens": 512, "messages": [{"role": "user", "content": GREAT_WALL}], "stream": True}
        r = post_sse(self.url, "/v1/chat/completions", body)
        ended = bool(r["events"]) and r["events"][-1]["data"] == "[DONE]"
        checks = {"status_200": r["status"] == 200, "ends_with_DONE": ended,
                  "content_nonempty": bool(chat_text(r["events"]))}
        return body, r, checks

    def _think_checks(self, r, want=None):
        ch = ((r["json"] or {}).get("choices") or [{}])[0]
        msg = ch.get("message") or {}
        checks = {"status_200": r["status"] == 200, "reasoning_nonempty": bool(msg.get("reasoning_content"))}
        if want:
            checks[f"content_has_{want}"] = want in (msg.get("content") or "")
        return checks

    def c_thinking(self):
        body = {"model": M, "max_tokens": 2048, "temperature": 0, "chat_template_kwargs": {"thinking": True},
                "messages": [{"role": "user", "content": TRAIN}]}
        r = post_json(self.url, "/v1/chat/completions", body)
        return body, r, self._think_checks(r, "215")

    def _effort(self, extra):
        body = {"model": M, "max_tokens": 2048, "temperature": 0, "messages": [{"role": "user", "content": TRAIN}]}
        body.update(extra)
        return body, post_json(self.url, "/v1/chat/completions", body)

    def c_effort_float(self):
        body, r = self._effort({"reasoning_effort": 0.2})
        return body, r, self._think_checks(r)

    def c_effort_tier(self):
        body, r = self._effort({"reasoning_effort": "low"})
        return body, r, self._think_checks(r)

    def c_effort_kwargs(self):
        body, r = self._effort({"chat_template_kwargs": {"thinking": True, "reasoning_effort": 90}})
        return body, r, self._think_checks(r)

    def c_effort_int400(self):
        body, r = self._effort({"reasoning_effort": 30})
        return body, r, {"status_400": r["status"] == 400}

    def _tool_checks(self, names, cities):
        return {"three_calls": len(names) == 3, "names": sorted(names) == EXPECT_TOOLS,
                "cities": set(cities) == EXPECT_CITIES and len(cities) == 3}

    def c_tools(self):
        body = {"model": M, "max_tokens": 2048, "temperature": 0, "messages": [{"role": "user", "content": WEATHER}],
                "tools": TOOLS_CHAT}
        r = post_json(self.url, "/v1/chat/completions", body)
        ch = ((r["json"] or {}).get("choices") or [{}])[0]
        msg = ch.get("message") or {}
        calls = msg.get("tool_calls") or []
        names = [c.get("function", {}).get("name") for c in calls]
        args_ok = all(city_of(c.get("function", {}).get("arguments")) is not None for c in calls)
        cities = [city_of(c.get("function", {}).get("arguments")) for c in calls]
        checks = {"status_200": r["status"] == 200, "finish_tool_calls": ch.get("finish_reason") == "tool_calls",
                  "args_json": args_ok and bool(calls)}
        checks.update(self._tool_checks(names, cities))
        self.state["chat_tools"] = (body, msg)
        return body, r, checks

    def c_tools_followup(self):
        if "chat_tools" not in self.state:
            self.run_one("tools")
        first, msg = self.state["chat_tools"]
        calls = msg.get("tool_calls") or []
        assistant = {"role": "assistant", "content": msg.get("content") or "",
                     "tool_calls": [{"id": c["id"], "type": "function",
                                     "function": {"name": c["function"]["name"],
                                                  "arguments": c["function"]["arguments"]}} for c in calls]}
        tool_msgs = [{"role": "tool", "tool_call_id": c["id"],
                      "content": RESULTS.get(city_of(c["function"]["arguments"]), "{}")} for c in calls]
        body = dict(first, messages=first["messages"] + [assistant] + tool_msgs)
        r = post_json(self.url, "/v1/chat/completions", body)
        ch = ((r["json"] or {}).get("choices") or [{}])[0]
        checks = {"had_calls": bool(calls), "status_200": r["status"] == 200,
                  "content_nonempty": bool((ch.get("message") or {}).get("content")),
                  "finish_stop": ch.get("finish_reason") == "stop"}
        return body, r, checks

    def c_chat_image(self):
        body = {"model": M, "max_tokens": 256, "messages": [{"role": "user", "content": [
            {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64," + self.image_b64()}},
            {"type": "text", "text": PICTURE}]}]}
        r = post_json(self.url, "/v1/chat/completions", body)
        c = (((r["json"] or {}).get("choices") or [{}])[0].get("message") or {}).get("content") or ""
        return self._img_body(body), r, {"status_200": r["status"] == 200, "content_nonempty": bool(c),
                                         "mentions_carrot": has(c, "carrot")}

    def _img_body(self, body):
        s = json.dumps(body)
        return json.loads(s.replace(self.image_b64(), "<base64 of the test image>"))

    # ---- messages
    def _msg_blocks(self, r):
        return (r["json"] or {}).get("content") or []

    def c_msg(self):
        body = {"model": M, "max_tokens": 64, "temperature": 0, "messages": [{"role": "user", "content": PARIS}]}
        r = post_json(self.url, "/v1/messages", body)
        j = r["json"] or {}
        texts = [b.get("text") for b in self._msg_blocks(r) if b.get("type") == "text"]
        checks = {"status_200": r["status"] == 200, "text_is_Paris": any(strip_word(t) == "Paris" for t in texts),
                  "stop_end_turn": j.get("stop_reason") == "end_turn",
                  "input_tokens_16": (j.get("usage") or {}).get("input_tokens") == 16}
        return body, r, checks

    def c_msg_stream(self):
        body = {"model": M, "max_tokens": 64, "temperature": 0, "messages": [{"role": "user", "content": PARIS}],
                "stream": True}
        r = post_sse(self.url, "/v1/messages", body)
        types = [e["data"].get("type") if isinstance(e["data"], dict) else e["event"] for e in r["events"]]
        want = ["message_start", "content_block_start", "content_block_delta", "content_block_stop", "message_delta",
                "message_stop"]
        pos, ok = 0, True
        for w in want:  # each expected type appears, in this order
            try:
                pos = types.index(w, pos) + 1
            except ValueError:
                ok = False
                break
        text = "".join((e["data"].get("delta") or {}).get("text") or "" for e in r["events"]
                       if isinstance(e["data"], dict) and e["data"].get("type") == "content_block_delta")
        checks = {"status_200": r["status"] == 200, "event_order": ok, "text_has_Paris": "Paris" in text}
        return body, r, checks

    def c_msg_thinking(self):
        body = {"model": M, "max_tokens": 4096, "temperature": 0, "thinking": {"type": "enabled", "budget_tokens": 2048},
                "messages": [{"role": "user", "content": SUM}]}
        r = post_json(self.url, "/v1/messages", body)
        bl = self._msg_blocks(r)
        types = [b.get("type") for b in bl]
        ti = types.index("thinking") if "thinking" in types else -1
        xi = types.index("text") if "text" in types else -1
        checks = {"status_200": r["status"] == 200,
                  "thinking_nonempty": ti >= 0 and bool(bl[ti].get("thinking")),
                  "thinking_before_text": 0 <= ti < xi,
                  "text_has_43": xi >= 0 and "43" in (bl[xi].get("text") or "")}
        return body, r, checks

    def c_msg_tools(self):
        body = {"model": M, "max_tokens": 1024, "temperature": 0, "messages": [{"role": "user", "content": WEATHER}],
                "tools": TOOLS_MSG}
        r = post_json(self.url, "/v1/messages", body)
        j = r["json"] or {}
        uses = [b for b in self._msg_blocks(r) if b.get("type") == "tool_use"]
        checks = {"status_200": r["status"] == 200, "three_tool_use": len(uses) == 3,
                  "names": sorted(b.get("name") for b in uses) == EXPECT_TOOLS,
                  "stop_tool_use": j.get("stop_reason") == "tool_use"}
        self.state["msg_tools"] = (body, self._msg_blocks(r))
        return body, r, checks

    def c_msg_tools_followup(self):
        if "msg_tools" not in self.state:
            self.run_one("msg_tools")
        first, blocks = self.state["msg_tools"]
        uses = [b for b in blocks if b.get("type") == "tool_use"]
        results = [{"type": "tool_result", "tool_use_id": b["id"],
                    "content": RESULTS.get((b.get("input") or {}).get("city"), "{}")} for b in uses]
        body = dict(first, messages=first["messages"] + [{"role": "assistant", "content": blocks},
                                                         {"role": "user", "content": results}])
        r = post_json(self.url, "/v1/messages", body)
        j = r["json"] or {}
        texts = [b.get("text") for b in self._msg_blocks(r) if b.get("type") == "text"]
        checks = {"had_tool_use": bool(uses), "status_200": r["status"] == 200,
                  "stop_end_turn": j.get("stop_reason") == "end_turn", "text_nonempty": any(texts)}
        return body, r, checks

    def c_msg_image(self):
        body = {"model": M, "max_tokens": 256, "messages": [{"role": "user", "content": [
            {"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": self.image_b64()}},
            {"type": "text", "text": PICTURE}]}]}
        r = post_json(self.url, "/v1/messages", body)
        text = " ".join(b.get("text") or "" for b in self._msg_blocks(r) if b.get("type") == "text")
        return self._img_body(body), r, {"status_200": r["status"] == 200, "text_nonempty": bool(text.strip()),
                                         "mentions_carrot": has(text, "carrot")}

    def c_count_tokens(self):
        body = {"model": M, "temperature": 0, "messages": [{"role": "user", "content": PARIS}]}
        r = post_json(self.url, "/v1/messages/count_tokens", body)
        return body, r, {"status_200": r["status"] == 200,
                         "input_tokens_16": (r["json"] or {}).get("input_tokens") == 16}

    # ---- responses
    def _resp_text(self, j):
        out = []
        for it in (j or {}).get("output") or []:
            if it.get("type") == "message":
                for c in it.get("content") or []:
                    if c.get("type") == "output_text":
                        out.append(c.get("text") or "")
        return "".join(out)

    def c_resp(self):
        body = {"model": M, "max_output_tokens": 66, "temperature": 0, "input": PARIS}
        r = post_json(self.url, "/v1/responses", body)
        j = r["json"] or {}
        checks = {"status_200": r["status"] == 200, "completed": j.get("status") == "completed",
                  "text_is_Paris": strip_word(self._resp_text(j)) == "Paris",
                  "input_tokens_16": (j.get("usage") or {}).get("input_tokens") == 16}
        return body, r, checks

    def c_resp_stream(self):
        body = {"model": M, "max_output_tokens": 66, "temperature": 0, "input": PARIS, "stream": True}
        r = post_sse(self.url, "/v1/responses", body)
        types = [e["data"].get("type") if isinstance(e["data"], dict) else e["event"] for e in r["events"]]
        text = "".join(e["data"].get("delta") or "" for e in r["events"]
                       if isinstance(e["data"], dict) and e["data"].get("type") == "response.output_text.delta")
        checks = {"status_200": r["status"] == 200, "first_created": bool(types) and types[0] == "response.created",
                  "has_in_progress": "response.in_progress" in types,
                  "last_completed": bool(types) and types[-1] == "response.completed", "text_has_Paris": "Paris" in text}
        return body, r, checks

    def c_resp_reasoning(self):
        body = {"model": M, "max_output_tokens": 4096, "temperature": 0, "reasoning": {"effort": "high"}, "input": SUM}
        r = post_json(self.url, "/v1/responses", body)
        j = r["json"] or {}
        types = [it.get("type") for it in j.get("output") or []]
        ri = types.index("reasoning") if "reasoning" in types else -1
        mi = types.index("message") if "message" in types else -1
        checks = {"status_200": r["status"] == 200, "reasoning_before_message": 0 <= ri < mi,
                  "message_has_43": "43" in self._resp_text(j)}
        return body, r, checks

    def c_resp_tools(self):
        body = {"model": M, "max_output_tokens": 1026, "temperature": 0, "input": WEATHER, "tools": TOOLS_RESP}
        r = post_json(self.url, "/v1/responses", body)
        j = r["json"] or {}
        out = j.get("output") or []
        calls = [it for it in out if it.get("type") == "function_call"]
        checks = {"status_200": r["status"] == 200, "three_calls": len(calls) == 3,
                  "names": sorted(c.get("name") for c in calls) == EXPECT_TOOLS,
                  "no_message": not any(it.get("type") == "message" for it in out)}
        self.state["resp_tools"] = (body, out)
        return body, r, checks

    def c_resp_replay(self):
        if "resp_tools" not in self.state:
            self.run_one("resp_tools")
        first, out = self.state["resp_tools"]
        calls = [it for it in out if it.get("type") == "function_call"]
        items = [{"type": "message", "role": "user", "content": first["input"]}] + out + [
            {"type": "function_call_output", "call_id": c.get("call_id"),
             "output": RESULTS.get(city_of(c.get("arguments")), "{}")} for c in calls]
        body = dict(first, input=items)
        r = post_json(self.url, "/v1/responses", body)
        j = r["json"] or {}
        checks = {"had_calls": bool(calls), "status_200": r["status"] == 200, "completed": j.get("status") == "completed",
                  "message_text_nonempty": bool(self._resp_text(j).strip())}
        return body, r, checks

    def c_resp_image(self):
        body = {"model": M, "max_output_tokens": 258, "input": [{"type": "message", "role": "user", "content": [
            {"type": "input_image", "image_url": "data:image/jpeg;base64," + self.image_b64()},
            {"type": "input_text", "text": PICTURE}]}]}
        r = post_json(self.url, "/v1/responses", body)
        j = r["json"] or {}
        t = self._resp_text(j)
        return self._img_body(body), r, {"status_200": r["status"] == 200, "completed": j.get("status") == "completed",
                                         "text_nonempty": bool(t.strip()), "mentions_carrot": has(t, "carrot")}

    # ---- Python SDK examples
    def _sdk(self, name):
        mod = __import__(name)
        v = getattr(mod, "__version__", None)
        if v != SDK_VERSIONS[name] and not self.a.any_sdk_version:
            raise RuntimeError(f"{name} SDK {v}, the README tested {SDK_VERSIONS[name]} (use --any-sdk-version)")
        return mod, v

    def c_py_chat(self):
        openai, v = self._sdk("openai")
        client = openai.OpenAI(base_url=self.url + "/v1", api_key="EMPTY")
        t0 = now()
        r = client.chat.completions.create(
            model=M, max_tokens=2048, temperature=0, extra_body={"chat_template_kwargs": {"thinking": True}},
            messages=[{"role": "user", "content": "How many prime numbers are there below 30?"}])
        msg = r.choices[0].message
        rc = getattr(msg, "reasoning_content", None)
        if rc is None and getattr(msg, "model_extra", None):
            rc = msg.model_extra.get("reasoning_content")
        rec = {"sdk": f"openai {v}", "t_start": t0, "t_end": now(), "reasoning_content": rc, "content": msg.content}
        return "README Step 7 Python example", rec, {"reasoning_nonempty": bool(rc),
                                                     "content_has_10": "10" in (msg.content or "")}

    def c_py_msg(self):
        anthropic, v = self._sdk("anthropic")
        client = anthropic.Anthropic(base_url=self.url, api_key="EMPTY")
        t0 = now()
        m = client.messages.create(
            model=M, max_tokens=4096, extra_body={"temperature": 0}, thinking={"type": "enabled", "budget_tokens": 2048},
            messages=[{"role": "user", "content": SUM}])
        blocks = [(b.type, b.thinking if b.type == "thinking" else getattr(b, "text", None)) for b in m.content]
        parts = []
        with client.messages.stream(model=M, max_tokens=64,
                                    messages=[{"role": "user", "content": "Name three rivers in China."}]) as stream:
            for text in stream.text_stream:
                parts.append(text)
        rec = {"sdk": f"anthropic {v}", "t_start": t0, "t_end": now(), "blocks": blocks, "stream_text": "".join(parts)}
        checks = {"thinking_nonempty": any(t == "thinking" and s for t, s in blocks),
                  "text_has_43": any(t == "text" and "43" in (s or "") for t, s in blocks),
                  "stream_nonempty": bool("".join(parts).strip())}
        return "README Messages Python example", rec, checks

    def c_py_resp(self):
        openai, v = self._sdk("openai")
        client = openai.OpenAI(base_url=self.url + "/v1", api_key="EMPTY")
        t0 = now()
        r = client.responses.create(model=M, max_output_tokens=4096, temperature=0, reasoning={"effort": "high"},
                                    input=SUM)
        types = [item.type for item in r.output]
        parts = []
        stream = client.responses.create(model=M, max_output_tokens=66, stream=True,
                                         input="Name three rivers in China.")
        for event in stream:
            if event.type == "response.output_text.delta":
                parts.append(event.delta)
        rec = {"sdk": f"openai {v}", "t_start": t0, "t_end": now(), "output_types": types,
               "output_text": r.output_text, "stream_text": "".join(parts)}
        checks = {"types_reasoning_message": types == ["reasoning", "message"], "text_has_43": "43" in r.output_text,
                  "stream_nonempty": bool("".join(parts).strip())}
        return "README Responses Python example", rec, checks

    def run_one(self, cid):
        if cid in self.results:
            return self.results[cid]
        t0 = now()
        try:
            body, r, checks = getattr(self, "c_" + cid)()
            res = {"request": body, "response": r, "checks": checks, "ok": all(checks.values())}
        except Exception as e:
            res = {"error": f"{type(e).__name__}: {e}", "checks": {}, "ok": False}
        res["t_start"], res["t_end"] = t0, now()
        self.results[cid] = res
        bad = [k for k, v in res["checks"].items() if not v]
        print(f"{cid:20s} {'OK' if res['ok'] else 'FAILED'} {res.get('error') or ''} {' '.join(bad)}", flush=True)
        return res


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", required=True)
    ap.add_argument("--image", required=True, help="the checkpoint's inference/examples/images/carrots.jpeg")
    ap.add_argument("--image-sha256", default=CARROTS_SHA256)
    ap.add_argument("--out", required=True)
    ap.add_argument("--only", help="comma-separated case ids (default: all, in README order)")
    ap.add_argument("--any-sdk-version", action="store_true")
    a = ap.parse_args()
    ids = a.only.split(",") if a.only else ORDER
    unknown = [i for i in ids if i not in ORDER]
    if unknown:
        print("unknown case ids:", unknown, "known:", ORDER)
        return 2
    run = Runner(a)
    t0 = now()
    for cid in ids:
        run.run_one(cid)
    bad = [i for i in ids if not run.results[i]["ok"]]
    rec = {"url": a.url, "t_start": t0, "t_end": now(), "cases": ids,
           "results": {i: run.results[i] for i in ids},
           "extra_runs": {i: v for i, v in run.results.items() if i not in ids},
           "passed": len(ids) - len(bad), "failed": bad, "verdict": "OK" if not bad else "FAILED"}
    write_json(os.path.join(a.out, "readme_examples.json"), rec)
    if bad:
        print("README_EXAMPLES_FAILED", ",".join(bad))
        return 1
    print(f"README_EXAMPLES_OK {len(ids)}/{len(ids)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
