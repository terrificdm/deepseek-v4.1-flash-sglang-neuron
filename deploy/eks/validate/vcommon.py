"""vcommon.py: small stdlib helpers shared by the validation scripts (HTTP, SSE, evidence files)."""
import hashlib
import http.client
import json
import os
import time
import urllib.parse


def now():
    return time.time()


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def _conn(url, timeout):
    u = urllib.parse.urlparse(url)
    cls = http.client.HTTPSConnection if u.scheme == "https" else http.client.HTTPConnection
    return cls(u.hostname, u.port or (443 if u.scheme == "https" else 80), timeout=timeout), u.path.rstrip("/")


def post_json(url, path, body, timeout=900, headers=None):
    """POST a JSON body (extra request `headers` optional); returns {status, json (or None), text, t_start, t_headers,
    t_end} (wall clock) and m_start, m_headers, m_end (monotonic clock, for durations)."""
    c, base = _conn(url, timeout)
    t0 = now()
    rec = {"status": None, "json": None, "text": "", "t_start": t0, "m_start": time.monotonic()}
    try:
        c.request("POST", base + path, body=json.dumps(body), headers={"Content-Type": "application/json", **(headers or {})})
        r = c.getresponse()
        rec["t_headers"] = now()
        rec["m_headers"] = time.monotonic()
        rec["status"] = r.status
        raw = r.read().decode("utf-8", "replace")
        rec["text"] = raw
        try:
            rec["json"] = json.loads(raw)
        except ValueError:
            pass
    except Exception as e:  # connection error, timeout: recorded, judged by the caller
        rec["error"] = f"{type(e).__name__}: {e}"
    finally:
        rec["t_end"] = now()
        rec["m_end"] = time.monotonic()
        c.close()
    return rec


def get(url, path, timeout=60):
    c, base = _conn(url, timeout)
    try:
        c.request("GET", base + path)
        r = c.getresponse()
        return r.status, r.read().decode("utf-8", "replace")
    except Exception as e:
        return None, f"{type(e).__name__}: {e}"
    finally:
        c.close()


def post_sse(url, path, body, timeout=900, stop=None, headers=None):
    """POST a streaming request and read the SSE events. stop(events) -> True closes the connection early (a client
    disconnect). Returns {status, events: [{t, event, data}], done (a [DONE] line or the stream ended normally),
    closed_early, t_start, t_end, error}."""
    c, base = _conn(url, timeout)
    t0 = now()
    rec = {"status": None, "events": [], "done": False, "closed_early": False, "t_start": t0, "m_start": time.monotonic()}
    try:
        c.request("POST", base + path, body=json.dumps(body), headers={"Content-Type": "application/json",
                                                                        "Accept": "text/event-stream", **(headers or {})})
        r = c.getresponse()
        rec["status"] = r.status
        if r.status != 200:
            rec["text"] = r.read().decode("utf-8", "replace")
            return rec
        ev = None
        while True:
            line = r.readline()
            if not line:
                rec["done"] = rec["done"] or bool(rec["events"])
                break
            line = line.decode("utf-8", "replace").rstrip("\r\n")
            if line.startswith("event:"):
                ev = line[6:].strip()
            elif line.startswith("data:"):
                data = line[5:].strip()
                if data == "[DONE]":
                    rec["done"] = True
                    rec["events"].append({"t": now(), "m": time.monotonic(), "event": ev, "data": "[DONE]"})
                    break
                try:
                    d = json.loads(data)
                except ValueError:
                    d = data
                rec["events"].append({"t": now(), "m": time.monotonic(), "event": ev, "data": d})
                ev = None
                if stop and stop(rec["events"]):
                    rec["closed_early"] = True
                    rec["t_close"] = now()
                    rec["m_close"] = time.monotonic()
                    try:
                        c.sock.shutdown(2)
                    except OSError:
                        pass
                    break
    except Exception as e:
        rec["error"] = f"{type(e).__name__}: {e}"
    finally:
        rec["t_end"] = now()
        rec["m_end"] = time.monotonic()
        c.close()
    return rec


def chat_text(events):
    """Concatenated choices[0].delta.content of chat SSE events."""
    out = []
    for e in events:
        d = e["data"]
        if isinstance(d, dict):
            for ch in d.get("choices") or []:
                out.append((ch.get("delta") or {}).get("content") or "")
    return "".join(out)


def chat_finish(events):
    f = None
    for e in events:
        d = e["data"]
        if isinstance(d, dict):
            for ch in d.get("choices") or []:
                f = ch.get("finish_reason") or f
    return f


def chat_usage(events):
    u = None
    for e in events:
        d = e["data"]
        if isinstance(d, dict) and d.get("usage"):
            u = d["usage"]
    return u


def write_json(path, obj):
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(obj, f, indent=1, default=str)
        f.write("\n")
    os.replace(tmp, path)


def read_npy_int(path):
    """Reads a 1-D little-endian int64/int32 .npy file without numpy."""
    import struct
    with open(path, "rb") as f:
        if f.read(6) != b"\x93NUMPY":
            raise ValueError(f"{path}: not a .npy file")
        major = f.read(2)[0]
        hlen = struct.unpack("<H" if major == 1 else "<I", f.read(2 if major == 1 else 4))[0]
        header = f.read(hlen).decode("latin1")
        import ast
        h = ast.literal_eval(header)
        if h.get("fortran_order") or len(h["shape"]) != 1:
            raise ValueError(f"{path}: expected a 1-D C-order array, got {h}")
        code = {"<i8": "q", "<i4": "i", "<u4": "I", "<u8": "Q"}.get(h["descr"])
        if not code:
            raise ValueError(f"{path}: unsupported dtype {h['descr']}")
        n = h["shape"][0]
        data = f.read()
        return list(struct.unpack("<%d%s" % (n, code), data[: n * struct.calcsize(code)]))
