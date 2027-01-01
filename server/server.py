"""Local voice server (Pocket TTS or Qwen3-TTS) for the InfiniteVoice speech extension.

POST /speak  {"text": "...", "voice": "scottish_male_0", "apply": true, "radio": false}
  ("radio": true shortens pauses, for Infinite Flight's radio calls.)
  -> streams raw float32 little-endian mono PCM at 24 kHz, then closes.
GET  /health -> {"ok": true, "model": ..., "voices": [...]}
GET  /settings, POST /settings {"speed": 1.3, "volume": 1.0, "model": "pocket"} -> settings
  (speed and volume are applied here when the request has "apply": true, else by the caller).
  A new model is downloaded if needed while the old one keeps speaking; "active" is the one
  speaking now, "switching" says what is being waited for, "error" why a switch failed.

Only one generation runs at a time (one model on the GPU); requests wait their
turn so no line is dropped. A client that hangs up stops its own generation.
"""

import gc
import json
import os
import queue
import re
import select
import socket
import sys
import threading
from pathlib import Path
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import ctypes
from collections import OrderedDict, deque
import mlx.core as mx
import numpy as np
from mlx_audio.lm.models.cache import KVCache
from mlx_audio.tts.models.pocket_tts.pocket_tts import prepare_text_prompt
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

HOST = os.environ.get("QWENVOICE_HOST", "127.0.0.1")
PORT = int(os.environ.get("QWENVOICE_PORT", "8822"))
VOICES_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "voices")

SR = 24000  # both models speak at 24 kHz

# Every voice is a copy of a real recording (voices/voices.json: reference clip + its
# transcript), voice and accent. These are short (~10 s) cuts of the recordings: a model listens
# to the sample first, so a short one is much cheaper.
# The delivery is copied too: people reading aloud sound like it, and a clip must end where the
# speaker's pitch drops, or calls end on a rise like a question.
with open(os.path.join(VOICES_DIR, "voices.json")) as f:
    VOICES = json.load(f)
SPEAKERS = sorted(VOICES)


def clip(name):
    return load_audio(os.path.join(VOICES_DIR, VOICES[name]["ref_short"]), sample_rate=SR)


class Pocket:
    """Pocket TTS: small, and about three times faster than Qwen3-TTS 0.6B.

    The library's loop (Model.generate) with the same model and sampling, but the first sound
    comes sooner and it runs faster: each step is prepared while the graphics chip works on the
    one before, sound is made a few frames at a time, and prepared voices are kept."""

    CHUNK = 5     # frames (80 ms each) per piece of audio
    KEEP = 40     # prepared voices kept, about 6 MB each

    def __init__(self, model):
        self.m, self.voices = model, OrderedDict()

    def voice(self, name):
        """The model's memory after hearing the voice's recording (0.2 s to make)."""
        if name not in self.voices:
            heard = self.m.get_state_for_audio_prompt(clip(name))["flow_cache"]
            kept = [(c.keys[..., :c.offset, :], c.values[..., :c.offset, :]) for c in heard]
            mx.eval(kept)
            self.voices[name] = kept
            if len(self.voices) > self.KEEP:
                self.voices.popitem(last=False)
        self.voices.move_to_end(name)
        cache = []
        for keys, values in self.voices[name]:
            c = KVCache()
            c.keys, c.values, c.offset = keys, values, keys.shape[2]
            cache.append(c)
        return {"flow_cache": cache}

    def __call__(self, text, name, max_frames):
        """Yields audio as float32 arrays."""
        m, lm, state = self.m, self.m.flow_lm, self.voice(name)
        text, extra = prepare_text_prompt(text)
        extra += 2  # frames after the model says it's done, as in the library
        m.mimi.reset_state()
        m._run_flow_lm(model_state=state, text_tokens=lm.conditioner.prepare(text).tokens)

        def step(x):
            out = m._run_flow_lm(model_state=state, backbone_input_latents=x)
            mx.async_eval(*out)
            return out

        def audio(frames):
            x = mx.concatenate(frames, axis=1) * lm.emb_std + lm.emb_mean
            return np.array(m.mimi.decode_step(m.mimi.quantizer(x.transpose(0, 2, 1)))[0, 0], dtype=np.float32)

        frames, end = [], None
        now = step(mx.full((1, 1, lm.ldim), float("nan"), dtype=mx.float32))  # NaN marks the start
        for i in range(max_frames):
            ahead = step(now[0])
            if end is None and now[1].item():
                end = i
            if end is not None and i >= end + extra:
                break
            frames.append(now[0])
            if len(frames) == self.CHUNK:
                yield audio(frames)
                frames = []
            now = ahead
        if frames:
            yield audio(frames)


