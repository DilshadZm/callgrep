#!/usr/bin/env python3
"""Tests for tools/transcribe.py and tools/mcp_server.py.

Run:  python3 tests/test_tools.py
Fake `whisper-cli` and `afconvert` programs stand in for the real ones, so this
runs anywhere (it was run on Linux before delivery).
"""

import http.server
import json
import os
import stat
import struct
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest
import wave

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOOLS = os.path.join(ROOT, "tools")
sys.path.insert(0, TOOLS)

import transcribe  # noqa: E402
import call_index  # noqa: E402


def write_exe(path, body):
    with open(path, "w") as fh:
        fh.write(body)
    os.chmod(path, os.stat(path).st_mode | stat.S_IEXEC)


class ParserTests(unittest.TestCase):
    def test_whispercpp(self):
        data = {"transcription": [
            {"offsets": {"from": 0, "to": 2000}, "text": " Hello there."},
            {"offsets": {"from": 2000, "to": 3000}, "text": " [BLANK_AUDIO]"},
            {"offsets": {"from": 3000, "to": 5500}, "text": "  How are   you? "},
        ]}
        segs = transcribe.parse_whispercpp_json(data, "Me", "mic")
        self.assertEqual([s["text"] for s in segs], ["Hello there.", "How are you?"])
        self.assertEqual(segs[1]["start"], 3.0)
        self.assertEqual(segs[1]["end"], 5.5)

    def test_whispercpp_letter_split_between_segments(self):
        word = "പറ്റും".encode("utf-8")
        raw = (b'{"transcription": [{"offsets": {"from": 0, "to": 1000}, "text": " ' + word[:4]
               + b'"}, {"offsets": {"from": 1000, "to": 2000}, "text": "' + word[4:] + b' okay"}]}')
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "x.json")
            with open(path, "wb") as fh:
                fh.write(raw)
            with open(path, "r", encoding="utf-8", errors="surrogateescape") as fh:
                segs = transcribe.parse_whispercpp_json(json.load(fh), "Me", "mic")
        self.assertEqual("".join(s["text"] for s in segs), "പറ്റും okay")

    def test_whisperx_diarized(self):
        data = {"segments": [
            {"start": 1.0, "end": 2.0, "text": "Hi", "speaker": "SPEAKER_00"},
            {"start": 2.5, "end": 4.0, "text": "Hello", "speaker": "SPEAKER_01"},
            {"start": 4.5, "end": 5.0, "text": "No label"},
        ]}
        segs = transcribe.parse_whisperx_json(data, "Them", "call", True)
        self.assertEqual([s["speaker"] for s in segs], ["Speaker 1", "Speaker 2", "Them"])
        segs = transcribe.parse_whisperx_json(data, "Them", "call", False)
        self.assertEqual({s["speaker"] for s in segs}, {"Them"})

    def test_assemblyai(self):
        utts = [{"speaker": "A", "start": 1000, "end": 2500, "text": "Morning"},
                {"speaker": "B", "start": 3000, "end": 4000, "text": "Hi"}]
        segs = transcribe.parse_assemblyai_utterances(utts, "call")
        self.assertEqual([s["speaker"] for s in segs], ["Speaker A", "Speaker B"])
        sents = transcribe.parse_assemblyai_sentences([{"start": 500, "end": 900, "text": "Yes"}], "Me", "mic")
        self.assertEqual(sents[0]["start"], 0.5)

    def test_merge_interleaves_and_joins(self):
        segs = [
            {"start": 0.0, "end": 1.0, "speaker": "Me", "source": "mic", "text": "Hi"},
            {"start": 1.2, "end": 2.0, "speaker": "Me", "source": "mic", "text": "everyone."},
            {"start": 2.5, "end": 4.0, "speaker": "Them", "source": "call", "text": "Hello!"},
            {"start": 9.0, "end": 10.0, "speaker": "Me", "source": "mic", "text": "Next point."},
        ]
        merged = transcribe.merge_segments(list(reversed(segs)))
        self.assertEqual([(m["speaker"], m["text"]) for m in merged],
                         [("Me", "Hi everyone."), ("Them", "Hello!"), ("Me", "Next point.")])

    def test_render(self):
        segs = [{"start": 65, "end": 70, "speaker": "Me", "source": "mic", "text": "Hi"}]
        md = transcribe.render_markdown("Call X", "test", segs)
        self.assertIn("[00:01:05] **Me:** Hi", md)
        self.assertIn("Speakers: Me", md)

    def test_bookmarks_in_markdown(self):
        segs = [{"start": 10, "end": 14, "speaker": "Speaker A", "source": "call", "text": "The export crashes"},
                {"start": 30, "end": 34, "speaker": "Me", "source": "mic", "text": "Noted"}]
        meta = {"client": "Acme", "title": "Weekly sync", "bookmarks": [{"t": 12, "label": "bug", "note": "export crash"}]}
        md = transcribe.render_markdown("Call X", "test", segs, meta)
        self.assertIn("Client: Acme", md)
        self.assertIn("- [00:00:12] bug - export crash", md)
        self.assertLess(md.index("The export crashes"), md.index("> **BOOKMARK [00:00:12]"))
        self.assertLess(md.index("> **BOOKMARK [00:00:12]"), md.index("Noted"))
        doc = transcribe.build_document("Call X", "test", segs, meta)
        self.assertEqual(doc["bookmarks"][0]["label"], "bug")

    def test_base_from_recording(self):
        for name in ["/a/Call 1.mov", "/a/Call 1 - my mic.m4a", "/a/Call 1 - call audio.m4a"]:
            self.assertEqual(transcribe.base_from_recording(name), "/a/Call 1")


