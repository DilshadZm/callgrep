#!/usr/bin/env python3
"""Transcribe one Callgrep recording and label who said what.

Uses only the Python standard library, so it runs with the python3 that comes
with Xcode / Command Line Tools (3.9+). The Callgrep app runs it after
every call; you can also run it by hand:

    python3 transcribe.py --recording "~/Movies/Call Recordings/Call 2026-12-25 at 10.30.15.mov"

Who said what:
  * your mic track       -> labelled with --me-name (default "Me")
  * the call audio track -> labelled "Them", or "Speaker A", "Speaker B", ...
                            when the engine can tell several people apart

Engines (--engine):
  whispercpp  local, free, no account. Needs `brew install whisper-cpp` and a
              ggml model file. Labels Me / Them only.
  whisperx    local, free. Needs `pip install whisperx` and a Hugging Face token
              (env HF_TOKEN) for the pyannote speaker model. Labels Me /
              Speaker 1, 2, ...
  assemblyai  cloud, paid per hour of audio. Needs an API key
              (env ASSEMBLYAI_API_KEY). Labels Me / Speaker A, B, ...
  sarvam      cloud, paid per minute of audio, made for Indian languages. Needs an
              API key (env SARVAM_API_KEY). Sends your mic and the call as one
              track. Labels Me / Them, or Speaker 1, 2, ...

Client tag, meeting title and bookmarks come from <name>.meta.json, which the
app writes; bookmarks are listed at the top and marked inline.

Output, next to the recording:
  <name>.transcript.md    readable transcript
  <name>.transcript.json  segments: start, end, speaker, source, text
"""

import argparse
import array
import bisect
import codecs
import datetime
import difflib
import json
import operator
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import wave

VERSION = "0.2.0"
MIC_SUFFIX = " - my mic.m4a"
CALL_SUFFIX = " - call audio.m4a"
SECRET_NAMES = ("HF_TOKEN", "ASSEMBLYAI_API_KEY", "OPENAI_API_KEY", "VOYAGE_API_KEY", "GEMINI_API_KEY",
                "SARVAM_API_KEY")
SEARCH_PATHS = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
DEFAULT_MODEL = "ggml-large-v3-turbo-q5_0.bin"
DEFAULT_MODEL_DIR = os.path.expanduser("~/Library/Application Support/CallRecorder/models")


class TranscribeError(Exception):
    pass


def redact(text):
    """Hide API keys and tokens, so they never end up in the log next to the recording."""
    for name in SECRET_NAMES:
        value = os.environ.get(name, "").strip()
        if value:
            text = text.replace(value, "[%s hidden]" % name)
    return text


def log(message):
    sys.stderr.write("[transcribe] %s\n" % redact(message))
    sys.stderr.flush()


# ---------------------------------------------------------------- helpers

def find_tool(name):
    found = shutil.which(name)
    if found:
        return found
    for folder in SEARCH_PATHS:
        candidate = os.path.join(folder, name)
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def run(cmd, env=None):
    log("running: %s" % " ".join(cmd[:1] + [os.path.basename(c) if os.sep in c else c for c in cmd[1:]]))
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    if proc.returncode != 0:
        if b"Library not loaded" in proc.stderr and "whisper" in os.path.basename(cmd[0]):
            # Homebrew updated a library whisper.cpp shares with other tools, such as llama.cpp.
            raise TranscribeError("A Homebrew update broke whisper.cpp. Fix it in Terminal with: "
                                  "brew update && brew reinstall whisper-cpp")
        tail = redact(proc.stderr.decode("utf-8", "replace")).strip().splitlines()[-8:]
        raise TranscribeError("%s failed (exit %d): %s" % (os.path.basename(cmd[0]), proc.returncode, " | ".join(tail)))
    return proc


def base_from_recording(path):
    """'.../Call X.mov' or '.../Call X - my mic.m4a' -> '.../Call X'"""
    for suffix in (MIC_SUFFIX, CALL_SUFFIX, ".transcript.json", ".transcript.md", ".mov"):
        if path.endswith(suffix):
            return path[: -len(suffix)]
    return os.path.splitext(path)[0]


def clean_text(text):
    return " ".join((text or "").split())


