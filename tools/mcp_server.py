#!/usr/bin/env python3
"""Callgrep MCP server (stdio).

Lets coding tools (Claude Code, Antigravity, Cursor, ...) list your recorded
calls, read their transcripts, search them by keyword or by meaning, and ask to
delete a call. It never deletes anything itself: a delete request only shows a
confirmation in the Callgrep app, and the app moves the files to the Trash
if you say yes. Standard library only, Python 3.9+.

Recordings folder, first match wins:
  1. CALLGREP_DIR environment variable
  2. the folder set in Callgrep's Settings (read with `defaults`)
  3. ~/Movies/Call Recordings
"""

import json
import os
import re
import subprocess
import sys
import time
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import call_index  # noqa: E402  (semantic search index, same folder)

SERVER_NAME = "callgrep"
SERVER_VERSION = "0.2.0"
SUPPORTED_PROTOCOLS = ["2025-06-18", "2025-03-26", "2024-11-05"]
BUNDLE_ID = "com.raynoxis.callrecorder"

SUFFIXES = [
    (".meta.json", "meta"),
    (".transcribe.log", "log"),
    (".transcript.json", "transcript_json"),
    (".transcript.md", "transcript_md"),
    (" - my mic.m4a", "mic_audio"),
    (" - call audio.m4a", "call_audio"),
    (".mov", "video"),
]
NAME_DATE = re.compile(r"Call (\d{4}-\d{2}-\d{2}) at (\d{2})\.(\d{2})\.(\d{2})")


def log(message):
    sys.stderr.write("[callgrep-mcp] %s\n" % message)
    sys.stderr.flush()


DELETE_DIR = os.path.join(call_index.APP_SUPPORT, "delete-requests")
DELETE_WAIT_SECONDS = int(os.environ.get("CALLGREP_DELETE_WAIT", "90"))


def recordings_dir():
    env = os.environ.get("CALLGREP_DIR")
    if env:
        return os.path.expanduser(env)
    config = call_index.load_config()
    if config.get("recordingsFolder"):
        return config["recordingsFolder"]
    try:
        out = subprocess.run(["defaults", "read", BUNDLE_ID, "saveFolderPath"],
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=5)
        value = out.stdout.decode("utf-8").strip()
        if out.returncode == 0 and value:
            return value
    except (OSError, subprocess.SubprocessError):
        pass
    return os.path.expanduser("~/Movies/Call Recordings")


# ---------------------------------------------------------------- data

def scan_calls(folder):
    """Group the files in the folder by call name."""
    calls = {}
    try:
        names = os.listdir(folder)
    except OSError:
        return []
    for filename in names:
        for suffix, kind in SUFFIXES:
            if filename.endswith(suffix):
                name = filename[: -len(suffix)]
                entry = calls.setdefault(name, {"name": name, "files": {}})
                entry["files"][kind] = os.path.join(folder, filename)
                break
    result = []
    for entry in calls.values():
        if not set(entry["files"]) - {"meta", "log"}:
            continue  # leftovers of a deleted call
        match = NAME_DATE.search(entry["name"])
        entry["started"] = ("%sT%s:%s:%s" % match.groups()) if match else None
        entry["has_transcript"] = "transcript_json" in entry["files"] or "transcript_md" in entry["files"]
        meta = call_index.read_meta(folder, entry["name"])
        entry["client"] = meta.get("client") or None
        entry["title"] = meta.get("title") or None
        try:
            entry["modified"] = max(os.path.getmtime(p) for p in entry["files"].values())
        except OSError:
            entry["modified"] = 0
        result.append(entry)
    result.sort(key=lambda e: (e["started"] or "", e["modified"]), reverse=True)
    return result


def load_transcript(entry):
    path = entry["files"].get("transcript_json")
    if not path:
        return None
    with open(path, "r", encoding="utf-8") as fh:
        return json.load(fh)


def filter_client(calls, client):
    if not client:
        return calls
    wanted = client.strip().lower()
    return [e for e in calls if (e.get("client") or "").lower() == wanted]


def find_call(calls, ref):
    if not calls:
        raise ToolError("No recordings found in %s." % recordings_dir())
    if not ref or ref.lower() == "latest":
        return calls[0]
    for entry in calls:
        if entry["name"] == ref:
            return entry
    matches = [e for e in calls if ref.lower() in e["name"].lower()]
    if len(matches) == 1:
        return matches[0]
    if not matches:
        raise ToolError("No call matches '%s'. Use list_calls to see names." % ref)
    raise ToolError("'%s' matches %d calls: %s" % (ref, len(matches), ", ".join(e["name"] for e in matches[:10])))