class SilenceTests(unittest.TestCase):
    def test_words_invented_during_silence_are_dropped(self):
        def seg(start, end, text):
            return {"start": start, "end": end, "speaker": "Them", "source": "call", "text": text}
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "call.wav")
            SarvamTests.write_wav(path, [0, 0, 0, 0, 3000, 3000])
            kept = transcribe.drop_silent_segments([seg(0, 3, "Thank you."), seg(4, 6, "Hello")], path)
            self.assertEqual([s["text"] for s in kept], ["Hello"])
            SarvamTests.write_wav(path, [0, 0])
            self.assertEqual(transcribe.drop_silent_segments([seg(0, 2, "Thank you.")], path), [])


class SarvamTests(unittest.TestCase):
    def run_job(self, sounds, result, fail=None):
        """Runs engine_sarvam against a stand-in server; returns (segments or error, requests)."""
        seen = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def reply(self, body, code=200):
                self.send_response(code)
                self.end_headers()
                self.wfile.write(json.dumps(body).encode())

            def handle_any(self):
                raw = self.rfile.read(int(self.headers.get("content-length") or 0))
                key = self.headers.get("api-subscription-key")
                seen.append((self.command, self.path, key, raw))
                base = "http://127.0.0.1:%d" % self.server.server_port
                if fail:
                    return self.reply({"error": {"message": "bad key sv-secret"}}, fail)
                if self.path == "/job":
                    return self.reply({"job_id": "j", "job_state": "Accepted"}, 202)
                if self.path.endswith("/upload-files"):
                    name = json.loads(raw)["files"][0]
                    return self.reply({"upload_urls": {name: {"file_url": base + "/store/" + name}},
                                       "storage_container_type": "Azure_V1"})
                if self.path.endswith("/status"):
                    return self.reply({"job_state": "Completed", "job_details": [
                        {"state": "Success", "outputs": [{"file_name": "0.json", "file_id": "0"}]}]})
                if self.path.endswith("/download-files"):
                    return self.reply({"download_urls": {"0.json": {"file_url": base + "/store/out"}}})
                if self.path == "/store/out":
                    return self.reply(result)
                return self.reply({})

            do_GET = do_POST = do_PUT = handle_any

            def log_message(self, *a):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        old = transcribe.SARVAM_BASE, transcribe.to_wav16k
        transcribe.SARVAM_BASE = "http://127.0.0.1:%d/job" % server.server_port
        transcribe.to_wav16k = lambda path, workdir: path
        os.environ["SARVAM_API_KEY"] = "sv-secret"
        try:
            with tempfile.TemporaryDirectory() as tmp:
                args = type("Args", (), {"language": "ml", "sarvam_mode": "codemix", "me_name": "Asha", "them_name": "Them"})
                files = []
                for source, speaker in (("mic", "Asha"), ("call", "Them")):
                    if source in sounds:
                        path = os.path.join(tmp, source + ".wav")
                        self.write_wav(path, sounds[source])
                        files.append((path, speaker, source))
                try:
                    return transcribe.engine_sarvam(files, args, tmp)[0], seen
                except transcribe.TranscribeError as err:
                    return transcribe.redact(str(err)), seen
        finally:
            transcribe.SARVAM_BASE, transcribe.to_wav16k = old
            del os.environ["SARVAM_API_KEY"]
            server.shutdown()
            server.server_close()

    @staticmethod
    def write_wav(path, levels):
        """One loudness per second, as a buzz."""
        with wave.open(path, "wb") as fh:
            fh.setnchannels(1)
            fh.setsampwidth(2)
            fh.setframerate(16000)
            for level in levels:
                fh.writeframes(struct.pack("<2h", level, -level) * 8000)

    @staticmethod
    def entries(*rows):
        return {"diarized_transcript": {"entries": [
            {"start_time_seconds": a, "end_time_seconds": b, "speaker_id": who, "transcript": text}
            for a, b, who, text in rows]}}

    # You talk in seconds 0-3 and 8-9, the other side in 4-7 (your mic hears them too).
    CALL = {"mic": [9000, 9000, 9000, 9000, 900, 900, 900, 900, 9000, 9000],
            "call": [5, 5, 5, 5, 8000, 8000, 8000, 8000, 5, 5]}

    def test_one_upload_and_your_lines_get_your_name(self):
        segs, seen = self.run_job(self.CALL, self.entries(
            (0, 3.9, "1", "ശരി okay"), (4, 7.9, "0", "Website വേണം"), (8, 9.9, "1", "ചെയ്യാം")))
        self.assertEqual([(s["speaker"], s["source"], s["text"]) for s in segs],
                         [("Asha", "mic", "ശരി okay"), ("Them", "call", "Website വേണം"), ("Asha", "mic", "ചെയ്യാം")])
        jobs = [json.loads(r[3])["job_parameters"] for r in seen if r[1] == "/job"]
        self.assertEqual([(j["language_code"], j["with_diarization"]) for j in jobs], [("ml-IN", True)])
        uploads = [r for r in seen if r[0] == "PUT"]
        self.assertEqual([len(r[3]) for r in uploads], [44 + 10 * 32000])  # one track, whole length
        for method, path, key, _ in seen:  # the key goes to the API only, never to the storage links
            self.assertEqual(key, None if path.startswith("/store/") else "sv-secret")

    def test_several_people_on_the_other_side(self):
        segs, _ = self.run_job(self.CALL, self.entries(
            (0, 3, "a", "Hi"), (4, 6, "b", "Hello"), (6, 8, "c", "Hey"), (8, 10, "b", "Right")))
        # Sarvam gave the last line to a remote speaker, but the call was silent then.
        self.assertEqual([s["speaker"] for s in segs], ["Asha", "Speaker 1", "Speaker 2", "Asha"])

    def test_only_one_track_was_recorded(self):
        words = {"words": [{"text": "ശരി", "start": 1.0, "end": 1.4}, {"text": "okay.", "start": 1.5, "end": 2.0},
                           {"text": "booking", "start": None, "end": None}, {"text": "page", "start": 2.3, "end": 2.6}]}
        segs, _ = self.run_job({"mic": self.CALL["mic"]}, words)
        self.assertEqual([(s["speaker"], s["text"], s["start"]) for s in segs],
                         [("Asha", "ശരി okay.", 1.0), ("Asha", "booking page", 2.0)])
        segs, _ = self.run_job({"call": self.CALL["call"]}, self.entries((0, 3, "0", "Hi")))
        self.assertEqual(segs[0]["speaker"], "Them")

    def test_too_long_is_refused_before_uploading(self):
        limit, transcribe.SARVAM_MAX_SECONDS = transcribe.SARVAM_MAX_SECONDS, 5
        try:
            error, seen = self.run_job(self.CALL, {})
        finally:
            transcribe.SARVAM_MAX_SECONDS = limit
        self.assertIn("2 hours", error)
        self.assertEqual(seen, [])

    def test_mixing_keeps_loud_audio_in_range(self):
        with tempfile.TemporaryDirectory() as tmp:
            a, b, out = (os.path.join(tmp, n) for n in ("a.wav", "b.wav", "o.wav"))
            self.write_wav(a, [30000, 100])
            self.write_wav(b, [30000])
            samples = transcribe._read_wav(transcribe.mix_wavs(a, b, out))
            self.assertEqual((len(samples), samples[0], samples[1], samples[16000]), (32000, 32767, -32768, 100))

    def test_bad_key_is_explained_and_hidden(self):
        error, _ = self.run_job(self.CALL, {}, fail=403)
        self.assertIn("check the API key", error)
        self.assertNotIn("sv-secret", error)


