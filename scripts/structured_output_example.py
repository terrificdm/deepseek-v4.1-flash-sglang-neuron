#!/usr/bin/env python3
"""structured_output_example.py: structured output done by the client, for a server that does not constrain the
output itself (on this deployment response_format with a JSON schema, tool_choice "required" and a named function in
tool_choice return HTTP 400).

Two techniques over /v1/chat/completions, with the openai package only (pydantic comes with it):
  json  the JSON schema of a pydantic model goes into the system prompt; the reply, without a code fence if there is
        one, is checked with model_validate_json; a reply that fails goes back to the model together with the
        validation error; at most 3 tries
  tool  instead of tool_choice "required": tool_choice "auto" and a system prompt saying that one of the tools must
        be called; a reply without tool_calls gets a user message asking for the tool call; at most 3 tries

Usage:
  python3 structured_output_example.py --url http://<balancer>:8000 [--model NAME] [--cases N] [--out FILE]
Runs the first N (default and at most 10) built-in cases of each part, prints one line per case (first try ok or
not, tries used) and exits 0 when every case succeeded within 3 tries, 1 otherwise. --out writes the per-case results
as JSON. The client does not retry failed HTTP requests (max_retries=0): a server error fails its case.
"""
import argparse
import os
import platform
import sys
import time

# --- tutorial:start ---
import json
import re

from openai import OpenAI
from pydantic import BaseModel, ValidationError

MAX_ATTEMPTS = 3
FENCE = re.compile(r"^\s*`{3}[a-zA-Z]*\s*\n(.*?)\n\s*`{3}\s*$", re.DOTALL)  # a reply wrapped in a code fence


def ask_json(client: OpenAI, model: str, schema: type[BaseModel], prompt: str):
    """Returns (an instance of schema, or None after MAX_ATTEMPTS failed tries; the number of tries used)."""
    messages = [
        {"role": "system", "content": "Reply with one JSON object that matches this JSON schema and nothing else "
                                      "(no explanation):\n" + json.dumps(schema.model_json_schema())},
        {"role": "user", "content": prompt},
    ]
    for attempt in range(1, MAX_ATTEMPTS + 1):
        r = client.chat.completions.create(model=model, messages=messages, max_tokens=1024)
        text = r.choices[0].message.content or ""
        fenced = FENCE.match(text)
        try:
            return schema.model_validate_json(fenced.group(1) if fenced else text), attempt
        except ValidationError as e:
            messages += [{"role": "assistant", "content": text},
                         {"role": "user", "content": f"That reply does not match the schema:\n{e}\n"
                                                      "Reply again with only the corrected JSON object."}]
    return None, MAX_ATTEMPTS


def ask_tool_call(client: OpenAI, model: str, tools: list, prompt: str):
    """Returns (the tool calls of the reply, or None after MAX_ATTEMPTS tries without one; the number of tries)."""
    messages = [
        {"role": "system", "content": "You must call one of the tools below. Do not answer directly."},
        {"role": "user", "content": prompt},
    ]
    for attempt in range(1, MAX_ATTEMPTS + 1):
        r = client.chat.completions.create(model=model, messages=messages, tools=tools, tool_choice="auto",
                                           max_tokens=1024)
        message = r.choices[0].message
        if message.tool_calls:
            return message.tool_calls, attempt
        messages += [{"role": "assistant", "content": message.content or ""},
                     {"role": "user", "content": "Please call one of the tools."}]
    return None, MAX_ATTEMPTS
# --- tutorial:end ---
# (no line of the tutorial part may start with "#": the tutorial check would read it as a Markdown heading)


from pydantic import Field  # noqa: E402

ENDPOINT = "/v1/chat/completions"
MODEL = "deepseek-ai/DeepSeek-V4.1-Flash"
CASES_PER_PART = 10


class Person(BaseModel):
    name: str
    age: int
    city: str


class Order(BaseModel):
    item: str
    quantity: int
    unit_price: float
    currency: str = Field(description="ISO 4217 code, for example USD")


class Meeting(BaseModel):
    title: str
    date: str = Field(pattern=r"^\d{4}-\d{2}-\d{2}$", description="YYYY-MM-DD")
    attendees: list[str]


JSON_CASES = [
    ("person_architect", Person, "Extract the person: Maria Lopez is a 34-year-old architect who lives in Madrid."),
    ("person_noodles", Person, "Extract the person: Born 52 years ago, Kenji Watanabe still runs the noodle shop he "
                               "opened in Osaka."),
    ("person_quote", Person, "Extract the person: \"I'm Amara Okafor, I'm 27, and I moved to Lagos last spring,\" "
                             "she said."),
    ("person_coach", Person, "Extract the person: The new coach, Lukas Becker (41), will live in Hamburg during the "
                             "season."),
    ("order_keyboards", Order, "Extract the order: Please send me 3 mechanical keyboards at 89.50 US dollars each."),
    ("order_tea", Order, "Extract the order: We would like twelve boxes of green tea; the price is 4.20 euros per "
                         "box."),
    ("order_tickets", Order, "Extract the order: Two concert tickets, please. They cost 350 yuan per ticket."),
    ("meeting_budget", Meeting, "Extract the meeting: The budget review with Anna, Ben and Chloe is on 14 March "
                                "2027."),
    ("meeting_kickoff", Meeting, "Extract the meeting: Kickoff for Project Atlas on 2027-02-01; attendees: Wang Lei "
                                 "and Priya Shah."),
    ("meeting_planning", Meeting, "Extract the meeting: Let's do the quarterly planning on January 20, 2027. Only Tom "
                                  "and Sara will be there."),
]