def fmt_time(seconds):
    seconds = max(0, int(seconds))
    return "%02d:%02d:%02d" % (seconds // 3600, (seconds % 3600) // 60, seconds % 60)


# ---------------------------------------------------------------- tools

class ToolError(Exception):
    pass


def tool_list_calls(args):
    limit = int(args.get("limit") or 20)
    calls = filter_client(scan_calls(recordings_dir()), args.get("client"))
    out = []
    for entry in calls[:limit]:
        item = {
            "name": entry["name"],
            "client": entry["client"],
            "title": entry["title"],
            "started": entry["started"],
            "has_transcript": entry["has_transcript"],
            "files": entry["files"],
        }
        doc = None
        try:
            doc = load_transcript(entry)
        except (OSError, ValueError):
            pass
        if doc:
            item["duration"] = fmt_time(doc.get("duration_seconds", 0))
            item["speakers"] = doc.get("speakers", [])
        out.append(item)
    return json.dumps({"folder": recordings_dir(), "count": len(calls), "calls": out}, indent=2, ensure_ascii=False)


def tool_get_transcript(args):
    entry = find_call(filter_client(scan_calls(recordings_dir()), args.get("client")), args.get("call", "latest"))
    fmt = args.get("format", "markdown")
    if not entry["has_transcript"]:
        raise ToolError("'%s' has no transcript yet. It may still be transcribing, or transcription failed "
                        "(see the .transcribe.log file next to the recording)." % entry["name"])
    if fmt == "json":
        doc = load_transcript(entry)
        if doc is None:
            raise ToolError("Only a Markdown transcript exists for '%s'." % entry["name"])
        return json.dumps(doc, indent=2, ensure_ascii=False)
    path = entry["files"].get("transcript_md")
    if path:
        with open(path, "r", encoding="utf-8") as fh:
            return fh.read()
    doc = load_transcript(entry)
    return "\n".join("[%s] %s: %s" % (fmt_time(s["start"]), s["speaker"], s["text"]) for s in doc.get("segments", []))


def tool_search_transcripts(args):
    query = (args.get("query") or "").strip()
    if not query:
        raise ToolError("query is required.")
    limit = int(args.get("limit") or 20)
    words = query.lower().split()
    hits = []
    for entry in filter_client(scan_calls(recordings_dir()), args.get("client")):
        try:
            doc = load_transcript(entry)
        except (OSError, ValueError):
            continue
        if not doc:
            continue
        for seg in doc.get("segments", []):
            text = seg.get("text", "")
            if all(w in text.lower() for w in words):
                hits.append({"call": entry["name"], "time": fmt_time(seg.get("start", 0)),
                             "speaker": seg.get("speaker"), "text": text})
                if len(hits) >= limit:
                    return json.dumps({"query": query, "hits": hits}, indent=2, ensure_ascii=False)
    return json.dumps({"query": query, "hits": hits}, indent=2, ensure_ascii=False)


def tool_get_bookmarks(args):
    """Bookmarks with the transcript around each one."""
    window = float(args.get("context_seconds") or 60)
    calls = filter_client(scan_calls(recordings_dir()), args.get("client"))
    if args.get("call"):
        calls = [find_call(calls, args["call"])]
    else:
        calls = calls[: int(args.get("limit") or 10)]
    out = []
    for entry in calls:
        marks = call_index.read_meta(recordings_dir(), entry["name"]).get("bookmarks") or []
        if not marks:
            continue
        try:
            doc = load_transcript(entry) or {}
        except (OSError, ValueError):
            doc = {}
        segments = doc.get("segments", [])
        for mark in sorted(marks, key=lambda b: b.get("t", 0)):
            t = float(mark.get("t", 0))
            around = [s for s in segments if s.get("end", 0) >= t - window and s.get("start", 0) <= t + window / 2]
            out.append({
                "call": entry["name"],
                "client": entry["client"],
                "time": fmt_time(t),
                "label": mark.get("label") or None,
                "note": mark.get("note") or None,
                "transcript_around": "\n".join("[%s] %s: %s" % (fmt_time(s["start"]), s["speaker"], s["text"]) for s in around)
                                     or "(no transcript yet)",
            })
    return json.dumps({"bookmarks": out}, indent=2, ensure_ascii=False)


def tool_list_clients(args):
    counts = {}
    untagged = 0
    for entry in scan_calls(recordings_dir()):
        if entry["client"]:
            counts[entry["client"]] = counts.get(entry["client"], 0) + 1
        else:
            untagged += 1
    configured = [c.get("name") for c in call_index.load_config().get("clients", []) if c.get("name")]
    for name in configured:
        counts.setdefault(name, 0)
    clients = [{"client": k, "calls": v} for k, v in sorted(counts.items(), key=lambda kv: kv[0].lower())]
    return json.dumps({"clients": clients, "untagged_calls": untagged}, indent=2, ensure_ascii=False)


def tool_search_calls(args):
    query = (args.get("query") or "").strip()
    if not query:
        raise ToolError("query is required.")
    limit = int(args.get("limit") or 8)
    try:
        embedder = call_index.Embedder()
        db = call_index.open_db()
        only = None
        if args.get("client"):
            only = call_index.calls_for_client(recordings_dir(), args["client"])
            if not only:
                raise ToolError("No transcribed calls are tagged with client '%s'. Use list_clients." % args["client"])
        with embedder.session():  # a local model is started once for both steps, then stopped
            call_index.sync(embedder, folder=recordings_dir(), db=db)  # picks up any new transcripts first
            hits = call_index.search(query, embedder, limit=limit, call=args.get("call"), db=db, only_calls=only)
    except call_index.IndexError_ as err:
        raise ToolError("Search index problem: %s" % err)
    return json.dumps({"query": query, "provider": embedder.tag, "results": hits}, indent=2, ensure_ascii=False)


def _delete_paths(request_id):
    if not re.fullmatch(r"[0-9a-f]{32}", request_id or ""):
        raise ToolError("Unknown request id.")
    return (os.path.join(DELETE_DIR, request_id + ".json"),
            os.path.join(DELETE_DIR, request_id + ".result.json"))


def _read_result(request_id):
    _, result_path = _delete_paths(request_id)
    try:
        with open(result_path, "r", encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return None


def tool_request_delete_call(args):
    ref = (args.get("call") or "").strip()
    if not ref or ref.lower() == "latest":
        raise ToolError("Name the call to delete exactly (use list_calls); 'latest' is not accepted for deletes.")
    entry = find_call(scan_calls(recordings_dir()), ref)
    os.makedirs(DELETE_DIR, exist_ok=True)
    request_id = uuid.uuid4().hex
    request_path, _ = _delete_paths(request_id)
    request = {
        "id": request_id,
        "call": entry["name"],
        "reason": (args.get("reason") or "")[:300],
        "requested_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
    }
    tmp = request_path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(request, fh, ensure_ascii=False, indent=2)
    os.replace(tmp, request_path)  # the app only sees complete files

    deadline = time.time() + DELETE_WAIT_SECONDS
    while time.time() < deadline:
        result = _read_result(request_id)
        if result:
            return json.dumps(dict(result, request_id=request_id, call=entry["name"]), indent=2, ensure_ascii=False)
        time.sleep(1)
    return json.dumps({
        "request_id": request_id, "call": entry["name"], "status": "pending",
        "message": "Waiting for the user to confirm in the Callgrep app. Nothing has been deleted. "
                   "Check again later with delete_request_status.",
    }, indent=2)


def tool_delete_request_status(args):
    request_id = args.get("request_id", "")
    request_path, _ = _delete_paths(request_id)
    result = _read_result(request_id)
    if result:
        return json.dumps(dict(result, request_id=request_id), indent=2, ensure_ascii=False)
    if os.path.exists(request_path):
        return json.dumps({"request_id": request_id, "status": "pending"})
    raise ToolError("No delete request with that id.")


TOOLS = {
    "list_clients": {
        "fn": tool_list_clients,
        "description": "List the client/project tags used on calls, with how many calls each has.",
        "inputSchema": {"type": "object", "properties": {}},
    },
    "get_bookmarks": {
        "fn": tool_get_bookmarks,
        "description": "Moments the user bookmarked during calls (with label/note such as 'bug' or 'new feature') and "
                       "the transcript around each. Check these first: they mark what the user found important.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "call": {"type": "string", "description": "Optional: one call (name, part of it, or 'latest')."},
                "client": {"type": "string", "description": "Optional: only calls tagged with this client (see list_clients)."},
                "limit": {"type": "integer", "description": "How many recent calls to look through (default 10)."},
                "context_seconds": {"type": "number", "description": "Transcript before each bookmark (default 60)."},
            },
        },
    },
    "list_calls": {
        "fn": tool_list_calls,
        "description": "List recorded calls, newest first, with client tag, meeting title, files, length, speakers and whether a transcript exists. Filter by client.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "limit": {"type": "integer", "description": "How many calls to return (default 20)."},
                "client": {"type": "string", "description": "Optional: only calls tagged with this client (see list_clients)."},
            },
        },
    },
    "get_transcript": {
        "fn": tool_get_transcript,
        "description": "Get the transcript of one call, with timestamps, who said what, and the user's bookmarks "
                       "listed at the top. Use call='latest' for the most recent call.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "call": {"type": "string", "description": "Call name from list_calls, part of it, or 'latest'."},
                "format": {"type": "string", "enum": ["markdown", "json"], "description": "Default markdown."},
                "client": {"type": "string", "description": "Optional: only calls tagged with this client (see list_clients)."},
            },
        },
    },
    "search_calls": {
        "fn": tool_search_calls,
        "description": "Semantic search across all calls: ask a question in plain language and get the most "
                       "relevant transcript passages, each with its call name, time range and speakers.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": {"type": "string", "description": "A question or topic, e.g. 'what did we agree on pricing?'"},
                "limit": {"type": "integer", "description": "Maximum passages (default 8)."},
                "call": {"type": "string", "description": "Optional: only search calls whose name contains this."},
                "client": {"type": "string", "description": "Optional: only calls tagged with this client (see list_clients)."},
            },
            "required": ["query"],
        },
    },
    "request_delete_call": {
        "fn": tool_request_delete_call,
        "description": "Ask to delete one call (video, audio files, transcript and its search index entries). "
                       "Nothing is deleted unless the user confirms in the Callgrep app; confirmed files go "
                       "to the macOS Trash. Waits up to 90 seconds for the answer.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "call": {"type": "string", "description": "The exact call name from list_calls."},
                "reason": {"type": "string", "description": "Short reason shown to the user in the prompt."},
            },
            "required": ["call"],
        },
    },
    "delete_request_status": {
        "fn": tool_delete_request_status,
        "description": "Check whether the user confirmed or declined an earlier delete request.",
        "inputSchema": {
            "type": "object",
            "properties": {"request_id": {"type": "string"}},
            "required": ["request_id"],
        },
    },
    "search_transcripts": {
        "fn": tool_search_transcripts,
        "description": "Search every call transcript for lines containing all the given words.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": {"type": "string", "description": "Words to look for."},
                "limit": {"type": "integer", "description": "Maximum hits (default 20)."},
                "client": {"type": "string", "description": "Optional: only calls tagged with this client (see list_clients)."},
            },
            "required": ["query"],
        },
    },
}