class EchoTests(unittest.TestCase):
    CALL = [(0, 4, "Can we have the booking page live by January fifth?"),
            (10, 14, "Great. We also want a thirty percent advance online."),
            (20, 24, "Can you send me a quote by Wednesday?")]

    def segs(self, source, lines):
        who = "Me" if source == "mic" else "Them"
        return [{"start": a, "end": b, "speaker": who, "source": source, "text": t} for a, b, t in lines]

    def mine(self, segments):
        return " / ".join(s["text"] for s in transcribe.merge_segments(segments) if s["source"] == "mic")

    def test_echo_is_removed_and_answers_stay(self):
        mic = [(0.2, 4.2, "can we have the booking page live by January 5th"),
               (5, 8, "yes that works for me"),
               (10.3, 17, "great we also want a 30 percent advance online okay sure"),
               (20.2, 24.2, "can you send me a quote by Wednesday")]
        kept, removed = transcribe.remove_echo(self.segs("call", self.CALL) + self.segs("mic", mic))
        self.assertIn("yes that works for me", self.mine(kept))
        self.assertIn("okay sure", self.mine(kept))
        self.assertNotIn("booking page", self.mine(kept))
        self.assertNotIn("quote", self.mine(kept))
        self.assertTrue(any("booking page" in s["text"] for s in removed))
        self.assertEqual([s["text"] for s in kept if s["source"] == "call"], [t for _, _, t in self.CALL])

    def test_repeating_it_back_is_kept(self):
        # the echo uses up the client's words, so saying them again right after counts as yours
        mic = [(s, e, t) for s, e, t in self.CALL] + [(24.5, 27, "a quote by Wednesday no problem")]
        kept, _ = transcribe.remove_echo(self.segs("call", self.CALL) + self.segs("mic", mic))
        self.assertEqual(self.mine(kept), "a quote by Wednesday no problem")

    def test_headphones_nothing_is_touched(self):
        mic = [(5, 8, "yes that works for me"), (24.5, 27, "send you a quote by Wednesday no problem")]
        segments = self.segs("call", self.CALL) + self.segs("mic", mic)
        self.assertEqual(transcribe.remove_echo(segments), (segments, []))
        for only in ("call", "mic"):
            one = self.segs(only, self.CALL)
            self.assertEqual(transcribe.remove_echo(one), (one, []))