def function(name, description, properties, required):
    return {"type": "function", "function": {"name": name, "description": description, "parameters": {
        "type": "object", "properties": properties, "required": required}}}


TOOLS = [
    function("get_weather", "Get the current weather of a city.",
             {"city": {"type": "string"}, "unit": {"type": "string", "enum": ["celsius", "fahrenheit"]}}, ["city"]),
    function("get_local_time", "Get the current local time of a city.", {"city": {"type": "string"}}, ["city"]),
    function("convert_currency", "Convert an amount of money from one currency to another at today's rate.",
             {"amount": {"type": "number"}, "from_currency": {"type": "string"}, "to_currency": {"type": "string"}},
             ["amount", "from_currency", "to_currency"]),
]

TOOL_CASES = [
    ("weather_paris", "What is the weather like in Paris today?"),
    ("weather_london_rain", "Is it raining in London right now?"),
    ("time_sydney", "What time is it in Sydney?"),
    ("convert_usd_eur", "How much is 250 US dollars in euros?"),
    ("convert_jpy_cny", "Convert 1,000 Japanese yen to Chinese yuan."),
    ("weather_tokyo_coat", "I am flying to Tokyo tomorrow. Should I bring a coat?"),
    ("time_new_york_call", "Is this a good moment to phone my colleague in New York?"),
    ("convert_eur_gbp", "What are 120 euros in British pounds?"),
    ("weather_beijing_f", "Tell me the temperature in Beijing in Fahrenheit."),
    ("time_cairo_daylight", "Is it daytime in Cairo now?"),
]


def run_case(fn):
    t0 = time.time()
    try:
        value, attempts = fn()
    except Exception as e:  # an HTTP or connection error: the case fails (the client does not retry)
        return {"ok": False, "attempts": None, "first_try_ok": False, "error": f"{type(e).__name__}: {e}"[:2000],
                "seconds": round(time.time() - t0, 3)}
    rec = {"ok": value is not None, "attempts": attempts, "first_try_ok": value is not None and attempts == 1,
           "seconds": round(time.time() - t0, 3)}
    if value is None:
        rec["result"] = None
    elif isinstance(value, BaseModel):
        rec["result"] = value.model_dump()
    else:
        rec["result"] = [{"name": c.function.name, "arguments": c.function.arguments} for c in value]
    return rec


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--url", required=True, help="the balancer, for example http://127.0.0.1:8000")
    ap.add_argument("--model", default=MODEL)
    ap.add_argument("--cases", type=int, default=CASES_PER_PART, help=f"cases per part, 1-{CASES_PER_PART}")
    ap.add_argument("--out", help="write the results as JSON to this file")
    a = ap.parse_args()
    if not 1 <= a.cases <= CASES_PER_PART:
        ap.error(f"--cases must be between 1 and {CASES_PER_PART}")
    import openai
    client = OpenAI(base_url=a.url.rstrip("/") + "/v1", api_key="EMPTY", max_retries=0, timeout=600)
    t0 = time.time()
    parts = {"json": {"cases": []}, "tool": {"cases": []}}
    for cid, schema, prompt in JSON_CASES[:a.cases]:
        rec = dict(id=cid, schema=schema.__name__, **run_case(lambda: ask_json(client, a.model, schema, prompt)))
        parts["json"]["cases"].append(rec)
    for cid, prompt in TOOL_CASES[:a.cases]:
        rec = dict(id=cid, **run_case(lambda: ask_tool_call(client, a.model, TOOLS, prompt)))
        parts["tool"]["cases"].append(rec)
    ok = True
    for name, p in parts.items():
        for r in p["cases"]:
            ok = ok and r["ok"]
            print(f"{name} {r['id']}: {'ok' if r['ok'] else 'FAILED'} first_try={r['first_try_ok']} "
                  f"attempts={r['attempts']}" + (f" error={r['error'][:200]}" if "error" in r else ""), flush=True)
    summary = {n: f"{sum(r['ok'] for r in p['cases'])}/{len(p['cases'])} ok, "
                  f"{sum(r['first_try_ok'] for r in p['cases'])} on the first try" for n, p in parts.items()}
    res = {"url": a.url, "model": a.model, "endpoint": ENDPOINT, "max_attempts": MAX_ATTEMPTS,
           "cases_per_part": a.cases, "ok": ok, "summary": summary, "parts": parts,
           "elapsed_s": round(time.time() - t0, 3),
           "client": {"openai": openai.__version__, "openai_path": openai.__file__,
                      "python": platform.python_version()}}
    if a.out:
        os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
        with open(a.out, "w") as f:
            json.dump(res, f, indent=1, ensure_ascii=False)
    print(("STRUCTURED_OK " if ok else "STRUCTURED_FAILED ") + "; ".join(f"{n}: {s}" for n, s in summary.items()))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