def fmt_time(seconds):
    seconds = max(0, int(seconds))
    return "%02d:%02d:%02d" % (seconds // 3600, (seconds % 3600) // 60, seconds % 60)


# ---------------------------------------------------------------- parsers (pure, unit-tested)

def parse_whispercpp_json(data, speaker, source):
    """whisper-cli -oj output -> segments."""
    segments = []
    # In scripts such as Malayalam, whisper.cpp can cut a letter's bytes in two between segments.
    # One decoder for the whole call holds the first half back until the rest arrives.
    decoder = codecs.getincrementaldecoder("utf-8")("replace")
    for item in data.get("transcription", []):
        text = clean_text(decoder.decode((item.get("text") or "").encode("utf-8", "surrogateescape")))
        if not text or text in ("[BLANK_AUDIO]", "[ Silence ]", "[silence]"):
            continue
        offsets = item.get("offsets") or {}
        segments.append({
            "start": offsets.get("from", 0) / 1000.0,
            "end": offsets.get("to", 0) / 1000.0,
            "speaker": speaker,
            "source": source,
            "text": text,
        })
    return segments


def parse_whisperx_json(data, default_speaker, source, diarized):
    """whisperx --output_format json -> segments. SPEAKER_00 -> 'Speaker 1'."""
    segments = []
    for item in data.get("segments", []):
        text = clean_text(item.get("text"))
        if not text:
            continue
        speaker = default_speaker
        raw = item.get("speaker")
        if diarized and raw:
            try:
                speaker = "Speaker %d" % (int(str(raw).split("_")[-1]) + 1)
            except ValueError:
                speaker = str(raw)
        segments.append({
            "start": float(item.get("start", 0)),
            "end": float(item.get("end", 0)),
            "speaker": speaker,
            "source": source,
            "text": text,
        })
    return segments


def parse_assemblyai_utterances(utterances, source):
    """AssemblyAI utterances (speaker_labels=true) -> segments. 'A' -> 'Speaker A'."""
    segments = []
    for item in utterances or []:
        text = clean_text(item.get("text"))
        if not text:
            continue
        segments.append({
            "start": item.get("start", 0) / 1000.0,
            "end": item.get("end", 0) / 1000.0,
            "speaker": "Speaker %s" % item.get("speaker", "?"),
            "source": source,
            "text": text,
        })
    return segments


def parse_assemblyai_sentences(sentences, speaker, source):
    segments = []
    for item in sentences or []:
        text = clean_text(item.get("text"))
        if not text:
            continue
        segments.append({
            "start": item.get("start", 0) / 1000.0,
            "end": item.get("end", 0) / 1000.0,
            "speaker": speaker,
            "source": source,
            "text": text,
        })
    return segments


def merge_segments(segments, join_gap=1.5):
    """Sort by start time and join back-to-back segments from the same speaker."""
    ordered = sorted(segments, key=lambda s: (s["start"], s["source"]))
    merged = []
    for seg in ordered:
        last = merged[-1] if merged else None
        if (last and last["speaker"] == seg["speaker"] and last["source"] == seg["source"]
                and seg["start"] - last["end"] <= join_gap):
            last["text"] = last["text"] + " " + seg["text"]
            last["end"] = max(last["end"], seg["end"])
        else:
            merged.append(dict(seg))
    return merged


# ---------------------------------------------------------------- echo

ECHO_SECONDS = 4.0      # word times are estimates, so an echo can seem this far off
ECHO_MIN_WORDS = 3      # shorter matches ("okay", "yes please") may be real
ECHO_MIN_SHARE = 0.3    # below this share of repeated call audio, nothing is touched


def _timed_words(segments):
    """[(segment index, word as written, word to compare, estimated time)]"""
    out = []
    for i, seg in enumerate(segments):
        words = seg["text"].split()
        step = (seg["end"] - seg["start"]) / max(len(words), 1)
        for n, word in enumerate(words):
            key = "".join(c for c in word.lower() if c.isalnum())
            out.append((i, word, key, seg["start"] + step * (n + 0.5)))
    return out


def _same_word(a, b):
    if a == b:
        return bool(a)
    return min(len(a), len(b)) > 3 and difflib.SequenceMatcher(None, a, b).ratio() >= 0.75


def remove_echo(segments):
    """Without headphones the mic also hears the other side, so their words show up as yours.

    Drops runs of words from the mic that the call audio has at the same moment. Each word of
    the call can explain only one mic word, so repeating something back to them is kept.
    Returns (segments, removed segments).
    """
    ordered = sorted(segments, key=lambda s: s["start"])
    mic = [s for s in ordered if s["source"] == "mic"]
    mine, theirs = _timed_words(mic), _timed_words([s for s in ordered if s["source"] == "call"])
    match = [None] * len(mine)
    used = [False] * len(theirs)

    their_times = [w[3] for w in theirs]
    their_times.sort()  # nearly sorted already; only used to find the nearby words quickly
    i = 0
    while i < len(mine):
        best_len, best_j = 0, None
        first = max(0, bisect.bisect_left(their_times, mine[i][3] - ECHO_SECONDS) - 20)
        last = bisect.bisect_right(their_times, mine[i][3] + ECHO_SECONDS) + 20
        for j in range(first, min(last, len(theirs))):
            if abs(theirs[j][3] - mine[i][3]) > ECHO_SECONDS:
                continue
            n = 0
            while (i + n < len(mine) and j + n < len(theirs) and not used[j + n]
                   and _same_word(mine[i + n][2], theirs[j + n][2])
                   and abs(theirs[j + n][3] - mine[i + n][3]) <= 2 * ECHO_SECONDS):
                n += 1
            if n > best_len:
                best_len, best_j = n, j
        if best_len >= ECHO_MIN_WORDS:
            for n in range(best_len):
                match[i + n], used[best_j + n] = best_j + n, True
            i += best_len
        else:
            i += 1

    if not theirs or sum(used) < ECHO_MIN_SHARE * len(theirs):
        return segments, []

    # One or two misheard words inside an echo ("command be" for "command B") belong to it,
    # but only if the call has words there too. Otherwise you said them in between.
    i = 0
    while i < len(mine):
        if match[i] is not None:
            i += 1
            continue
        end = i
        while end < len(mine) and match[end] is None:
            end += 1
        if 0 < i and end < len(mine) and end - i <= 2:
            gap = match[end] - match[i - 1] - 1
            if 1 <= gap <= 3:
                for n in range(i, end):
                    match[n] = match[i - 1]
        i = end

    kept, removed = [], []
    i = 0
    while i < len(mine):
        end = i
        while end < len(mine) and mine[end][0] == mine[i][0] and (match[end] is None) == (match[i] is None):
            end += 1
        seg = mic[mine[i][0]]
        whole = seg["text"].split()
        step = (seg["end"] - seg["start"]) / max(len(whole), 1)
        piece = dict(seg, text=" ".join(w[1] for w in mine[i:end]),
                     start=round(mine[i][3] - step / 2, 2), end=round(mine[end - 1][3] + step / 2, 2))
        (kept if match[i] is None else removed).append(piece)
        i = end
    return kept + [s for s in segments if s["source"] != "mic"], removed


def speakers_in(segments):
    seen = []
    for seg in segments:
        if seg["speaker"] not in seen:
            seen.append(seg["speaker"])
    return seen


def bookmark_label(mark):
    parts = [p for p in (mark.get("label"), mark.get("note")) if p]
    return " - ".join(parts) if parts else "Bookmark"


def render_markdown(name, engine_label, segments, meta=None, removed_echo=None):
    meta = meta or {}
    bookmarks = sorted(meta.get("bookmarks") or [], key=lambda b: b.get("t", 0))
    duration = max([s["end"] for s in segments] or [0])
    info = "Engine: %s · Length: %s · Speakers: %s" % (
        engine_label, fmt_time(duration), ", ".join(speakers_in(segments)) or "none")
    if meta.get("client"):
        info = "Client: %s · %s" % (meta["client"], info)
    lines = ["# %s" % name, ""]
    if meta.get("title"):
        lines += ["Meeting: %s" % meta["title"], ""]
    lines += [info, ""]
    if removed_echo:
        lines += ["_Your mic also picked up the other side. Those repeated words were removed from your lines "
                  "and are kept in the .json file._", ""]
    if bookmarks:
        lines.append("## Bookmarks")
        lines.append("")
        for mark in bookmarks:
            lines.append("- [%s] %s" % (fmt_time(mark.get("t", 0)), bookmark_label(mark)))
        lines += ["", "## Transcript", ""]
    if not segments:
        lines.append("_No speech was detected._")
    pending = list(bookmarks)
    for seg in segments:
        while pending and pending[0].get("t", 0) <= seg["start"]:
            mark = pending.pop(0)
            lines += ["> **BOOKMARK [%s]: %s**" % (fmt_time(mark.get("t", 0)), bookmark_label(mark)), ""]
        lines.append("[%s] **%s:** %s" % (fmt_time(seg["start"]), seg["speaker"], seg["text"]))
        lines.append("")
    for mark in pending:
        lines += ["> **BOOKMARK [%s]: %s**" % (fmt_time(mark.get("t", 0)), bookmark_label(mark)), ""]
    return "\n".join(lines).rstrip() + "\n"


def build_document(name, engine_label, segments, meta=None, removed_echo=None):
    meta = meta or {}
    return {
        "call": name,
        "client": meta.get("client"),
        "title": meta.get("title"),
        "created": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
        "engine": engine_label,
        "tool_version": VERSION,
        "duration_seconds": round(max([s["end"] for s in segments] or [0]), 2),
        "speakers": speakers_in(segments),
        "bookmarks": sorted(meta.get("bookmarks") or [], key=lambda b: b.get("t", 0)),
        "segments": segments,
        # What remove_echo took out of your side, in case it was wrong.
        "removed_echo": [{k: s[k] for k in ("start", "end", "text")} for s in removed_echo or []],
    }


def read_meta(out_base):
    try:
        with open(out_base + ".meta.json", "r", encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return {}


# ---------------------------------------------------------------- engines

def to_wav16k(src, workdir):
    """whisper.cpp wants 16 kHz mono WAV. afconvert ships with macOS; ffmpeg is a fallback."""
    out = os.path.join(workdir, os.path.basename(src) + ".wav")
    afconvert = find_tool("afconvert")
    if afconvert:
        run([afconvert, "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", src, out])
        return out
    ffmpeg = find_tool("ffmpeg")
    if ffmpeg:
        run([ffmpeg, "-y", "-loglevel", "error", "-i", src, "-ar", "16000", "-ac", "1", out])
        return out
    raise TranscribeError("Neither afconvert nor ffmpeg was found to convert the audio.")


def resolve_whisper_model(model):
    if model and os.path.isfile(os.path.expanduser(model)):
        return os.path.expanduser(model)
    name = model or DEFAULT_MODEL
    candidates = [
        os.path.join(DEFAULT_MODEL_DIR, name),
        os.path.join("/opt/homebrew/share/whisper-cpp", name),
        os.path.join("/usr/local/share/whisper-cpp", name),
    ]
    for candidate in candidates:
        if os.path.isfile(candidate):
            return candidate
    raise TranscribeError(
        "Whisper model '%s' not found. Download it into %s, for example:\n"
        "  mkdir -p \"%s\" && curl -L -o \"%s/%s\" "
        "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/%s"
        % (name, DEFAULT_MODEL_DIR, DEFAULT_MODEL_DIR, DEFAULT_MODEL_DIR, DEFAULT_MODEL, DEFAULT_MODEL))


def drop_silent_segments(segments, wav, quiet=100, slack=0.5):
    """Whisper invents words such as "Thank you." when nobody speaks. The call audio is completely
    silent then, so drop text that has no sound behind it."""
    samples = _read_wav(wav)

    def has_sound(seg):
        part = samples[int(max(0, seg["start"] - slack) * 16000):int((seg["end"] + slack) * 16000)]
        return not part or max(part) - min(part) > quiet
    return [seg for seg in segments if has_sound(seg)]


def engine_whispercpp(tracks, args, workdir):
    binary = find_tool("whisper-cli") or find_tool("whisper-cpp")
    if not binary:
        raise TranscribeError("whisper-cli not found. Install it with: brew install whisper-cpp")
    model = resolve_whisper_model(args.model)
    segments = []
    for path, speaker, source in tracks:
        wav = to_wav16k(path, workdir)
        out_base = os.path.join(workdir, source)
        cmd = [binary, "-m", model, "-f", wav, "-l", args.language, "-oj", "-of", out_base, "-np"]
        run(cmd)
        # surrogateescape keeps the bytes of split letters for parse_whispercpp_json to join
        with open(out_base + ".json", "r", encoding="utf-8", errors="surrogateescape") as fh:
            found = parse_whispercpp_json(json.load(fh), speaker, source)
        segments += drop_silent_segments(found, wav)
    return segments, "whisper.cpp (%s)" % os.path.basename(model)


def engine_whisperx(tracks, args, workdir):
    binary = find_tool("whisperx")
    if not binary:
        raise TranscribeError("whisperx not found. Install it with: pip install whisperx")
    token = os.environ.get("HF_TOKEN", "")
    segments = []
    for path, speaker, source in tracks:
        diarize = source == "call" and bool(token)
        outdir = os.path.join(workdir, source)
        os.makedirs(outdir, exist_ok=True)
        cmd = [binary, path, "--model", args.whisperx_model, "--output_dir", outdir,
               "--output_format", "json", "--compute_type", "int8"]
        if args.language != "auto":
            cmd += ["--language", args.language]
        if diarize:
            cmd += ["--diarize"]
            if args.max_speakers > 0:
                cmd += ["--max_speakers", str(args.max_speakers)]
        # The token is not put on the command line, where other processes could see it: without
        # --hf_token, whisperx loads the speaker model through huggingface_hub, which reads HF_TOKEN
        # from the environment (unless this setting turns that off).
        env = dict(os.environ)
        env.pop("HF_HUB_DISABLE_IMPLICIT_TOKEN", None)
        run(cmd, env=env)
        stem = os.path.splitext(os.path.basename(path))[0]
        with open(os.path.join(outdir, stem + ".json"), "r", encoding="utf-8") as fh:
            segments += parse_whisperx_json(json.load(fh), speaker, source, diarize)
    if not token:
        log("HF_TOKEN not set, so the other side is labelled 'Them' without speaker detection.")
    return segments, "WhisperX (%s)" % args.whisperx_model


ASSEMBLYAI_BASE = "https://api.assemblyai.com/v2"


def _aai_request(method, url, key, body=None, content_type="application/json"):
    data = None
    if body is not None:
        data = body if isinstance(body, bytes) else json.dumps(body).encode("utf-8")
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("authorization", key)
    if data is not None:
        req.add_header("content-type", content_type)
    try:
        with urllib.request.urlopen(req, timeout=300) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as err:
        detail = err.read().decode("utf-8", "replace")[:300]
        raise TranscribeError("AssemblyAI returned %d: %s" % (err.code, detail))


def _aai_transcribe(path, key, speaker_labels, args):
    with open(path, "rb") as fh:
        upload = _aai_request("POST", ASSEMBLYAI_BASE + "/upload", key, fh.read(), "application/octet-stream")
    request = {"audio_url": upload["upload_url"], "speaker_labels": speaker_labels}
    if args.language == "auto":
        request["language_detection"] = True
    else:
        request["language_code"] = args.language
    if speaker_labels and args.max_speakers > 0:
        request["speakers_expected"] = args.max_speakers
    job = _aai_request("POST", ASSEMBLYAI_BASE + "/transcript", key, request)
    job_id = job["id"]
    deadline = time.time() + 3 * 3600
    while True:
        job = _aai_request("GET", "%s/transcript/%s" % (ASSEMBLYAI_BASE, job_id), key)
        if job.get("status") == "completed":
            return job_id, job
        if job.get("status") == "error":
            raise TranscribeError("AssemblyAI error: %s" % job.get("error"))
        if time.time() > deadline:
            raise TranscribeError("AssemblyAI took too long.")
        time.sleep(5)


def engine_assemblyai(tracks, args, workdir):
    key = os.environ.get("ASSEMBLYAI_API_KEY", "")
    if not key:
        raise TranscribeError("ASSEMBLYAI_API_KEY is not set. Add your key in Callgrep > Settings.")
    segments = []
    for path, speaker, source in tracks:
        if source == "call":
            _, job = _aai_transcribe(path, key, True, args)
            segments += parse_assemblyai_utterances(job.get("utterances"), source)
        else:
            job_id, _ = _aai_transcribe(path, key, False, args)
            sentences = _aai_request("GET", "%s/transcript/%s/sentences" % (ASSEMBLYAI_BASE, job_id), key)
            segments += parse_assemblyai_sentences(sentences.get("sentences"), speaker, source)
    return segments, "AssemblyAI"


SARVAM_BASE = "https://api.sarvam.ai/speech-to-text/job/v1"
SARVAM_WAIT = 5
SARVAM_MAX_SECONDS = 2 * 3600  # their limit for one file
SARVAM_LANGUAGES = {"en", "hi", "bn", "kn", "ml", "mr", "od", "pa", "ta", "te", "gu", "ur"}


def _sarvam_request(method, path, key, body=None):
    data = json.dumps(body).encode("utf-8") if body is not None else (b"" if method == "POST" else None)
    req = urllib.request.Request(SARVAM_BASE + path, data=data, method=method)
    req.add_header("api-subscription-key", key)
    if body is not None:
        req.add_header("content-type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as err:
        detail = err.read().decode("utf-8", "replace")[:300]
        hint = {402: " (no credits left)", 403: " (check the API key)", 429: " (too many requests or no credits left)"}
        raise TranscribeError("Sarvam returned %d%s: %s" % (err.code, hint.get(err.code, ""), detail))
    except urllib.error.URLError as err:
        raise TranscribeError("Could not reach Sarvam: %s" % err.reason)


def _sarvam_storage(method, url, data=None, headers=None):
    """Sarvam hands out temporary links to its file storage. The API key is not sent there."""
    req = urllib.request.Request(url, data=data, method=method, headers=headers or {})
    try:
        with urllib.request.urlopen(req, timeout=600) as resp:
            return resp.read()
    except urllib.error.URLError as err:  # includes HTTPError; the link itself stays out of the log
        raise TranscribeError("Sarvam file transfer failed: %s" % getattr(err, "code", err.reason))


def _sarvam_job(wav, name, key, parameters):
    """Upload one file, wait, and return Sarvam's result for it."""
    job = _sarvam_request("POST", "", key, {"job_parameters": parameters})
    job_id = job["job_id"]
    links = _sarvam_request("POST", "/upload-files", key, {"job_id": job_id, "files": [name]})
    headers = {"Content-Type": "audio/wav"}
    if str(links.get("storage_container_type", "")).startswith("Azure"):
        headers["x-ms-blob-type"] = "BlockBlob"
    with open(wav, "rb") as fh:
        _sarvam_storage("PUT", links["upload_urls"][name]["file_url"], fh.read(), headers)
    _sarvam_request("POST", "/%s/start" % job_id, key)

    deadline = time.time() + 2 * 3600
    while True:
        status = _sarvam_request("GET", "/%s/status" % job_id, key)
        state = str(status.get("job_state")).lower()
        details = status.get("job_details") or []
        if state == "failed" or (state == "completed" and not any(d.get("outputs") for d in details)):
            why = status.get("error_message") or next((d["error_message"] for d in details if d.get("error_message")), "")
            raise TranscribeError("Sarvam could not transcribe this: %s" % (why or "no reason given"))
        if state == "completed":
            break
        if time.time() > deadline:
            raise TranscribeError("Sarvam took too long.")
        time.sleep(SARVAM_WAIT)
    output = next(d for d in details if d.get("outputs"))["outputs"][0]["file_name"]
    links = _sarvam_request("POST", "/download-files", key, {"job_id": job_id, "files": [output]})
    return json.loads(_sarvam_storage("GET", links["download_urls"][output]["file_url"]).decode("utf-8"))


def parse_sarvam(data):
    """One Sarvam result -> segments with Sarvam's own speaker ids (None when it gave none)."""
    def segment(start, end, who, text):
        return {"start": float(start or 0), "end": float(end or 0), "speaker": who, "text": clean_text(text)}

    entries = (data.get("diarized_transcript") or {}).get("entries") or []
    segments = [segment(e.get("start_time_seconds"), e.get("end_time_seconds"), e.get("speaker_id"), e.get("transcript"))
                for e in entries]
    if not segments:  # build sentences from the word times
        current, last_end = [], 0.0
        for word in data.get("words") or []:
            start = word["start"] if word.get("start") is not None else last_end
            end = word["end"] if word.get("end") is not None else start
            text = word.get("text") or ""
            if current and (start - last_end > 0.8 or current[-1].rstrip().endswith((".", "?", "!", "।"))):
                segments.append(segment(first, last_end, None, " ".join(current)))
                current = []
            if not current:
                first = start
            current.append(text)
            last_end = max(last_end, end)
        if current:
            segments.append(segment(first, last_end, None, " ".join(current)))
    if not segments:
        segments = [segment(s.get("start"), s.get("end"), None, s.get("text")) for s in data.get("segments") or []]
    if not segments:
        segments = [segment(0, 0, None, data.get("transcript"))]
    return [s for s in segments if s["text"]]


def _read_wav(path):
    with wave.open(path, "rb") as fh:
        samples = array.array("h", fh.readframes(fh.getnframes()))
    if sys.byteorder == "big":
        samples.byteswap()
    return samples


def mix_wavs(first, second, out):
    """Two 16 kHz mono WAVs -> one, so a paid engine only bills the call once."""
    a, b = _read_wav(first), _read_wav(second)
    if len(a) < len(b):
        a, b = b, a
    b.extend(array.array("h", bytes(2 * (len(a) - len(b)))))  # silence, to the same length
    with wave.open(out, "wb") as fh:
        fh.setnchannels(1)
        fh.setsampwidth(2)
        fh.setframerate(16000)
        for i in range(0, len(a), 16000):
            mixed = list(map(operator.add, a[i:i + 16000], b[i:i + 16000]))
            if max(mixed) > 32767 or min(mixed) < -32768:
                mixed = [max(-32768, min(32767, v)) for v in mixed]
            chunk = array.array("h", mixed)
            if sys.byteorder == "big":
                chunk.byteswap()
            fh.writeframes(chunk.tobytes())
    return out


def sound_frames(path, frame=800):
    """For every 50 ms of a 16 kHz mono WAV: is somebody making sound?"""
    samples = _read_wav(path)
    swings = [max(part) - min(part) for part in (samples[i:i + frame] for i in range(0, len(samples), frame))]
    loud = sorted(swings)[int(len(swings) * 0.95)] if swings else 0
    limit = max(400, loud * 0.1)
    return [swing > limit for swing in swings]


def name_mixed_speakers(segments, call_sound, me, them):
    """Work out which speaker is you: while you talk, the call audio is quiet.
    call_sound comes from sound_frames(); None means your mic wasn't recorded."""
    has_mic = call_sound is not None
    call_sound = call_sound or []

    def frames(seg):
        start = int(seg["start"] * 20)
        return call_sound[start:max(start + 1, int(seg["end"] * 20))]

    totals = {}
    for seg in segments:
        part = frames(seg)
        busy, count = totals.get(seg["speaker"], (0, 0))
        totals[seg["speaker"]] = (busy + sum(part), count + len(part))
    mine = {who for who, (busy, count) in totals.items() if busy < 0.3 * max(1, count)} if has_mic else set()

    others = []
    for seg in segments:
        part = frames(seg)
        silent = has_mic and seg["end"] - seg["start"] >= 1 and sum(part) < 0.1 * max(1, len(part))
        if seg["speaker"] in mine or silent:  # nobody on the other side made a sound, so it was you
            seg["speaker"], seg["source"] = me, "mic"
        else:
            seg["source"] = "call"
            if seg["speaker"] not in others:
                others.append(seg["speaker"])
    for seg in segments:
        if seg["source"] == "call":
            seg["speaker"] = "Speaker %d" % (others.index(seg["speaker"]) + 1) if len(others) > 1 else them
    return segments


def engine_sarvam(tracks, args, workdir):
    """Sends one mixed track. Your mic and the call are billed once, and there is no echo to clean up."""
    key = os.environ.get("SARVAM_API_KEY", "")
    if not key:
        raise TranscribeError("Sarvam needs an API key. Add yours in Callgrep > Settings > Transcription.")
    wavs = {source: to_wav16k(path, workdir) for path, _, source in tracks}
    if len(wavs) == 2:
        upload = mix_wavs(wavs["mic"], wavs["call"], os.path.join(workdir, "mixed.wav"))
    else:
        upload = next(iter(wavs.values()))
    with wave.open(upload, "rb") as fh:
        if fh.getnframes() / float(fh.getframerate()) > SARVAM_MAX_SECONDS:
            raise TranscribeError("Sarvam only takes calls up to 2 hours long. Nothing was uploaded.")

    parameters = {
        "model": "saaras:v4", "mode": args.sarvam_mode,
        "language_code": args.language + "-IN" if args.language in SARVAM_LANGUAGES else "unknown",
        # word times don't exist for translations
        "timestamp_granularity": "segment" if args.sarvam_mode == "translate" else "word",
    }
    if "call" in wavs:
        parameters["with_diarization"] = True
    log("sending the call's audio to Sarvam")
    segments = parse_sarvam(_sarvam_job(upload, "audio.wav", key, parameters))  # the name says nothing about the call
    if "mic" not in wavs:
        sound = None
    else:  # without a call track nobody else can be speaking
        sound = sound_frames(wavs["call"]) if "call" in wavs else []
    return name_mixed_speakers(segments, sound, args.me_name, args.them_name), "Sarvam"


ENGINES = {
    "whispercpp": engine_whispercpp,
    "whisperx": engine_whisperx,
    "assemblyai": engine_assemblyai,
    "sarvam": engine_sarvam,
}


# ---------------------------------------------------------------- main

def main(argv=None):
    parser = argparse.ArgumentParser(description="Transcribe a Callgrep recording.")
    parser.add_argument("--recording", help="Any file of the recording (.mov or one of its .m4a files)")
    parser.add_argument("--mic", help="Mic track (.m4a)")
    parser.add_argument("--call", help="Call audio track (.m4a)")
    parser.add_argument("--out-base", help="Output path without extension")
    parser.add_argument("--engine", default=os.environ.get("CALLGREP_ENGINE", "whispercpp"), choices=sorted(ENGINES))
    parser.add_argument("--me-name", default="Me")
    parser.add_argument("--them-name", default="Them")
    parser.add_argument("--language", default="auto", help="auto, en, ml, ar, ...")
    parser.add_argument("--model", default="", help="whisper.cpp model file or name (default %s)" % DEFAULT_MODEL)
    parser.add_argument("--whisperx-model", default="small")
    parser.add_argument("--sarvam-mode", default="codemix", choices=["codemix", "transcribe", "translate"],
                        help="codemix keeps English words in English letters; translate writes English")
    parser.add_argument("--max-speakers", type=int, default=0, help="0 = let the engine decide")
    parser.add_argument("--keep-echo", action="store_true",
                        help="keep the other side's words when your mic picked them up")
    args = parser.parse_args(argv)

    if args.recording:
        base = base_from_recording(os.path.expanduser(args.recording))
        args.mic = args.mic or (base + MIC_SUFFIX)
        args.call = args.call or (base + CALL_SUFFIX)
        args.out_base = args.out_base or base
    if not args.out_base:
        source = args.call or args.mic
        if not source:
            parser.error("give --recording, or --mic/--call")
        args.out_base = base_from_recording(source)

    tracks = []
    if args.mic and os.path.isfile(args.mic):
        tracks.append((args.mic, args.me_name, "mic"))
    if args.call and os.path.isfile(args.call):
        tracks.append((args.call, args.them_name, "call"))
    if not tracks:
        log("No audio files found next to %s (expected '%s' and '%s')." % (args.out_base, MIC_SUFFIX, CALL_SUFFIX))
        return 2

    name = os.path.basename(args.out_base)
    workdir = tempfile.mkdtemp(prefix="callgrep-")
    try:
        segments, engine_label = ENGINES[args.engine](tracks, args, workdir)
    except TranscribeError as err:
        log(str(err))
        return 3
    finally:
        shutil.rmtree(workdir, ignore_errors=True)

    removed_echo = []
    if not args.keep_echo and args.engine != "sarvam":  # one mixed track has no second copy of the words
        segments, removed_echo = remove_echo(segments)
        if removed_echo:
            log("removed %d echoed words from the mic" % sum(len(s["text"].split()) for s in removed_echo))
    segments = merge_segments(segments)
    meta = read_meta(args.out_base)  # client tag, meeting title, bookmarks (written by the app)
    with open(args.out_base + ".transcript.json", "w", encoding="utf-8") as fh:
        json.dump(build_document(name, engine_label, segments, meta, removed_echo), fh, ensure_ascii=False, indent=2)
    with open(args.out_base + ".transcript.md", "w", encoding="utf-8") as fh:
        fh.write(render_markdown(name, engine_label, segments, meta, removed_echo))
    log("wrote %s.transcript.md (%d segments, speakers: %s)"
        % (name, len(segments), ", ".join(speakers_in(segments))))
    print(args.out_base + ".transcript.md")
    return 0


if __name__ == "__main__":
    sys.exit(main())
