"""Local Qwen3-TTS server for the InfiniteVoice speech extension.

POST /speak  {"text": "...", "voice": "scottish_male_0", "apply": true, "radio": false}
  ("radio": true shortens pauses, for Infinite Flight's radio calls.)
  -> streams raw float32 little-endian mono PCM at 24 kHz, then closes.
GET  /health -> {"ok": true, "model": ..., "voices": [...]}
GET  /settings, POST /settings {"speed": 1.3, "volume": 1.0} -> playback settings
  (applied here when the request has "apply": true, else by the caller).

Only one generation runs at a time (one model on the GPU); requests wait their
turn so no line is dropped. A client that hangs up stops its own generation.
"""

import json
import os
import re
import select
import socket
import sys
import threading
from pathlib import Path
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import ctypes
from collections import deque
import mlx.core as mx
import numpy as np
from mlx_audio.tts.utils import load_model


def fast_thread():
    """Run this thread at the user-interactive QoS: speech is waited on live, so it should
    get performance cores and not be throttled like a background job."""
    try:
        ctypes.CDLL(None).pthread_set_qos_class_self_np(0x21, 0)  # QOS_CLASS_USER_INTERACTIVE
    except (OSError, AttributeError):
        pass


fast_thread()
from mlx_audio.utils import load_audio

MODEL = os.environ.get("QWENVOICE_MODEL", "mlx-community/Qwen3-TTS-12Hz-0.6B-Base-4bit")  # small model: ~3x lighter than 1.7B
HOST = os.environ.get("QWENVOICE_HOST", "127.0.0.1")
PORT = int(os.environ.get("QWENVOICE_PORT", "8822"))
VOICES_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "voices")

# Every voice is a copy of a real recording (voices/voices.json: reference clip + its
# transcript). The Base model copies the voice and accent from the clip.
# One fixed version of the model: a later upload to the same name is never picked up unseen.
REVISION = os.environ.get("QWENVOICE_MODEL_REVISION", "0d6bb6fe33f92d47a507e23b9148940e8366ab5b")
print(f"loading {MODEL}@{REVISION[:12]}", flush=True)
if os.path.isdir(MODEL):
    model_path = MODEL
else:
    from huggingface_hub import snapshot_download
    try:
        model_path = snapshot_download(MODEL, revision=REVISION, local_files_only=True)
    except Exception:
        print("downloading the voice model (about 1.6 GB, first run only)", flush=True)
        model_path = snapshot_download(MODEL, revision=REVISION)
model = load_model(Path(model_path))
# Keep the model in RAM. Between lines the game and everything else push idle memory out to
# swap; reading it back in made each line start slowly and generate slower than real time.
# Wired memory is never paged out. Also cap MLX's buffer cache, which otherwise grows to
# several GB while speaking and adds to the memory pressure.
mx.set_wired_limit(min(3 << 30, mx.device_info()["max_recommended_working_set_size"]))
mx.set_cache_limit(512 << 20)
with open(os.path.join(VOICES_DIR, "voices.json")) as f:
    VOICES = json.load(f)
# Short (~10 s) cuts of each recording: the model re-reads the sample on every line, so a
# short one is much cheaper. Full recordings stay in voices/ (QWENVOICE_FULL_REFS=1 uses them).
FULL = os.environ.get("QWENVOICE_FULL_REFS") == "1"
REFS = {k: (load_audio(os.path.join(VOICES_DIR, v["ref"] if FULL else v["ref_short"]), sample_rate=model.sample_rate),
            v["text"] if FULL else v["text_short"])
        for k, v in VOICES.items()}
SPEAKERS = sorted(VOICES)


TEMPERATURE = float(os.environ.get("QWENVOICE_TEMPERATURE", "0.5"))


def generate(text: str, voice: str):
    ref_audio, ref_text = REFS[voice]
    # Cap the length (12.5 tokens per second of audio; speech is ~14 characters a second): the small model can occasionally
    # keep talking past the end of the text, which would tie the GPU up for nothing.
    max_tokens = int(12.5 * (len(text) / 10 + 1.5))
    # Calmer sampling than the model's default (0.9): at 0.9 the small 4-bit model now and then
    # garbles a word ("JetBlue" → "Jet Lou") or babbles a whole line ("but but but").
    return model.generate(text=text, ref_audio=ref_audio, ref_text=ref_text, lang_code="english",
                          stream=True, streaming_interval=0.4, max_tokens=max_tokens,
                          temperature=TEMPERATURE)