class Qwen:
    """Qwen3-TTS: bigger and slower.

    The library's voice-cloning loop (Model._generate_icl) with the same model and sampling, but
    faster. Most of the library's time goes on the processor preparing many small steps, so here
    a frame's 15 small-model passes are one compiled function, and each frame is prepared while
    the graphics chip works on the one before it."""

    CHUNK = 5        # frames per piece of audio (0.4 s)
    TOP_K, PENALTY, RECENT = 50, 1.5, 64  # the library's sampling settings
    # Calmer than the model's default (0.9): at 0.9 the small 4-bit model now and then garbles a
    # word ("JetBlue" → "Jet Lou") or babbles a whole line ("but but but").
    TEMPERATURE = 0.5

    def __init__(self, model):
        self.m, self.talker = model, model.talker
        self.cp, self.cfg = model.talker.code_predictor, model.config.talker_config
        self.eos = self.cfg.codec_eos_token_id
        self.banned = mx.array([[[i for i in range(self.cfg.vocab_size - 1024, self.cfg.vocab_size) if i != self.eos]]])
        self.frame = mx.compile(self._frame, inputs=mx.random.state, outputs=mx.random.state)
        self.clips = {}
        # The voice's fingerprint was worked out again for every call; keep it.
        embed, known = model.extract_speaker_embedding, {}

        def cached(audio, sr=SR):
            if id(audio) not in known:  # self.clips keeps every clip alive, so ids stay unique
                known[id(audio)] = embed(audio, sr)
            return known[id(audio)]
        model.extract_speaker_embedding = cached

    def _sample(self, logits):
        logits = logits / self.TEMPERATURE
        kth = mx.topk(logits, self.TOP_K, axis=-1).min(axis=-1, keepdims=True)
        return mx.random.categorical(mx.where(logits < kth, -mx.inf, logits))[:, None]

    def _frame(self, first, hidden):
        """The other 15 codes of a frame, and the sum of all 16 embeddings (the next input)."""
        cp, base = self.cp, self.cp.config.rope_theta
        layers = cp.model.layers
        kv = [None] * len(layers)
        embed = self.talker.get_input_embeddings()(first)
        x, codes, total, offset = mx.concatenate([hidden, embed], axis=1), [first], embed, 0
        for i in range(self.cfg.num_code_groups - 1):
            if cp.small_to_mtp_projection is not None:
                x = cp.small_to_mtp_projection(x)
            n = x.shape[1]
            for j, layer in enumerate(layers):
                a, y = layer.self_attn, layer.input_layernorm(x)
                q = a.q_norm(a.q_proj(y).reshape(1, n, a.num_heads, -1)).transpose(0, 2, 1, 3)
                k = a.k_norm(a.k_proj(y).reshape(1, n, a.num_kv_heads, -1)).transpose(0, 2, 1, 3)
                v = a.v_proj(y).reshape(1, n, a.num_kv_heads, -1).transpose(0, 2, 1, 3)
                q = mx.fast.rope(q, a.head_dim, traditional=False, base=base, scale=1.0, offset=offset)
                k = mx.fast.rope(k, a.head_dim, traditional=False, base=base, scale=1.0, offset=offset)
                if kv[j]:
                    k, v = mx.concatenate([kv[j][0], k], axis=2), mx.concatenate([kv[j][1], v], axis=2)
                kv[j] = (k, v)
                o = mx.fast.scaled_dot_product_attention(q, k, v, scale=a.scale, mask="causal" if n > 1 else None)
                x = x + a.o_proj(o.transpose(0, 2, 1, 3).reshape(1, n, -1))
                x = x + layer.mlp(layer.post_attention_layernorm(x))
            offset += n
            code = self._sample(cp.lm_head[i](cp.model.norm(x[:, -1:]))[:, 0])
            codes.append(code)
            x = cp.codec_embedding[i](code)
            total = total + x
        return mx.concatenate(codes, axis=1), total

    def __call__(self, text, name, max_frames):
        """Yields audio as float32 arrays."""
        if name not in self.clips:
            self.clips[name] = clip(name)
        x, _, pad, ref_codes = self.m._prepare_icl_generation_inputs(
            text=text, ref_audio=self.clips[name], ref_text=VOICES[name]["text_short"], language="english")
        decoder = self.m.speech_tokenizer.decoder
        decoder.reset_streaming_state()
        mx.async_eval(decoder.streaming_step(ref_codes[:, :, -25:]))
        cache, past = self.talker.make_cache(), []

        def step(x):
            logits, hidden = self.talker(x, cache=cache)
            logits = mx.put_along_axis(logits[:, -1:], self.banned, mx.array(-mx.inf, logits.dtype), axis=-1)
            if past:
                ids = mx.concatenate(past[-self.RECENT:], axis=1)[None]
                seen = mx.take_along_axis(logits, ids, axis=-1)
                seen = mx.where(seen < 0, seen * self.PENALTY, seen / self.PENALTY)
                logits = mx.put_along_axis(logits, ids, seen, axis=-1)
            first = self._sample(logits[:, 0])
            past.append(first)
            codes, embed = self.frame(first, hidden[:, -1:])
            out = (first, codes, embed + pad)
            mx.async_eval(*out)
            return out

        def audio(frames):
            return np.array(decoder.streaming_step(mx.stack(frames, axis=1).transpose(0, 2, 1)).squeeze(1)[0],
                            dtype=np.float32)

        frames, now = [], step(x)
        for i in range(max_frames):
            ahead = step(now[2]) if i + 1 < max_frames else None
            if now[0].item() == self.eos:
                break
            frames.append(now[1])
            if len(frames) == self.CHUNK:
                yield audio(frames)
                frames = []
            now = ahead
        if frames:
            yield audio(frames)