# ---------------------------------------------------------------- JSON-RPC over stdio

def respond(msg_id, result=None, error=None):
    message = {"jsonrpc": "2.0", "id": msg_id}
    if error is not None:
        message["error"] = error
    else:
        message["result"] = result
    sys.stdout.write(json.dumps(message, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def handle(message):
    method = message.get("method")
    msg_id = message.get("id")
    params = message.get("params") or {}
    is_request = "id" in message

    if method == "initialize":
        requested = params.get("protocolVersion")
        version = requested if requested in SUPPORTED_PROTOCOLS else SUPPORTED_PROTOCOLS[0]
        respond(msg_id, {
            "protocolVersion": version,
            "capabilities": {"tools": {}},
            "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
            "instructions": "Access to the user's recorded calls and transcripts. Deletes always need the user's confirmation in the Callgrep app.",
        })
    elif method == "ping":
        respond(msg_id, {})
    elif method == "tools/list":
        respond(msg_id, {"tools": [
            {"name": name, "description": spec["description"], "inputSchema": spec["inputSchema"]}
            for name, spec in TOOLS.items()
        ]})
    elif method == "tools/call":
        name = params.get("name")
        spec = TOOLS.get(name)
        if not spec:
            respond(msg_id, error={"code": -32602, "message": "Unknown tool: %s" % name})
            return
        try:
            text = spec["fn"](params.get("arguments") or {})
            respond(msg_id, {"content": [{"type": "text", "text": text}], "isError": False})
        except ToolError as err:
            respond(msg_id, {"content": [{"type": "text", "text": str(err)}], "isError": True})
        except Exception as err:  # keep the server alive on unexpected errors
            log("tool %s failed: %r" % (name, err))
            respond(msg_id, {"content": [{"type": "text", "text": "Internal error: %s" % err}], "isError": True})
    elif method and method.startswith("notifications/"):
        pass  # e.g. notifications/initialized: nothing to do
    elif is_request:
        respond(msg_id, error={"code": -32601, "message": "Method not found: %s" % method})


def main():
    log("started, recordings folder: %s" % recordings_dir())
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            message = json.loads(line)
        except ValueError:
            respond(None, error={"code": -32700, "message": "Parse error"})
            continue
        if isinstance(message, list):  # batch (older protocol versions)
            for item in message:
                handle(item)
        else:
            handle(message)


if __name__ == "__main__":
    call_index.exit_cleanly_on_terminate()
    main()