# Warm up the exact path requests use so the first line isn't slow.
for _ in generate("Radio check, ready.", "ryan"):
    pass
print(f"ready on {HOST}:{PORT}, {len(SPEAKERS)} voices", flush=True)

gen_lock = threading.Lock()

# Playback settings, set from the InfiniteVoice menu bar app and read by the router in the game.
SETTINGS_PATH = os.path.expanduser("~/Library/Application Support/InfiniteVoice/settings.json")
SETTINGS_DEFAULTS = {"speed": 1.0, "volume": 1.0}
SETTINGS_LIMITS = {"speed": (0.75, 2.0), "volume": (0.0, 2.0)}


def load_settings() -> dict:
    try:
        with open(SETTINGS_PATH) as f:
            saved = json.load(f)
    except (OSError, ValueError):
        saved = {}
    return {k: float(saved.get(k, v)) for k, v in SETTINGS_DEFAULTS.items()}


settings = load_settings()


def spoken_form(text: str) -> str:
    """Small fixes so radio phraseology reads naturally."""
    text = re.sub(r"\s+", " ", text).strip()
    return text


# Words a piece must not end on: the model hears an unfinished phrase and rambles on.
_DANGLING = set("""a an the and or but nor so yet of to in on at by for with from into onto over under
about as than that which who whom whose this these those my your his her its our their is are was
were be been being has have had do does did will would can could shall should may might must not
no very just even if then because while when where all some any each every""".split())