# One fixed version of each model: a later upload to the same name is never picked up unseen.
# "wired" and "cache" are bytes: see load().
MODELS = {
    "pocket": {"make": Pocket, "repo": "mlx-community/pocket-tts", "size": "230 MB",
               "revision": "cbf71d5f6657bbc3f4bc02f85ee408261225bec7", "wired": 1 << 30, "cache": 256 << 20},
    "qwen": {"make": Qwen, "repo": "mlx-community/Qwen3-TTS-12Hz-0.6B-Base-4bit", "size": "1.6 GB",
             "revision": "0d6bb6fe33f92d47a507e23b9148940e8366ab5b", "wired": 3 << 30, "cache": 512 << 20},
}
DEFAULT_MODEL = "pocket"
engine = None      # the loaded model; replaced only while holding gen_lock
status = {"active": "", "switching": "", "error": ""}  # shown in the menu


def generate(text: str, voice: str):
    """Yields the speech as float32 arrays. The length is capped (12.5 frames per second of audio;
    speech is ~14 characters a second): a model can occasionally keep talking past the end."""
    return engine(text, voice, int(12.5 * (len(text) / 10 + 1.5)))


def fetch(key: str, download=True) -> str:
    """The model's folder, downloading it the first time."""
    from huggingface_hub import snapshot_download
    repo, revision, size = (MODELS[key][k] for k in ("repo", "revision", "size"))
    try:
        return snapshot_download(repo, revision=revision, local_files_only=True)
    except Exception:
        if not download:
            raise
        print(f"downloading {repo} (about {size}, first time only)", flush=True)
        status["switching"] = f"Downloading the model ({size})…"
        return snapshot_download(repo, revision=revision)