class EndToEndWhisperCpp(unittest.TestCase):
    """Runs transcribe.py as the app does, with fake afconvert and whisper-cli."""

    def test_full_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            bindir = os.path.join(tmp, "bin")
            os.makedirs(bindir)
            # afconvert: copy input to output (last arg)
            write_exe(os.path.join(bindir, "afconvert"), "#!/bin/sh\nfor a; do last=$a; done\ncp \"$7\" \"$last\"\n")
            # whisper-cli: write JSON depending on which file it was given
            write_exe(os.path.join(bindir, "whisper-cli"), textwrap.dedent("""\
                #!/usr/bin/env python3
                import json, sys
                a = sys.argv
                wav = a[a.index("-f") + 1]; out = a[a.index("-of") + 1]
                if "my mic" in wav:
                    t = [{"offsets": {"from": 0, "to": 1500}, "text": " Hi, can you hear me?"}]
                else:
                    t = [{"offsets": {"from": 2000, "to": 4000}, "text": " Yes, loud and clear."}]
                json.dump({"transcription": t}, open(out + ".json", "w"))
                """))
            model = os.path.join(tmp, "ggml-small.bin")
            open(model, "w").close()
            rec = os.path.join(tmp, "rec")
            os.makedirs(rec)
            base = os.path.join(rec, "Call 2026-12-25 at 10.30.15")
            for suffix in (" - my mic.m4a", " - call audio.m4a"):
                SarvamTests.write_wav(base + suffix, [3000] * 5)

            env = dict(os.environ, PATH=bindir + os.pathsep + os.environ.get("PATH", ""))
            proc = subprocess.run(
                [sys.executable, "-I", os.path.join(TOOLS, "transcribe.py"),
                 "--recording", base + ".mov", "--model", model, "--me-name", "Alex"],
                env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.assertEqual(proc.returncode, 0, proc.stderr.decode())
            doc = json.load(open(base + ".transcript.json"))
            self.assertEqual(doc["speakers"], ["Alex", "Them"])
            md = open(base + ".transcript.md").read()
            self.assertIn("**Alex:** Hi, can you hear me?", md)
            self.assertIn("[00:00:02] **Them:** Yes, loud and clear.", md)

    def test_whisper_broken_by_homebrew_says_how_to_fix_it(self):
        with tempfile.TemporaryDirectory() as tmp:
            tool = os.path.join(tmp, "whisper-cli")
            write_exe(tool, "#!/bin/sh\necho 'dyld: Library not loaded: libggml.0.dylib' >&2\nexit 134\n")
            with self.assertRaisesRegex(transcribe.TranscribeError, "brew reinstall whisper-cpp"):
                transcribe.run([tool])

    def test_missing_model_names_the_default(self):
        with tempfile.TemporaryDirectory() as tmp:
            old, transcribe.DEFAULT_MODEL_DIR = transcribe.DEFAULT_MODEL_DIR, tmp
            try:
                with self.assertRaisesRegex(transcribe.TranscribeError, "resolve/main/" + transcribe.DEFAULT_MODEL):
                    transcribe.resolve_whisper_model("")
            finally:
                transcribe.DEFAULT_MODEL_DIR = old

    def test_missing_tool_fails_cleanly(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = os.path.join(tmp, "Call A")
            open(base + " - my mic.m4a", "w").write("x")
            env = dict(os.environ, PATH=tmp)
            # Ignore a real Homebrew whisper-cli, so the test behaves the same on every machine.
            code = ("import sys; sys.path.insert(0, sys.argv.pop(1)); import transcribe; "
                    "transcribe.SEARCH_PATHS = []; sys.exit(transcribe.main())")
            proc = subprocess.run([sys.executable, "-I", "-c", code, TOOLS, "--recording", base + ".mov"],
                                  env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.assertEqual(proc.returncode, 3)
            self.assertIn("whisper-cli not found", proc.stderr.decode())


class TokenPrivacyTests(unittest.TestCase):
    """The Hugging Face token must reach whisperx, but never its command line or our log."""

    TOKEN = "hf_FAKE_token_for_tests"

    def run_whisperx(self, tmp, fail):
        write_exe(os.path.join(tmp, "whisperx"), textwrap.dedent("""\
            #!%s
            import json, os, sys
            a = sys.argv[1:]
            with open(os.path.join(%r, "seen.jsonl"), "a") as fh:
                fh.write(json.dumps({"args": a, "token": os.environ.get("HF_TOKEN")}) + "\\n")
            if %r:
                sys.exit("401 for token " + os.environ["HF_TOKEN"])
            stem = os.path.splitext(os.path.basename(a[0]))[0]
            with open(os.path.join(a[a.index("--output_dir") + 1], stem + ".json"), "w") as fh:
                json.dump({"segments": [{"start": 0, "end": 1, "text": "Hi", "speaker": "SPEAKER_00"}]}, fh)
            """) % (sys.executable, tmp, fail))
        base = os.path.join(tmp, "Call A")
        write_text(base + " - call audio.m4a", "x")
        env = dict(os.environ, PATH=tmp + os.pathsep + os.environ.get("PATH", ""), HF_TOKEN=self.TOKEN)
        proc = subprocess.run([sys.executable, "-I", os.path.join(TOOLS, "transcribe.py"),
                               "--recording", base + ".mov", "--engine", "whisperx"],
                              env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        with open(os.path.join(tmp, "seen.jsonl")) as fh:
            seen = [json.loads(line) for line in fh]
        return proc.returncode, (proc.stdout + proc.stderr).decode(), seen

    def check_private(self, output, seen):
        self.assertNotIn(self.TOKEN, output)
        self.assertEqual(len(seen), 1)
        self.assertEqual(seen[0]["token"], self.TOKEN)
        self.assertIn("--diarize", seen[0]["args"])
        self.assertNotIn(self.TOKEN, " ".join(seen[0]["args"]))

    def test_success(self):
        with tempfile.TemporaryDirectory() as tmp:
            code, output, seen = self.run_whisperx(tmp, fail=False)
            self.assertEqual(code, 0, output)
            self.check_private(output, seen)
            with open(os.path.join(tmp, "Call A.transcript.json")) as fh:
                self.assertEqual(json.load(fh)["speakers"], ["Speaker 1"])

    def test_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            code, output, seen = self.run_whisperx(tmp, fail=True)
            self.assertEqual(code, 3, output)
            self.assertIn("401 for token [HF_TOKEN hidden]", output)
            self.check_private(output, seen)


def write_json(path, data):
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(data, fh)


def write_text(path, text):
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(text)


def sample_call(folder, name, segments):
    base = os.path.join(folder, name)
    write_text(base + ".mov", "")
    doc = transcribe.build_document(name, "test", segments)
    write_json(base + ".transcript.json", doc)
    write_text(base + ".transcript.md", transcribe.render_markdown(name, "test", segments))
    return base


def seg(start, speaker, text, source=None):
    return {"start": start, "end": start + 4, "speaker": speaker,
            "source": source or ("mic" if speaker == "Me" else "call"), "text": text}


class IndexTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.folder = os.path.join(self.tmp.name, "rec")
        os.makedirs(self.folder)
        self.db_path = os.path.join(self.tmp.name, "index.sqlite")
        os.environ["CALLGREP_INDEX"] = self.db_path
        os.environ["CALLGREP_EMBEDDINGS"] = "basic"
        os.environ["HOME"] = self.tmp.name  # keep config/keychain lookups away from the real home

    def tearDown(self):
        for key in ("CALLGREP_INDEX", "CALLGREP_EMBEDDINGS", "CALLGREP_OPENAI_BASE", "OPENAI_API_KEY"):
            os.environ.pop(key, None)
        self.tmp.cleanup()

    def test_chunking_keeps_speakers_and_times(self):
        doc = {"segments": [seg(i * 5, "Me" if i % 2 else "Them", "word " * 60) for i in range(20)]}
        chunks = call_index.chunk_transcript(doc, max_chars=700)
        self.assertGreater(len(chunks), 3)
        self.assertTrue(all(len(c["text"]) < 1200 for c in chunks))
        self.assertTrue(chunks[0]["text"].startswith("[00:00:00] Them: word"))
        self.assertEqual(set(chunks[0]["speakers"]), {"Them", "Me"})

    def test_sync_search_forget(self):
        sample_call(self.folder, "Call 2026-12-20 at 09.00.00", [
            seg(0, "Me", "Can we talk about the Acme invoice and payment schedule?"),
            seg(5, "Speaker A", "Finance will pay the final invoice next Thursday."),
        ])
        sample_call(self.folder, "Call 2026-12-22 at 18.00.00", [
            seg(0, "Me", "The Flutter offline sync needs a conflict strategy."),
            seg(5, "Speaker A", "Let's use last write wins for now."),
        ])
        emb = call_index.Embedder()
        self.assertEqual(emb.tag, "basic:hashed-words-v1")
        db = call_index.open_db()
        self.assertEqual(call_index.sync(emb, folder=self.folder, db=db), (2, 0))
        self.assertEqual(call_index.sync(emb, folder=self.folder, db=db), (0, 0))  # nothing changed
        hits = call_index.search("when will the invoice be paid", emb, db=db)
        self.assertEqual(hits[0]["call"], "Call 2026-12-20 at 09.00.00")
        self.assertIn("Speaker A", hits[0]["speakers"])
        call_index.forget("Call 2026-12-20 at 09.00.00", db=db)
        hits = call_index.search("invoice", emb, db=db)
        self.assertTrue(all(h["call"] != "Call 2026-12-20 at 09.00.00" for h in hits))
        # a removed transcript is dropped on the next sync; the forgotten call whose
        # transcript is still on disk is indexed again (the app forgets only after trashing)
        os.remove(os.path.join(self.folder, "Call 2026-12-22 at 18.00.00.transcript.json"))
        self.assertEqual(call_index.sync(emb, folder=self.folder, db=db), (1, 1))

    def test_openai_compatible_provider(self):
        seen = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["content-length"])))
                seen.append((self.path, self.headers.get("authorization"), body))
                data = [{"index": i, "embedding": [1.0, float(len(t) % 7), 0.5]} for i, t in enumerate(body["input"])]
                out = json.dumps({"data": list(reversed(data))}).encode()
                self.send_response(200)
                self.send_header("content-type", "application/json")
                self.end_headers()
                self.wfile.write(out)

            def log_message(self, *a):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            os.environ["CALLGREP_OPENAI_BASE"] = "http://127.0.0.1:%d/v1" % server.server_port
            os.environ["OPENAI_API_KEY"] = "sk-test"
            emb = call_index.Embedder(provider="openai")
            vecs = emb.embed(["a", "bbbbbbbb"], "document")
            self.assertEqual(vecs[0], [1.0, 1.0, 0.5])  # re-sorted by index
            self.assertEqual(seen[0][0], "/v1/embeddings")
            self.assertEqual(seen[0][1], "Bearer sk-test")
            self.assertEqual(seen[0][2]["model"], "text-embedding-3-small")
        finally:
            server.shutdown()


FAKE_LLAMA = """\
#!%s
import http.server, json, os, sys
a, here = sys.argv, os.path.dirname(os.path.abspath(__file__))
def note(text):
    with open(os.path.join(here, "events"), "a") as fh:
        fh.write(text + "\\n")
note("start %%d" %% os.getpid())
if os.path.exists(os.path.join(here, "crash")):
    sys.exit(1)
class Handler(http.server.BaseHTTPRequestHandler):
    loading = 2
    def reply(self, code, body):
        self.send_response(code); self.end_headers(); self.wfile.write(json.dumps(body).encode())
    def do_GET(self):
        Handler.loading -= 1
        self.reply(503 if Handler.loading >= 0 else 200, {})
    def do_POST(self):
        texts = json.loads(self.rfile.read(int(self.headers["content-length"])))["input"]
        for t in texts:
            note("embed " + json.dumps(t))
        if os.path.exists(os.path.join(here, "fail")):
            return self.reply(500, {"error": "no"})
        self.reply(200, {"data": [{"index": i, "embedding": [1.0, float("invoice" in t.lower()) * 5]}
                                  for i, t in enumerate(texts)]})
    def log_message(self, *a):
        pass
http.server.HTTPServer((a[a.index("--host") + 1], int(a[a.index("--port") + 1])), Handler).serve_forever()
"""


class LocalModelTests(unittest.TestCase):
    """The local model must run only while something is being embedded."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.bin = os.path.join(self.tmp.name, "bin")
        self.folder = os.path.join(self.tmp.name, "rec")
        models = os.path.join(self.tmp.name, "Library", "Application Support", "CallRecorder", "models")
        for d in (self.bin, self.folder, models):
            os.makedirs(d)
        write_exe(os.path.join(self.bin, "llama-server"), FAKE_LLAMA % sys.executable)
        write_text(os.path.join(models, call_index.DEFAULT_MODELS["local"]), "")
        sample_call(self.folder, "Call 2026-12-20 at 09.00.00", [seg(0, "Me", "The invoice is due Friday.")])
        sample_call(self.folder, "Call 2026-12-21 at 09.00.00", [seg(0, "Me", "The logo should be blue.")])

    def tool(self, script, *args, stdin=None):
        env = {k: v for k, v in os.environ.items() if not k.startswith("CALLGREP_")}
        env.update(HOME=self.tmp.name, CALLGREP_DIR=self.folder, PATH=self.bin + os.pathsep + env.get("PATH", ""))
        return subprocess.run([sys.executable, "-I", os.path.join(TOOLS, script)] + list(args), env=env, input=stdin,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)

    def events(self, kind):
        try:
            with open(os.path.join(self.bin, "events")) as fh:
                return [line[len(kind) + 1:].strip() for line in fh if line.startswith(kind + " ")]
        except OSError:
            return []

    def check_all_stopped(self, starts):
        pids = self.events("start")
        self.assertEqual(len(pids), starts)
        for pid in pids:
            with self.assertRaises(ProcessLookupError):
                os.kill(int(pid), 0)

    def test_starts_once_for_indexing_then_stops(self):
        proc = self.tool("call_index.py", "index")
        self.assertEqual(proc.returncode, 0, proc.stderr.decode())
        self.assertIn("provider local:", proc.stderr.decode())
        self.assertEqual(len(self.events("embed")), 2)
        self.check_all_stopped(1)
        self.tool("call_index.py", "index")  # nothing new, so the model isn't started at all
        self.check_all_stopped(1)

    def test_mcp_search_starts_once_then_stops(self):
        call = {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": {"name": "search_calls", "arguments": {"query": "when is the invoice due"}}}
        proc = self.tool("mcp_server.py", stdin=(json.dumps(call) + "\n").encode())
        out = json.loads(json.loads(proc.stdout)["result"]["content"][0]["text"])
        self.assertEqual(out["results"][0]["call"], "Call 2026-12-20 at 09.00.00")
        self.assertTrue(json.loads(self.events("embed")[-1]).startswith("Instruct: "))
        self.check_all_stopped(1)

    def test_failures_leave_nothing_running(self):
        for starts, problem in enumerate(("fail", "crash"), 1):
            flag = os.path.join(self.bin, problem)
            write_text(flag, "")
            self.assertEqual(self.tool("call_index.py", "index").returncode, 3)
            os.remove(flag)
            self.check_all_stopped(starts)

    def test_speech_without_punctuation_is_split(self):
        chunks = call_index.chunk_transcript({"segments": [seg(0, "Me", "word " * 2000)]})
        self.assertTrue(all(len(c["text"]) < 1000 for c in chunks))
        self.assertEqual(sum(c["text"].count("word") for c in chunks), 2000)


class McpServerTests(unittest.TestCase):
    def rpc(self, folder, messages, extra_env=None, home=None):
        payload = "".join(json.dumps(m) + "\n" for m in messages)
        env = dict(os.environ, CALLGREP_DIR=folder, CALLGREP_EMBEDDINGS="basic",
                   HOME=home or folder, CALLGREP_INDEX=os.path.join(home or folder, "index.sqlite"))
        env.update(extra_env or {})
        proc = subprocess.run([sys.executable, "-I", os.path.join(TOOLS, "mcp_server.py")],
                              input=payload.encode(), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=env, timeout=60)
        return [json.loads(line) for line in proc.stdout.decode().splitlines() if line.strip()]

    def test_semantic_search_tool(self):
        with tempfile.TemporaryDirectory() as home:
            folder = os.path.join(home, "rec")
            os.makedirs(folder)
            sample_call(folder, "Call 2026-12-21 at 12.30.00", [
                seg(0, "Me", "What is the budget for the mobile app?"),
                seg(70, "Speaker B", "We approved twelve thousand for the app phase."),
            ])
            sample_call(folder, "Call 2026-12-22 at 12.30.00", [
                seg(0, "Speaker A", "The app budget for Acme was approved too."),
            ])
            write_json(os.path.join(folder, "Call 2026-12-21 at 12.30.00.meta.json"), {"client": "Globex"})
            write_json(os.path.join(folder, "Call 2026-12-22 at 12.30.00.meta.json"), {"client": "Acme"})
            replies = self.rpc(folder, [
                {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                 "params": {"name": "search_calls", "arguments": {"query": "app budget approved", "client": "globex"}}},
                {"jsonrpc": "2.0", "id": 2, "method": "tools/call",
                 "params": {"name": "list_clients", "arguments": {}}},
                {"jsonrpc": "2.0", "id": 3, "method": "tools/call",
                 "params": {"name": "list_calls", "arguments": {"client": "Acme"}}},
                {"jsonrpc": "2.0", "id": 4, "method": "tools/call",
                 "params": {"name": "search_calls", "arguments": {"query": "app", "client": "Nobody"}}},
            ], home=home)
            clients = json.loads(replies[1]["result"]["content"][0]["text"])["clients"]
            write_json(os.path.join(folder, "Call 2026-12-21 at 12.30.00.meta.json"),
                       {"client": "Globex", "bookmarks": [{"t": 72, "label": "decision", "note": "budget"}]})
            marks = self.rpc(folder, [
                {"jsonrpc": "2.0", "id": 9, "method": "tools/call",
                 "params": {"name": "get_bookmarks", "arguments": {"client": "Globex"}}},
            ], home=home)
            mark = json.loads(marks[0]["result"]["content"][0]["text"])["bookmarks"][0]
            self.assertEqual((mark["time"], mark["label"]), ("00:01:12", "decision"))
            self.assertIn("twelve thousand", mark["transcript_around"])
            self.assertEqual(clients, [{"client": "Acme", "calls": 1}, {"client": "Globex", "calls": 1}])
            acme = json.loads(replies[2]["result"]["content"][0]["text"])["calls"]
            self.assertEqual([c["name"] for c in acme], ["Call 2026-12-22 at 12.30.00"])
            self.assertTrue(replies[3]["result"]["isError"])
            out = json.loads(replies[0]["result"]["content"][0]["text"])
            self.assertTrue(all(r["call"] == "Call 2026-12-21 at 12.30.00" for r in out["results"]))
            self.assertEqual(out["provider"], "basic:hashed-words-v1")
            self.assertIn("twelve thousand", out["results"][0]["text"])
            self.assertEqual(out["results"][0]["call"], "Call 2026-12-21 at 12.30.00")

    def test_delete_needs_app_confirmation(self):
        with tempfile.TemporaryDirectory() as home:
            folder = os.path.join(home, "rec")
            os.makedirs(folder)
            sample_call(folder, "Call 2026-12-01 at 10.00.00", [seg(0, "Me", "old call")])
            requests_dir = os.path.join(home, "Library", "Application Support", "CallRecorder", "delete-requests")

            # 1. nobody answers: pending, and nothing is deleted
            replies = self.rpc(folder, [
                {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                 "params": {"name": "request_delete_call", "arguments": {"call": "Call 2026-12-01 at 10.00.00"}}},
                {"jsonrpc": "2.0", "id": 2, "method": "tools/call",
                 "params": {"name": "request_delete_call", "arguments": {"call": "latest"}}},
            ], extra_env={"CALLGREP_DELETE_WAIT": "1"}, home=home)
            first = json.loads(replies[0]["result"]["content"][0]["text"])
            self.assertEqual(first["status"], "pending")
            self.assertTrue(replies[1]["result"]["isError"])
            self.assertTrue(os.path.exists(os.path.join(folder, "Call 2026-12-01 at 10.00.00.mov")))
            req = json.load(open(os.path.join(requests_dir, first["request_id"] + ".json")))
            self.assertEqual(req["call"], "Call 2026-12-01 at 10.00.00")

            # 2. the app answers (simulated) while the tool waits
            def fake_app():
                for _ in range(100):
                    for name in os.listdir(requests_dir):
                        if name.endswith(".json") and not name.endswith(".result.json") \
                                and not os.path.exists(os.path.join(requests_dir, name[:-5] + ".result.json")) \
                                and name[:-5] != first["request_id"]:
                            write_json(os.path.join(requests_dir, name[:-5] + ".result.json"),
                                       {"status": "declined"})
                            return
                    time.sleep(0.1)

            t = threading.Thread(target=fake_app)
            t.start()
            replies = self.rpc(folder, [
                {"jsonrpc": "2.0", "id": 3, "method": "tools/call",
                 "params": {"name": "request_delete_call", "arguments": {"call": "12-01"}}},
                {"jsonrpc": "2.0", "id": 4, "method": "tools/call",
                 "params": {"name": "delete_request_status", "arguments": {"request_id": first["request_id"]}}},
            ], extra_env={"CALLGREP_DELETE_WAIT": "10"}, home=home)
            t.join()
            self.assertEqual(json.loads(replies[0]["result"]["content"][0]["text"])["status"], "declined")
            self.assertEqual(json.loads(replies[1]["result"]["content"][0]["text"])["status"], "pending")

    def test_protocol_and_tools(self):
        with tempfile.TemporaryDirectory() as folder:
            base = os.path.join(folder, "Call 2026-12-25 at 10.30.15")
            open(base + ".mov", "w").close()
            doc = transcribe.build_document("Call 2026-12-25 at 10.30.15", "test", [
                {"start": 0, "end": 2, "speaker": "Me", "source": "mic", "text": "Let's ship the invoice module"},
                {"start": 3, "end": 5, "speaker": "Speaker A", "source": "call", "text": "Agreed, Friday works"},
            ])
            write_json(base + ".transcript.json", doc)
            write_text(base + ".transcript.md", transcribe.render_markdown(doc["call"], "test", doc["segments"]))
            write_text(os.path.join(folder, "Call 2026-12-20 at 09.00.00.mov"), "")

            replies = self.rpc(folder, [
                {"jsonrpc": "2.0", "id": 1, "method": "initialize",
                 "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}}},
                {"jsonrpc": "2.0", "method": "notifications/initialized"},
                {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
                {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "list_calls", "arguments": {}}},
                {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "get_transcript", "arguments": {"call": "latest"}}},
                {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "search_transcripts", "arguments": {"query": "friday"}}},
                {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "get_transcript", "arguments": {"call": "12-20"}}},
                {"jsonrpc": "2.0", "id": 7, "method": "nope"},
            ])
            by_id = {r["id"]: r for r in replies}
            self.assertEqual(len(replies), 7)  # the notification gets no reply
            self.assertEqual(by_id[1]["result"]["protocolVersion"], "2025-06-18")
            self.assertEqual({t["name"] for t in by_id[2]["result"]["tools"]},
                             {"list_calls", "get_transcript", "search_transcripts", "search_calls",
                              "request_delete_call", "delete_request_status", "list_clients", "get_bookmarks"})
            listed = json.loads(by_id[3]["result"]["content"][0]["text"])
            self.assertEqual(listed["count"], 2)
            self.assertEqual(listed["calls"][0]["name"], "Call 2026-12-25 at 10.30.15")
            self.assertEqual(listed["calls"][0]["speakers"], ["Me", "Speaker A"])
            self.assertIn("**Speaker A:** Agreed, Friday works", by_id[4]["result"]["content"][0]["text"])
            hits = json.loads(by_id[5]["result"]["content"][0]["text"])["hits"]
            self.assertEqual(hits[0]["speaker"], "Speaker A")
            self.assertTrue(by_id[6]["result"]["isError"])  # older call has no transcript
            self.assertEqual(by_id[7]["error"]["code"], -32601)


if __name__ == "__main__":
    unittest.main(verbosity=2)