def _wrap(piece: str, limit: int) -> list:
    """Break a long piece near `limit` characters: at a comma if there is one in the last
    half, else between words, never right after a dangling word like "a" or "the"."""
    out, rest = [], piece.strip()
    while len(rest) > limit:
        words = rest.split()
        cut, length = 0, 0
        for i, w in enumerate(words):  # most words that fit
            if length + len(w) + (1 if i else 0) > limit and i:
                break
            length += len(w) + (1 if i else 0)
            cut = i + 1
        comma = [i + 1 for i in range(cut) if words[i].endswith(",") and i + 1 >= cut // 2]
        if comma:
            cut = comma[-1]
        else:
            while cut > 2 and words[cut - 1].lower().strip(",;:") in _DANGLING:
                cut -= 1
        out.append(" ".join(words[:cut]))
        rest = " ".join(words[cut:])
    return out + ([rest] if rest else [])


def sentences(text: str, min_len: int = 40, first_max: int = 60, max_len: int = 140) -> list:
    """Split long text into pieces so speech can start quickly: sentence ends first, then
    commas/words. The first piece is kept short so the first sound comes fast; short bits
    join the next so prosody stays natural."""
    parts, cur = [], ""
    for piece in re.split(r"(?<=[.!?;:])\s+|\n+", text):
        cur = f"{cur} {piece}".strip() if cur else piece.strip()
        if len(cur) >= min_len:
            parts.append(cur)
            cur = ""
    if cur:
        if parts and len(cur) < 15:
            parts[-1] += " " + cur
        else:
            parts.append(cur)
    out = []
    for p in parts or [text]:
        if not out and len(p) > first_max:
            head = _wrap(p, first_max)[0]
            out.append(head)
            p = p[len(head):].strip()
            if not p:
                continue
        n = -(-len(p) // max_len)  # pieces needed; make them about equal in length
        out.extend(_wrap(p, len(p) // n + 12))
    # A very short tail joins the piece before it.
    if len(out) > 1 and len(out[-1]) < 20:
        out[-2] += " " + out.pop()
    return out


def time_stretch(x: np.ndarray, rate: float) -> np.ndarray:
    """Speeds speech up (rate > 1) or slows it down without changing pitch (WSOLA)."""
    if abs(rate - 1.0) < 0.01 or x.size < 4096:
        return x
    n, hop_out, tol = 1024, 512, 256
    hop_in = hop_out * rate
    win = np.hanning(n).astype(np.float32)
    x = np.concatenate([np.zeros(tol, np.float32), x, np.zeros(n + tol, np.float32)])
    frames = int((x.size - n - 2 * tol) / hop_in)
    out = np.zeros(frames * hop_out + n, np.float32)
    norm = np.zeros_like(out)
    prev_tail = None
    for k in range(frames):
        c = int(k * hop_in) + tol
        if prev_tail is None:
            d = 0
        else:  # pick the offset that best continues the previous frame's waveform
            seg = x[c - tol:c + tol + hop_out]
            corr = np.correlate(seg, prev_tail, mode="valid")
            d = int(np.argmax(corr)) - tol
        start = c + d
        frame = x[start:start + n]
        out[k * hop_out:k * hop_out + n] += frame * win
        norm[k * hop_out:k * hop_out + n] += win
        prev_tail = x[start + hop_out:start + hop_out + hop_out]
    norm[norm < 1e-3] = 1.0
    return out / norm


# Learned per voice from earlier calls: seconds of raw audio per character, and the share of it
# left after pauses are squeezed. A radio call is one piece, so nothing is measured until it is
# done; a good guess decides when playback can start without running out mid-call.
PER_CHAR: dict = {}
KEPT: dict = {}


# How fast recent chunks were made (seconds of audio per second), newest last, with the time.
# Shows how much of the graphics chip the game leaves, and how unsteady that is.
RATES: deque = deque(maxlen=20)


def slow_rate(now: float):
    """The slow end of generation speed: the lowest quarter of the last few minutes, or the
    newest chunk if that was slower (the game may have just got busier). None = too few."""
    r = [v for t, v in list(RATES) if now - t < 300]
    return min(sorted(r)[len(r) // 4], r[-1]) if len(r) >= 4 else None


def can_start(buffered: float, raw: float, est: float, kept: float, speed: float, rate: float, slow) -> bool:
    """Whether playback can begin now without running dry before the rest is generated.
    rate: this call's average so far, including its slow start. slow: slow_rate()."""
    rest = max(0.0, est - raw)                    # audio still to generate
    play = buffered + rest * kept / speed         # audio still to play
    # Wide margin: Infinite Flight shares the graphics chip, and when it takes more mid-line,
    # generation slows and playback would otherwise run dry (stutters, clipped words).
    if buffered >= 1.5 and play * 0.85 >= rest / max(0.05, rate) * 1.5 + 0.5:
        return True
    # Keeping up comfortably even at its slowest lately: a small head start is enough.
    return slow is not None and slow >= 1.5 and buffered >= 0.7 and play * 0.85 >= rest / slow * 1.2 + 0.3


class PauseSqueeze:
    """Shortens pauses as audio streams: any quiet stretch longer than `keep` seconds is cut
    to `keep`. Radio calls run words together; the voices pause between spelled letters and
    digits (November ... six ... two), which made callsigns slow."""

    def __init__(self, sr: int, keep: float = 0.09, floor: float = 0.012):
        self.n = sr // 100                      # 10 ms frames
        self.keep = int(keep * 100)             # frames of quiet kept per pause
        self.floor = floor                      # RMS below this is quiet (about -38 dBFS)
        self.rest = np.zeros(0, np.float32)
        self.quiet = 0

    def push(self, a):
        a = np.concatenate([self.rest, a])
        whole = a.size // self.n * self.n
        self.rest = a[whole:]
        if not whole:
            return np.zeros(0, np.float32)
        frames = a[:whole].reshape(-1, self.n)
        out = []
        for f in frames:
            if np.sqrt(np.mean(f * f)) < self.floor:
                self.quiet += 1
                if self.quiet > self.keep:
                    continue
            else:
                self.quiet = 0
            out.append(f)
        return np.concatenate(out) if out else np.zeros(0, np.float32)

    def finish(self):
        a, self.rest = self.rest, np.zeros(0, np.float32)
        return a


class StreamStretch:
    """time_stretch() for audio that arrives in chunks: same WSOLA frames, but each push()
    returns the output that is already final, so stretched speech can be sent while the
    rest is still being generated."""

    def __init__(self, rate: float):
        self.rate = rate
        self.passthrough = abs(rate - 1.0) < 0.01
        self.n, self.hop_out, self.tol = 1024, 512, 256
        self.hop_in = self.hop_out * rate
        self.win = np.hanning(self.n).astype(np.float32)
        self.x = np.zeros(self.tol, np.float32)
        self.out = np.zeros(0, np.float32)
        self.norm = np.zeros(0, np.float32)
        self.k = 0
        self.emitted = 0
        self.prev_tail = None

    def _frames(self, limit):
        n, hop_out, tol = self.n, self.hop_out, self.tol
        while True:
            c = int(self.k * self.hop_in) + tol
            if c + tol + n > limit:
                return
            if self.prev_tail is None:
                d = 0
            else:
                seg = self.x[c - tol:c + tol + hop_out]
                d = int(np.argmax(np.correlate(seg, self.prev_tail, mode="valid"))) - tol
            start = c + d
            o = self.k * hop_out
            if self.out.size < o + n:
                grow = o + n - self.out.size + 24000
                self.out = np.concatenate([self.out, np.zeros(grow, np.float32)])
                self.norm = np.concatenate([self.norm, np.zeros(grow, np.float32)])
            self.out[o:o + n] += self.x[start:start + n] * self.win
            self.norm[o:o + n] += self.win
            self.prev_tail = self.x[start + hop_out:start + 2 * hop_out]
            self.k += 1

    def _take(self, end):
        if end <= self.emitted:
            return np.zeros(0, np.float32)
        nm = self.norm[self.emitted:end].copy()
        nm[nm < 1e-3] = 1.0
        y = self.out[self.emitted:end] / nm
        self.emitted = end
        return y

    def push(self, a: np.ndarray) -> np.ndarray:
        if self.passthrough:
            return a
        self.x = np.concatenate([self.x, a])
        self._frames(self.x.size)
        return self._take(self.k * self.hop_out)  # everything before frame k is complete

    def finish(self) -> np.ndarray:
        if self.passthrough:
            return np.zeros(0, np.float32)
        self.x = np.concatenate([self.x, np.zeros(self.n + self.tol, np.float32)])
        self._frames(self.x.size)
        return self._take(min(self.out.size, (self.k - 1) * self.hop_out + self.n) if self.k else 0)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"

    def log_message(self, fmt, *args):
        pass

    def _json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith("/health"):
            self._json(200, {"ok": True, "model": MODEL, "voices": SPEAKERS})
        elif self.path.startswith("/settings"):
            self._json(200, settings)
        else:
            self._json(404, {"error": "not found"})

    def client_gone(self) -> bool:
        """True once the caller has hung up (speech cancelled), so the GPU stops on it."""
        try:
            r, _, _ = select.select([self.connection], [], [], 0)
            return bool(r) and self.connection.recv(1, socket.MSG_PEEK) == b""
        except OSError:
            return True

    def speak_paced(self, text: str, voice: str, t0: float, radio: bool = False):
        """Speech for the extension, with the menu bar's speed and volume applied.

        Text is generated piece by piece on a worker thread; audio is time-stretched as it
        streams (StreamStretch) and queued in small chunks. Playback runs at `speed` (e.g.
        1.25x) and the model may make about that much, so the start is held until, at the
        measured generation rate, the rest will arrive before playback needs it. After
        that, everything plays without stopping."""
        speed, volume = settings["speed"], settings["volume"]
        # A radio call is one breath: split into pieces, each piece got its own sentence ending
        # and the call sounded like several statements. Long text is still split.
        parts = [text] if radio and len(text) <= 200 else sentences(text)
        total_chars = sum(len(p) for p in parts)
        sr = model.sample_rate
        ready, cv = [], threading.Condition()
        st = {"raw": 0.0, "raw_done": 0.0, "chars_done": 0, "done": False, "stop": False,
              "first": None, "gen_start": None, "samples": 0, "buffered": 0.0, "kept": 0.0}
        squeeze = PauseSqueeze(sr) if radio else None

        def put(y):
            if y.size:
                y = np.clip(y * volume, -1, 1).astype("<f4")
                with cv:
                    ready.append(y.tobytes())
                    st["buffered"] += y.size / sr
                    cv.notify_all()

        def produce():
            fast_thread()
            with gen_lock:
                st["gen_start"] = last = time.time()
                try:
                    for part in parts:
                        if st["stop"]:  # hung up while waiting its turn
                            return
                        ss = StreamStretch(speed)
                        fresh = True
                        for r in generate(part, voice):
                            if st["stop"]:
                                return
                            a = np.asarray(r.audio, dtype=np.float32).reshape(-1)
                            if st["first"] is None:
                                st["first"] = time.time() - t0
                            now = time.time()
                            if not fresh and a.size >= 0.3 * sr:  # a part's first chunk includes its setup
                                RATES.append((now, a.size / sr / max(1e-3, now - last)))
                            last, fresh = now, False
                            st["samples"] += a.size
                            st["raw"] += a.size / sr
                            if squeeze:
                                a = squeeze.push(a)
                            st["kept"] += a.size / sr
                            put(ss.push(a))
                        if squeeze:
                            tail = squeeze.finish()
                            st["kept"] += tail.size / sr
                            put(ss.push(tail))
                        put(ss.finish())
                        with cv:
                            st["raw_done"] = st["raw"]
                            st["chars_done"] += len(part)
                    if st["raw"] > 1 and total_chars:
                        pc = st["raw"] / total_chars
                        PER_CHAR[voice] = pc if voice not in PER_CHAR else 0.7 * PER_CHAR[voice] + 0.3 * pc
                        if radio:
                            k = st["kept"] / st["raw"]
                            KEPT[voice] = k if voice not in KEPT else 0.7 * KEPT[voice] + 0.3 * k
                finally:
                    with cv:
                        st["done"] = True
                        cv.notify_all()

        worker = threading.Thread(target=produce, daemon=True)
        worker.start()
        started = False
        try:
            while True:
                with cv:
                    cv.wait(0.1)
                    done = st["done"]
                    if not started and (done or st["buffered"] >= 0.7):
                        if done:
                            started = True
                        else:
                            # Seconds of audio per character: this voice's so far, else a typical 0.075.
                            per_char = st["raw_done"] / st["chars_done"] if st["chars_done"] else PER_CHAR.get(voice, 0.075)
                            est = max(st["raw"], per_char * total_chars)
                            rate = st["raw"] / max(0.05, time.time() - st["gen_start"])
                            # share left after squeezing pauses: this call's once it has 1.5 s, else learned
                            kept = st["kept"] / st["raw"] if st["raw"] > 1.5 else KEPT.get(voice, 1.0) if radio else 1.0
                            started = can_start(st["buffered"], st["raw"], est, kept, speed, rate, slow_rate(time.time()))
                    batch = []
                    if started:
                        batch, ready[:] = ready[:], []
                if self.client_gone():
                    break
                for b in batch:
                    self.wfile.write(b)
                if batch:
                    self.wfile.flush()
                if done and not batch:
                    with cv:
                        if not ready:
                            break
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            st["stop"] = True
        worker.join()
        return st["first"], st["samples"]

    def do_POST(self):
        if self.path.startswith("/settings"):
            try:
                req = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
                for k, (lo, hi) in SETTINGS_LIMITS.items():
                    if k in req:
                        settings[k] = min(hi, max(lo, float(req[k])))
            except (ValueError, TypeError):
                return self._json(400, {"error": "bad settings"})
            os.makedirs(os.path.dirname(SETTINGS_PATH), exist_ok=True)
            with open(SETTINGS_PATH + ".tmp", "w") as f:
                json.dump(settings, f)
            os.replace(SETTINGS_PATH + ".tmp", SETTINGS_PATH)
            return self._json(200, settings)
        if not self.path.startswith("/speak"):
            return self._json(404, {"error": "not found"})
        try:
            req = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        except ValueError:
            return self._json(400, {"error": "bad json"})
        text = spoken_form(str(req.get("text", "")))
        voice = str(req.get("voice") or "ryan").lower()
        voice = {"serena": "american_female_0", "vivian": "american_female_1"}.get(voice, voice)  # retired voices
        if voice not in SPEAKERS:
            voice = "ryan"

        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("X-Sample-Rate", str(model.sample_rate))
        self.end_headers()
        if not text:
            return

        t0 = time.time()
        apply = bool(req.get("apply"))
        if not apply:
            # Preview path (menu bar app): plain streaming, the app applies speed/volume.
            first, samples = None, 0
            fast_thread()
            with gen_lock:
                try:
                    for r in generate(text, voice):
                        a = np.asarray(r.audio, dtype=np.float32).reshape(-1)
                        first = first if first is not None else time.time() - t0
                        samples += a.size
                        self.wfile.write(a.astype("<f4").tobytes())
                        self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError):
                    pass
        else:
            first, samples = self.speak_paced(text, voice, t0, radio=bool(req.get("radio")))
        print(f"{voice}: {len(text)} chars first={first and round(first, 2)}s audio={samples / model.sample_rate:.1f}s total={time.time() - t0:.1f}s", flush=True)


if __name__ == "__main__":
    # The speech extension reaches this through the InfiniteVoice app's relay
    # (extensions may not use the network themselves).
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