def load(key: str, path: str):
    """Makes this the model that speaks. The old one is freed first, so both are never in memory."""
    global engine
    engine = None
    gc.collect()
    mx.clear_cache()
    print(f"loading {key} {MODELS[key]['repo']}@{MODELS[key]['revision'][:12]}", flush=True)
    # Keep the model in RAM. Between lines the game and everything else push idle memory out to
    # swap; reading it back in made each line start slowly and generate slower than real time.
    # Wired memory is never paged out. Also cap MLX's buffer cache, which otherwise grows to
    # several GB while speaking and adds to the memory pressure.
    mx.set_wired_limit(min(MODELS[key]["wired"], mx.device_info()["max_recommended_working_set_size"]))
    mx.set_cache_limit(MODELS[key]["cache"])
    engine = MODELS[key]["make"](load_model(Path(path)))
    # Warm up the exact path requests use so the first line isn't slow.
    for _ in generate("Radio check, ready.", "ryan"):
        pass
    for learned in (PER_CHAR, KEPT, RATES):  # how fast and how long: different for each model
        learned.clear()
    status["active"] = key


def switch(key: str):
    """Changes to another model. If that fails, the old one stays and the menu says why."""
    old = status["active"]
    if key == old or key != settings["model"]:  # already there, or changed again while waiting
        return
    try:
        status.update(switching="Loading the model…", error="")
        path = fetch(key)
        if key != settings["model"]:
            return
        status["switching"] = "Loading the model…"
        with gen_lock:
            try:
                load(key, path)
            except Exception:
                load(old, fetch(old))
                raise
        print(f"now using {key}", flush=True)
    except Exception as e:
        print(f"couldn't switch to {key}: {type(e).__name__}: {e}", flush=True)
        status["error"] = "Couldn't get that model. Check your internet connection and try again."
        if settings["model"] == key:
            settings["model"] = old
            save_settings()
    finally:
        status["switching"] = ""


gen_lock = threading.Lock()

# Playback settings, set from the InfiniteVoice menu bar app and read by the router in the game.
SETTINGS_PATH = os.path.expanduser("~/Library/Application Support/InfiniteVoice/settings.json")
SETTINGS_DEFAULTS = {"speed": 1.0, "volume": 1.0, "model": DEFAULT_MODEL}
SETTINGS_LIMITS = {"speed": (0.75, 2.0), "volume": (0.0, 2.0)}


def load_settings() -> dict:
    try:
        with open(SETTINGS_PATH) as f:
            saved = json.load(f)
    except (OSError, ValueError):
        saved = {}
    out = {k: float(saved.get(k, SETTINGS_DEFAULTS[k])) for k in SETTINGS_LIMITS}
    out["model"] = saved.get("model") if saved.get("model") in MODELS else DEFAULT_MODEL
    return out


def save_settings():
    os.makedirs(os.path.dirname(SETTINGS_PATH), exist_ok=True)
    with open(SETTINGS_PATH + ".tmp", "w") as f:
        json.dump(settings, f)
    os.replace(SETTINGS_PATH + ".tmp", SETTINGS_PATH)


settings = load_settings()
wanted: queue.Queue = queue.Queue()  # models asked for in the menu, for the main thread


def spoken_form(text: str) -> str:
    """Small fixes so radio phraseology reads naturally."""
    text = re.sub(r"\s+", " ", text).strip()
    return text


_NUMBERS = set("""zero one two three four five six seven eight nine niner ten eleven twelve thirteen fourteen
fifteen sixteen seventeen eighteen nineteen twenty thirty forty fifty sixty seventy eighty ninety
hundred thousand point number""".split())


def run_on(text: str, breath: int = 90) -> str:
    """A radio call without its commas, so it is said in one go as on a real frequency and not
    read out phrase by phrase. A pause stays between two numbers, which would be heard as one
    ("heading two one zero, two thousand"), and about every `breath` characters."""
    words, out, since = text.split(), [], 0
    for i, w in enumerate(words):
        since += len(w) + 1
        if w[-1] in ",.;" and i + 1 < len(words):
            both = all(x.lower().strip(",.;").split("-")[0] in _NUMBERS for x in (w, words[i + 1]))
            if both or since >= breath:
                since = 0
            else:
                w = w[:-1]
        out.append(w)
    return " ".join(w for w in out if w)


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


