#!/usr/bin/env python3
"""Semantic search across all your call transcripts.

The full transcripts stay exactly as they are. This builds an extra index on
top: each transcript is cut into chunks of a few speaker turns (with speaker
names and timestamps), each chunk gets an embedding, and everything goes into
one local SQLite file:

    ~/Library/Application Support/CallRecorder/index.sqlite

Usage:
    python3 call_index.py index                  # add new or changed transcripts
    python3 call_index.py reindex                # rebuild everything
    python3 call_index.py search "what did we agree about the invoice?"
    python3 call_index.py status
    python3 call_index.py forget "Call 2026-12-25 at 10.30.15"   # drop one call's embeddings

Embedding providers (CALLGREP_EMBEDDINGS or Settings in the app):
    auto     the local model if it is installed, else Ollama if it is running, else basic (default)
    local    local and free: llama.cpp's llama-server plus one model file. It is
             started only when there is something to embed, then stopped again.
    ollama   local and free: `brew install ollama && ollama pull nomic-embed-text`
    openai   API key OPENAI_API_KEY  (text-embedding-3-small)
    voyage   API key VOYAGE_API_KEY  (voyage-3.5)
    gemini   API key GEMINI_API_KEY  (gemini-embedding-001)
    basic    no install, no key, works offline; matches words, not meaning

API keys are read from the environment, or from the macOS Keychain where the
Callgrep app saves them (service "com.raynoxis.callrecorder").
Standard library only, Python 3.9+.
"""

import array
import contextlib
import hashlib
import json
import math
import os
import re
import shutil
import signal
import socket
import sqlite3
import subprocess
import sys
import time
import urllib.error
import urllib.request

APP_SUPPORT = os.path.expanduser("~/Library/Application Support/CallRecorder")
CONFIG_PATH = os.path.join(APP_SUPPORT, "config.json")
KEYCHAIN_SERVICE = "com.raynoxis.callrecorder"
BUNDLE_ID = "com.raynoxis.callrecorder"
BASIC_DIMS = 1024
CHUNK_CHARS = 900
CHUNK_SECONDS = 120.0
MODEL_DIR = os.path.join(APP_SUPPORT, "models")
SEARCH_PATHS = ["/opt/homebrew/bin", "/usr/local/bin"]
LOCAL_START_SECONDS = 120
LOCAL_CONTEXT = 8192  # tokens; plenty for one chunk, and keeps memory use low
QUERY_TASK = "Given a question about recorded calls, retrieve transcript passages that answer it"

DEFAULT_MODELS = {
    "local": "Qwen3-Embedding-0.6B-Q8_0.gguf",
    "ollama": "nomic-embed-text",
    "openai": "text-embedding-3-small",
    "voyage": "voyage-3.5",
    "gemini": "gemini-embedding-001",
    "basic": "hashed-words-v1",
}


class IndexError_(Exception):
    """Named with a trailing underscore so it doesn't shadow the built-in IndexError."""


def log(message):
    sys.stderr.write("[call-index] %s\n" % message)
    sys.stderr.flush()


# ---------------------------------------------------------------- settings