# When the model can't keep up with playback (the game is using the graphics chip), a call is
# spoken phrase by phrase, with the waits at its natural pauses. Otherwise a long call stayed
# silent until nearly all of it was made.
MIN_PHRASE = 0.8  # seconds: after a wait, at least this much is spoken before the next one
PHRASE_MARGIN = 1.35  # a phrase's length is a guess, and the game can take more of the chip


def phrase_left(text: str, at: float, per_char: float) -> float:
    """Raw seconds from `at` (seconds into the call) to the end of the phrase being spoken."""
    pos = int(at / per_char)
    # A phrase ending within a few letters is the one just spoken (the position is a guess).
    end = next((m.end() for m in re.finditer(r"[,.;:!?](?=\s)", text) if m.end() >= pos + 8), len(text))
    return max(0.0, end * per_char - at)


def last_dip(x, sr: int, floor: float) -> int:
    """Where the last quiet moment in x ends (30 ms below floor), or 0 if there is none."""
    n = sr // 100
    quiet = np.sqrt(np.mean(x[:x.size // n * n].reshape(-1, n) ** 2, axis=1)) < floor
    runs = np.flatnonzero(quiet[2:] & quiet[1:-1] & quiet[:-2])
    return int(runs[-1] + 2) * n if runs.size else 0


def release_to(sent: int, avail: int, marks: list, sr: int, head: float,
               safe: bool, keeps_up: bool, phrase_ok: bool) -> int:
    """How far (in samples) playback may be fed now. sent: fed so far. avail: made so far.
    marks: places in a pause where playback may wait. head: seconds fed but not yet played.
    safe: can_start(). keeps_up: the rest should arrive in time, without can_start's margin.
    phrase_ok: at least the phrase that starts here should."""
    if safe:
        return avail
    mark = max((m for m in marks if sent < m <= avail), default=None)
    if sent and sent not in marks:  # in the middle of a phrase: carry on to its end
        if mark or head > 0.05 or phrase_ok:
            return mark or avail
        return sent        # ran dry: one wait, not a stutter at every piece that arrives
    if head > 0.05 and mark:
        return mark
    if head > 0.3:  # at a pause with time to spare: decide later, when more is known
        return sent
    if (sent and keeps_up) or phrase_ok:
        return avail
    return mark if mark and mark - sent >= MIN_PHRASE * sr else sent


class PauseSqueeze:
    """Shortens pauses as audio streams. Radio calls run words together; the voices pause between
    spelled letters and digits (November ... six ... two), which made callsigns slow. A quiet
    stretch keeps its first `keep` seconds and SHARE of the rest, up to LONGEST: cutting them all
    to one length put every word group on the same beat, like a machine. keep=None cuts nothing.
    `marks` collects the middle of each real pause, in samples of the audio returned."""

    PAUSE = 12  # frames of quiet that make a real pause (stops inside words are shorter)
    SHARE = 0.4
    LONGEST = 28  # frames

    def __init__(self, sr: int, keep=0.09, floor: float = 0.012):
        self.n = sr // 100                      # 10 ms frames
        self.keep = int(keep * 100) if keep else 1 << 30  # frames of quiet kept per pause
        self.marks: list = []
        self.total = 0                          # samples returned so far
        self.floor = floor                      # RMS below this is quiet (about -38 dBFS)
        self.rest = np.zeros(0, np.float32)
        self.quiet = 0
        self.held: list = []                    # quiet past `keep`, until the pause's length is known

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
                if self.quiet == self.PAUSE:
                    kept = min(self.keep, self.PAUSE - 1)
                    self.marks.append(self.total + (len(out) - kept // 2) * self.n)
                if self.quiet > self.keep:
                    self.held.append(f)
                    continue
            else:
                if self.held:  # the end of the pause is kept, with the breath before the next word
                    more = min(round(len(self.held) * self.SHARE), self.LONGEST - self.keep)
                    out.extend(self.held[len(self.held) - more:])
                    self.held = []
                self.quiet = 0
            out.append(f)
        self.total += len(out) * self.n
        return np.concatenate(out) if out else np.zeros(0, np.float32)

    def finish(self):
        a, self.rest = self.rest, np.zeros(0, np.float32)
        self.total += a.size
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
            self._json(200, {"ok": True, "model": MODELS[status["active"]]["repo"], "voices": SPEAKERS})
        elif self.path.startswith("/settings"):
            self._json(200, settings | status)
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
        measured generation rate, the rest will arrive before playback needs it. If that
        takes too long, it is spoken phrase by phrase instead (see release_to)."""
        speed, volume = settings["speed"], settings["volume"]
        # A radio call is one breath: split into pieces, each piece got its own sentence ending
        # and the call sounded like several statements. Long text is still split.
        if radio:
            text = run_on(text)
        parts = [text] if radio and len(text) <= 200 else sentences(text)
        whole = " ".join(parts)
        total_chars = len(whole)
        sr = SR
        ready, cv = bytearray(), threading.Condition()  # all audio made so far
        marks = []  # samples into `ready` where playback may wait
        st = {"raw": 0.0, "raw_done": 0.0, "chars_done": 0, "done": False, "stop": False,
              "first": None, "gen_start": None, "samples": 0, "kept": 0.0,
              "spoke": None, "waits": 0, "t1": 0.0, "raw1": 0.0, "last": 0.0}
        squeeze = PauseSqueeze(sr, 0.09 if radio else None)

        def put(y):
            if y.size:
                y = np.clip(y * volume, -1, 1).astype("<f4")
                with cv:
                    ready.extend(y.tobytes())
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
                        out0, in0 = len(ready) // 4, squeeze.total
                        for a in generate(part, voice):
                            if st["stop"]:
                                return
                            if st["first"] is None:
                                st["first"] = time.time() - t0
                            now = time.time()
                            if not fresh and a.size >= 0.3 * sr:  # a part's first chunk includes its setup
                                RATES.append((now, a.size / sr / max(1e-3, now - last)))
                            last, fresh = now, False
                            st["samples"] += a.size
                            st["raw"] += a.size / sr
                            st["last"] = now
                            if not st["t1"]:
                                st["t1"], st["raw1"] = now, st["raw"]
                            a = squeeze.push(a)
                            st["kept"] += a.size / sr
                            with cv:
                                marks.extend(out0 + int(max(0, m - in0) / speed) for m in squeeze.marks)
                                squeeze.marks.clear()
                            put(ss.push(a))
                        tail = squeeze.finish()
                        st["kept"] += tail.size / sr
                        put(ss.push(tail))
                        put(ss.finish())
                        with cv:
                            marks.append(len(ready) // 4)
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
        sent, play_end = 0, 0.0  # samples fed to the player, and when it will have played them
        try:
            while True:
                with cv:
                    cv.wait(0.1)
                    done, avail, now = st["done"], len(ready) // 4, time.time()
                    head = max(0.0, play_end - now)
                    if done:
                        upto = avail
                    elif avail == sent:
                        upto = sent
                    else:
                        # Seconds of audio per character: this voice's so far, else a typical 0.075.
                        per_char = st["raw_done"] / st["chars_done"] if st["chars_done"] else PER_CHAR.get(voice, 0.075)
                        est = max(st["raw"], per_char * total_chars)
                        rate = st["raw"] / max(0.05, now - st["gen_start"])
                        # share left after squeezing pauses: this call's once it has 1.5 s, else learned
                        kept = st["kept"] / st["raw"] if st["raw"] > 1.5 else KEPT.get(voice, 1.0) if radio else 1.0
                        buffered = head + (avail - sent) / sr
                        rest = est - st["raw"]
                        slow = slow_rate(now)
                        safe = can_start(buffered, st["raw"], est, kept, speed, rate, slow)
                        # Speed without the slow start, and how much of the next phrase is still to come.
                        pace = (st["raw"] - st["raw1"]) / (st["last"] - st["t1"]) if st["last"] > st["t1"] else 0
                        at = sent / sr * speed / max(0.3, kept)
                        left = max(0.0, phrase_left(whole, at, per_char) - (st["raw"] - at)) * PHRASE_MARGIN
                        if pace and slow:
                            pace = min(pace, slow)
                        keeps_up = pace > 0 and buffered + rest * kept / speed >= rest / pace * 1.1 + 0.1
                        phrase_ok = (pace > 0 and (avail - sent) / sr >= MIN_PHRASE / 2
                                     and buffered + left * kept / speed >= left / pace + 0.4)
                        upto = release_to(sent, avail, marks, sr, head, safe, keeps_up, phrase_ok)
                        if upto == avail and not safe and upto not in marks:
                            # Feed only whole words, so that if it runs dry it is never mid-word.
                            dip = last_dip(np.frombuffer(bytes(ready[sent * 4:avail * 4]), "<f4"), sr, 0.02 * volume)
                            upto = sent + dip if dip or head > 0.2 else avail
                    batch = bytes(ready[sent * 4:upto * 4])
                if self.client_gone():
                    break
                if batch:
                    if st["spoke"] is None:
                        st["spoke"] = now - t0
                    elif now - play_end > 0.05:
                        st["waits"] += 1
                    play_end = max(now, play_end) + (upto - sent) / sr
                    sent = upto
                    self.wfile.write(batch)
                    self.wfile.flush()
                elif done:
                    break
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            st["stop"] = True
        worker.join()
        return st["first"], st["samples"], f" spoke={round(st['spoke'] or 0, 2)}s waits={st['waits']}"

    def do_POST(self):
        if self.path.startswith("/settings"):
            try:
                req = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
                for k, (lo, hi) in SETTINGS_LIMITS.items():
                    if k in req:
                        settings[k] = min(hi, max(lo, float(req[k])))
            except (ValueError, TypeError):
                return self._json(400, {"error": "bad settings"})
            model = req.get("model")
            if model in MODELS and model != settings["model"]:
                settings["model"] = model
                status["error"] = ""
                status["switching"] = "" if model == status["active"] else "Loading the model…"
                wanted.put(model)
            save_settings()
            return self._json(200, settings | status)
        if not self.path.startswith("/speak"):
            return self._json(404, {"error": "not found"})
        try:
            req = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        except ValueError:
            return self._json(400, {"error": "bad json"})
        text = spoken_form(str(req.get("text", "")))
        voice = str(req.get("voice") or "ryan").lower()
        voice = {"serena": "american_female_0", "vivian": "american_female_1",
                 "french_female_1": "french_female_0", "italian_male_1": "italian_male_0"}.get(voice, voice)  # retired voices
        if voice not in SPEAKERS:
            voice = "ryan"

        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("X-Sample-Rate", str(SR))
        self.send_header("X-Volume", str(settings["volume"] if req.get("apply") else 1.0))
        self.end_headers()
        if not text:
            return

        t0 = time.time()
        apply = bool(req.get("apply"))
        if not apply:
            # Preview path (menu bar app): plain streaming, the app applies speed/volume.
            first, samples, paced = None, 0, ""
            fast_thread()
            with gen_lock:
                try:
                    for a in generate(text, voice):
                        first = first if first is not None else time.time() - t0
                        samples += a.size
                        self.wfile.write(a.astype("<f4").tobytes())
                        self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError):
                    pass
        else:
            first, samples, paced = self.speak_paced(text, voice, t0, radio=bool(req.get("radio")))
        print(f"{status['active']} {voice}: {len(text)} chars first={first and round(first, 2)}s audio={samples / SR:.1f}s total={time.time() - t0:.1f}s{paced}", flush=True)


if __name__ == "__main__":
    # The chosen model; if it can't be had (no internet), any other that is already here.
    failed = None
    for key in sorted(MODELS, key=lambda k: k != settings["model"]):
        try:
            load(key, fetch(key, download=key == settings["model"]))
            break
        except Exception as e:
            print(f"couldn't load {key}: {type(e).__name__}: {e}", flush=True)
            failed = failed or e
    else:
        raise failed
    status["switching"] = ""
    if failed:
        status["error"] = "Couldn't get the chosen model. Check your internet connection and try again."
        settings["model"] = key  # what is speaking
    # The speech extension reaches this through the InfiniteVoice app's relay
    # (extensions may not use the network themselves).
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    print(f"ready on {HOST}:{PORT}, {len(SPEAKERS)} voices", flush=True)
    while True:  # models are always loaded on this thread, as at the start
        switch(wanted.get())