def load_config():
    try:
        with open(CONFIG_PATH, "r", encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return {}


def recordings_dir(config=None):
    env = os.environ.get("CALLGREP_DIR")
    if env:
        return os.path.expanduser(env)
    config = config if config is not None else load_config()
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


def index_path():
    return os.path.expanduser(os.environ.get("CALLGREP_INDEX", os.path.join(APP_SUPPORT, "index.sqlite")))


def secret(name):
    value = os.environ.get(name)
    if value:
        return value
    try:
        out = subprocess.run(["security", "find-generic-password", "-s", KEYCHAIN_SERVICE, "-a", name, "-w"],
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=10)
        if out.returncode == 0:
            return out.stdout.decode("utf-8").strip() or None
    except (OSError, subprocess.SubprocessError):
        pass
    return None


# ---------------------------------------------------------------- chunking (pure)

def fmt_time(seconds):
    seconds = max(0, int(seconds))
    return "%02d:%02d:%02d" % (seconds // 3600, (seconds % 3600) // 60, seconds % 60)


def chunk_transcript(doc, max_chars=CHUNK_CHARS, max_seconds=CHUNK_SECONDS):
    """Group consecutive speaker turns into chunks. Long turns are split on sentences."""
    turns = []
    for seg in doc.get("segments", []):
        text = (seg.get("text") or "").strip()
        if not text:
            continue
        if len(text) <= max_chars:
            turns.append(seg)
            continue
        sentences = []
        for sentence in re.split(r"(?<=[.!?])\s+", text):
            # speech without punctuation can be one endless "sentence": cut it between words
            while len(sentence) > max_chars:
                cut = sentence.rfind(" ", 0, max_chars + 1)
                cut = cut if cut > 0 else max_chars
                sentences.append(sentence[:cut])
                sentence = sentence[cut:].strip()
            if sentence:
                sentences.append(sentence)
        piece = ""
        for sentence in sentences:
            if piece and len(piece) + len(sentence) + 1 > max_chars:
                turns.append(dict(seg, text=piece))
                piece = sentence
            else:
                piece = (piece + " " + sentence).strip()
        if piece:
            turns.append(dict(seg, text=piece))

    chunks, current = [], []

    def flush():
        if not current:
            return
        speakers = []
        for t in current:
            if t["speaker"] not in speakers:
                speakers.append(t["speaker"])
        chunks.append({
            "start": float(current[0].get("start", 0)),
            "end": float(current[-1].get("end", 0)),
            "speakers": speakers,
            "text": "\n".join("[%s] %s: %s" % (fmt_time(t.get("start", 0)), t["speaker"], t["text"].strip())
                              for t in current),
        })

    size = 0
    for turn in turns:
        too_long = size + len(turn["text"]) > max_chars
        too_late = current and float(turn.get("end", 0)) - float(current[0].get("start", 0)) > max_seconds
        if current and (too_long or too_late):
            flush()
            # keep the last turn as overlap so an answer split across chunks is still found
            current, size = [current[-1]], len(current[-1]["text"])
            if size + len(turn["text"]) > max_chars:
                current, size = [], 0
        current.append(turn)
        size += len(turn["text"])
    flush()
    return chunks


# ---------------------------------------------------------------- embeddings

TOKEN = re.compile(r"[^\W_]+", re.UNICODE)


def basic_embed(text, dims=BASIC_DIMS):
    """Hashed bag of words (+ word pairs). Offline and dependency-free; matches words, not meaning."""
    words = [w.lower() for w in TOKEN.findall(text)]
    vec = [0.0] * dims
    grams = words + ["%s %s" % pair for pair in zip(words, words[1:])]
    for gram in grams:
        digest = hashlib.blake2b(gram.encode("utf-8"), digest_size=8).digest()
        idx = int.from_bytes(digest[:4], "little") % dims
        sign = 1.0 if digest[4] & 1 else -1.0
        vec[idx] += sign * (1.0 + math.log(1 + len(gram)) / 4)
    return vec


def _post_json(url, body, headers, timeout=120):
    req = urllib.request.Request(url, data=json.dumps(body).encode("utf-8"), method="POST")
    req.add_header("content-type", "application/json")
    for key, value in headers.items():
        req.add_header(key, value)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as err:
        raise IndexError_("%s returned %d: %s" % (url.split("/")[2], err.code, err.read().decode("utf-8", "replace")[:300]))
    except urllib.error.URLError as err:
        raise IndexError_("Could not reach %s: %s" % (url.split("/")[2], err.reason))


def ollama_running(base):
    try:
        with urllib.request.urlopen(base + "/api/version", timeout=2):
            return True
    except Exception:
        return False


def find_llama_server():
    found = shutil.which("llama-server")
    if found:
        return found
    for folder in SEARCH_PATHS:
        candidate = os.path.join(folder, "llama-server")
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def local_model_path(model):
    path = os.path.expanduser(model)
    return path if os.path.isabs(path) else os.path.join(MODEL_DIR, path)


class LocalServer:
    """llama-server for as long as the `with` block runs, on this Mac only (127.0.0.1)."""

    def __init__(self, model):
        self.model = model
        self.process = None

    def __enter__(self):
        binary, path = find_llama_server(), local_model_path(self.model)
        if not binary:
            raise IndexError_("llama-server not found. Install it with: brew install llama.cpp")
        if not os.path.isfile(path):
            raise IndexError_("Embedding model not found: %s (see the README for the download command)." % path)
        with socket.socket() as probe:  # a free port, so we never talk to somebody else's server
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        self.base = "http://127.0.0.1:%d" % port
        size = str(LOCAL_CONTEXT)
        log("starting the local embedding model")
        try:
            self.process = subprocess.Popen(
                [binary, "-m", path, "--embeddings", "--pooling", "last", "--host", "127.0.0.1", "--port", str(port),
                 "--ctx-size", size, "--batch-size", size, "--ubatch-size", size, "--parallel", "1"],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            self._wait_until_ready()
        except OSError as err:
            self.stop()
            raise IndexError_("Could not start llama-server: %s" % err)
        except BaseException:
            self.stop()
            raise
        return self

    def __exit__(self, *_):
        self.stop()

    def _wait_until_ready(self):
        deadline = time.time() + LOCAL_START_SECONDS
        while time.time() < deadline:
            if self.process.poll() is not None:
                raise IndexError_("llama-server stopped while loading the model (exit %d)." % self.process.returncode)
            try:
                with urllib.request.urlopen(self.base + "/health", timeout=2):
                    return
            except OSError:  # not listening yet, or 503 while the model loads
                time.sleep(0.2)
        raise IndexError_("llama-server took too long to load the model.")

    def stop(self):
        if self.process is None:
            return
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
        self.process = None
        log("stopped the local embedding model")


def exit_cleanly_on_terminate():
    """Turn SIGTERM into a normal exit, so a running LocalServer is stopped too."""
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))


class Embedder:
    """purpose: 'document' when indexing, 'query' when searching."""

    def __init__(self, provider=None, model=None):
        config = load_config()
        self._keep, self._server = False, None
        provider = (provider or os.environ.get("CALLGREP_EMBEDDINGS") or config.get("embeddingProvider") or "auto").lower()
        self.ollama_base = os.environ.get("OLLAMA_HOST", "http://localhost:11434").rstrip("/")
        if not self.ollama_base.startswith("http"):
            self.ollama_base = "http://" + self.ollama_base
        if provider == "auto":
            wanted = model or os.environ.get("CALLGREP_EMBEDDING_MODEL") or config.get("embeddingModel") or DEFAULT_MODELS["local"]
            if find_llama_server() and os.path.isfile(local_model_path(wanted)):
                provider = "local"
            else:
                provider = "ollama" if ollama_running(self.ollama_base) else "basic"
        if provider not in DEFAULT_MODELS:
            raise IndexError_("Unknown embedding provider '%s'." % provider)
        self.provider = provider
        self.model = model or os.environ.get("CALLGREP_EMBEDDING_MODEL") or config.get("embeddingModel") or DEFAULT_MODELS[provider]
        if provider != "basic" and config.get("embeddingProvider") not in (None, "", "auto", provider) and not model:
            self.model = DEFAULT_MODELS[provider]
        self.openai_base = os.environ.get("CALLGREP_OPENAI_BASE", "https://api.openai.com/v1").rstrip("/")

    @property
    def tag(self):
        return "%s:%s" % (self.provider, self.model)

    def embed(self, texts, purpose):
        if self.provider == "local":
            return self._embed_local(texts, purpose)
        out = []
        for start in range(0, len(texts), 64):
            out += self._embed_batch(texts[start:start + 64], purpose)
        return out

    def _embed_local(self, texts, purpose):
        if not texts:
            return []
        if purpose == "query" and "qwen3" in self.model.lower():
            texts = ["Instruct: %s\nQuery:%s" % (QUERY_TASK, t) for t in texts]
        if self._keep and not self._server:
            self._server = LocalServer(self.model).__enter__()
        if self._server:
            return self._ask_local(self._server, texts)
        with LocalServer(self.model) as server:
            return self._ask_local(server, texts)

    @staticmethod
    def _ask_local(server, texts):
        out = []
        for start in range(0, len(texts), 16):
            data = _post_json(server.base + "/v1/embeddings", {"input": texts[start:start + 16]}, {}, timeout=600)
            out += [item["embedding"] for item in sorted(data["data"], key=lambda d: d["index"])]
        return out

    @contextlib.contextmanager
    def session(self):
        """Keep the local model loaded across several embed() calls; it still starts only when needed."""
        if self.provider != "local" or self._keep:
            yield self
            return
        self._keep = True
        try:
            yield self
        finally:
            self._keep = False
            if self._server:
                self._server.stop()
                self._server = None

    def _embed_batch(self, texts, purpose):
        p = self.provider
        if p == "basic":
            return [basic_embed(t) for t in texts]
        if p == "ollama":
            prefix = ""
            if "nomic" in self.model:
                prefix = "search_query: " if purpose == "query" else "search_document: "
            data = _post_json(self.ollama_base + "/api/embed",
                              {"model": self.model, "input": [prefix + t for t in texts]}, {}, timeout=600)
            if "embeddings" not in data:
                raise IndexError_("Ollama gave no embeddings. Did you run `ollama pull %s`?" % self.model)
            return data["embeddings"]
        if p == "openai":
            key = secret("OPENAI_API_KEY")
            if not key:
                raise IndexError_("OPENAI_API_KEY is not set.")
            data = _post_json(self.openai_base + "/embeddings", {"model": self.model, "input": texts},
                              {"authorization": "Bearer " + key})
            return [item["embedding"] for item in sorted(data["data"], key=lambda d: d["index"])]
        if p == "voyage":
            key = secret("VOYAGE_API_KEY")
            if not key:
                raise IndexError_("VOYAGE_API_KEY is not set.")
            data = _post_json("https://api.voyageai.com/v1/embeddings",
                              {"model": self.model, "input": texts, "input_type": purpose},
                              {"authorization": "Bearer " + key})
            return [item["embedding"] for item in sorted(data["data"], key=lambda d: d["index"])]
        if p == "gemini":
            key = secret("GEMINI_API_KEY")
            if not key:
                raise IndexError_("GEMINI_API_KEY is not set.")
            task = "RETRIEVAL_QUERY" if purpose == "query" else "RETRIEVAL_DOCUMENT"
            url = "https://generativelanguage.googleapis.com/v1beta/models/%s:batchEmbedContents" % self.model
            body = {"requests": [{"model": "models/" + self.model, "taskType": task,
                                  "content": {"parts": [{"text": t}]}} for t in texts]}
            data = _post_json(url, body, {"x-goog-api-key": key})
            return [item["values"] for item in data["embeddings"]]
        raise IndexError_("Unknown provider %s" % p)


# ---------------------------------------------------------------- storage

def to_blob(vec):
    norm = math.sqrt(sum(v * v for v in vec)) or 1.0
    return array.array("f", [v / norm for v in vec]).tobytes()


def from_blob(blob):
    values = array.array("f")
    values.frombytes(blob)
    return values


def open_db(path=None):
    path = path or index_path()
    os.makedirs(os.path.dirname(path), exist_ok=True)
    db = sqlite3.connect(path)
    db.executescript("""
        CREATE TABLE IF NOT EXISTS calls (
            name TEXT PRIMARY KEY, transcript TEXT NOT NULL, mtime REAL NOT NULL, embedder TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS chunks (
            id INTEGER PRIMARY KEY, call TEXT NOT NULL, start REAL, end REAL,
            speakers TEXT, text TEXT NOT NULL, embedder TEXT NOT NULL, vector BLOB NOT NULL);
        CREATE INDEX IF NOT EXISTS chunks_call ON chunks(call);
    """)
    return db


def transcript_files(folder):
    try:
        names = sorted(os.listdir(folder))
    except OSError:
        return []
    return [os.path.join(folder, n) for n in names if n.endswith(".transcript.json")]


def sync(embedder, folder=None, force=False, db=None):
    """Index new or changed transcripts; drop calls whose transcript is gone. Returns (added, removed)."""
    with embedder.session():
        return _sync(embedder, folder, force, db)


def _sync(embedder, folder, force, db):
    folder = folder or recordings_dir()
    db = db or open_db()
    known = {row[0]: (row[1], row[2]) for row in db.execute("SELECT name, mtime, embedder FROM calls")}
    present = set()
    added = 0
    for path in transcript_files(folder):
        name = os.path.basename(path)[: -len(".transcript.json")]
        present.add(name)
        mtime = os.path.getmtime(path)
        if not force and name in known and known[name][0] >= mtime and known[name][1] == embedder.tag:
            continue
        try:
            with open(path, "r", encoding="utf-8") as fh:
                doc = json.load(fh)
        except (OSError, ValueError) as err:
            log("skipping %s: %s" % (name, err))
            continue
        chunks = chunk_transcript(doc)
        texts = ["Call: %s\n%s" % (name, c["text"]) for c in chunks]
        vectors = embedder.embed(texts, "document") if texts else []
        with db:
            db.execute("DELETE FROM chunks WHERE call = ?", (name,))
            db.executemany(
                "INSERT INTO chunks (call, start, end, speakers, text, embedder, vector) VALUES (?,?,?,?,?,?,?)",
                [(name, c["start"], c["end"], json.dumps(c["speakers"], ensure_ascii=False), c["text"],
                  embedder.tag, to_blob(v)) for c, v in zip(chunks, vectors)])
            db.execute("INSERT OR REPLACE INTO calls (name, transcript, mtime, embedder) VALUES (?,?,?,?)",
                       (name, path, mtime, embedder.tag))
        added += 1
        log("indexed %s (%d chunks, %s)" % (name, len(chunks), embedder.tag))
    removed = [n for n in known if n not in present]
    with db:
        for name in removed:
            db.execute("DELETE FROM chunks WHERE call = ?", (name,))
            db.execute("DELETE FROM calls WHERE name = ?", (name,))
    return added, len(removed)


def forget(name, db=None):
    """Remove one call's embeddings (used after the app moves the call to the Trash)."""
    db = db or open_db()
    with db:
        n = db.execute("DELETE FROM chunks WHERE call = ?", (name,)).rowcount
        db.execute("DELETE FROM calls WHERE name = ?", (name,))
    log("forgot %s (%d chunks)" % (name, n))
    return n


def read_meta(folder, name):
    """Per-call details the app saves next to the recording (client tag, meeting title)."""
    try:
        with open(os.path.join(folder, name + ".meta.json"), "r", encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return {}


def calls_for_client(folder, client):
    wanted = client.strip().lower()
    names = []
    for path in transcript_files(folder):
        name = os.path.basename(path)[: -len(".transcript.json")]
        if (read_meta(folder, name).get("client") or "").strip().lower() == wanted:
            names.append(name)
    return names


def search(query, embedder, limit=8, call=None, db=None, only_calls=None):
    """only_calls: optional list of call names to restrict to (e.g. one client's calls)."""
    db = db or open_db()
    qvec = from_blob(to_blob(embedder.embed([query], "query")[0]))
    qwords = set(w.lower() for w in TOKEN.findall(query) if len(w) > 2)
    sql = "SELECT call, start, end, speakers, text, vector FROM chunks WHERE embedder = ?"
    params = [embedder.tag]
    if call:
        sql += " AND call LIKE ?"
        params.append("%" + call + "%")
    scored = []
    allowed = set(only_calls) if only_calls is not None else None
    for name, start, end, speakers, text, blob in db.execute(sql, params):
        if allowed is not None and name not in allowed:
            continue
        vec = from_blob(blob)
        if len(vec) != len(qvec):
            continue
        score = sum(a * b for a, b in zip(qvec, vec))
        if qwords:  # small bonus for exact word overlap (helps names and numbers)
            lower = text.lower()
            score += 0.05 * sum(1 for w in qwords if w in lower) / len(qwords)
        scored.append((score, name, start, end, speakers, text))
    scored.sort(key=lambda r: r[0], reverse=True)
    return [{
        "call": name,
        "time": "%s-%s" % (fmt_time(start), fmt_time(end)),
        "speakers": json.loads(speakers),
        "score": round(score, 3),
        "text": text,
    } for score, name, start, end, speakers, text in scored[:limit]]


# ---------------------------------------------------------------- CLI

def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    command = argv.pop(0) if argv else "status"
    try:
        embedder = Embedder()
        db = open_db()
        if command in ("index", "reindex"):
            added, removed = sync(embedder, force=(command == "reindex"), db=db)
            log("done: %d indexed, %d removed, provider %s" % (added, removed, embedder.tag))
        elif command == "search":
            if not argv:
                log("usage: call_index.py search \"your question\"")
                return 2
            with embedder.session():
                sync(embedder, db=db)
                hits = search(" ".join(argv), embedder, db=db)
            for hit in hits:
                print("%s  [%s]  score %.3f\n%s\n" % (hit["call"], hit["time"], hit["score"], hit["text"]))
        elif command == "forget":
            if not argv:
                log("usage: call_index.py forget \"Call name\"")
                return 2
            forget(" ".join(argv), db=db)
        elif command == "status":
            calls = db.execute("SELECT COUNT(*) FROM calls").fetchone()[0]
            chunks = db.execute("SELECT COUNT(*) FROM chunks").fetchone()[0]
            print("index: %s\nfolder: %s\nprovider: %s\ncalls: %d, chunks: %d"
                  % (index_path(), recordings_dir(), embedder.tag, calls, chunks))
        else:
            log("unknown command %s (use index, reindex, search, status, forget)" % command)
            return 2
    except IndexError_ as err:
        log(str(err))
        return 3
    return 0


if __name__ == "__main__":
    exit_cleanly_on_terminate()
    sys.exit(main())
