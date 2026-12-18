"""FnDiktat transcription worker.

Protocol: one JSON object per line on stdin {"path": "...wav", "lang": "auto|de|en"},
one JSON object per line on stdout {"text": "...", "ms": 123} or {"error": "..."}.
The model stays loaded, so every request after start-up is fast.
"""
import json
import os
import re
import sys
import time
import wave

import numpy as np

MODEL = "mlx-community/whisper-large-v3-turbo"
BASE = os.path.dirname(os.path.abspath(__file__))
VOCAB_FILE = os.path.join(BASE, "woerter.txt")
FIX_FILE = os.path.join(BASE, "korrekturen.txt")

# Phrases Whisper is known to invent on silence or noise.
HALLUCINATIONS = [
    "untertitel", "amara.org", "vielen dank fürs zuschauen", "danke fürs zuschauen",
    "copyright wdr", "swr 20", "thanks for watching", "thank you for watching",
    "subtitles by", "bis zum nächsten mal", "zdf", "ard text",
]

out = sys.stdout
sys.stdout = sys.stderr  # keep library prints away from the protocol channel


def reply(obj):
    out.write(json.dumps(obj, ensure_ascii=False) + "\n")
    out.flush()


def load_wav(path):
    with wave.open(path, "rb") as w:
        rate, ch, width, n = w.getframerate(), w.getnchannels(), w.getsampwidth(), w.getnframes()
        raw = w.readframes(n)
    if width != 2:
        raise ValueError(f"expected 16-bit wav, got {width * 8}-bit")
    a = np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0
    if ch > 1:
        a = a.reshape(-1, ch).mean(axis=1)
    if rate != 16000:
        idx = np.linspace(0, len(a) - 1, int(len(a) * 16000 / rate))
        a = np.interp(idx, np.arange(len(a)), a).astype(np.float32)
    return a


def has_speech(a):
    if len(a) < 16000 * 0.2:
        return False
    win = 16000 // 50  # 20 ms windows
    n = len(a) // win
    rms = np.sqrt((a[: n * win].reshape(n, win) ** 2).mean(axis=1))
    if float(np.percentile(rms, 95)) <= 0.004:
        return False
    try:
        import vad
        return vad.speech_seconds(a) >= 0.15
    except Exception as e:  # VAD missing: fall back to the energy check alone
        print(f"vad unavailable: {e}", file=sys.stderr)
        return True


def vocab_list():
    try:
        with open(VOCAB_FILE, encoding="utf-8") as f:
            return [w.strip() for w in f if w.strip() and not w.startswith("#")]
    except FileNotFoundError:
        return []


WORD = re.compile(r"[\w'’-]+")


def suspicious(text, vocab):
    """Typical Whisper failure on noise: one word looped, or the vocabulary prompt echoed back."""
    words = [w.lower() for w in WORD.findall(text)]
    if not words:
        return False
    run = best = 1
    for a, b in zip(words, words[1:]):
        run = run + 1 if a == b else 1
        best = max(best, run)
    if best >= 4 or (len(words) >= 8 and len(set(words)) / len(words) < 0.3):
        return True
    vocab_words = {w.lower() for t in vocab for w in WORD.findall(t)}
    return len(words) >= 3 and sum(w in vocab_words for w in words) / len(words) >= 0.8


def vocab_prompt():
    try:
        words = vocab_list()
        # Whisper only reads ~224 prompt tokens: keep the LAST lines (newest / most important) within ~650 chars.
        words = list(dict.fromkeys(words))
        picked, total = [], 0
        for w in reversed(words):
            if total + len(w) + 2 > 520:
                break
            picked.append(w)
            total += len(w) + 2
        picked.reverse()
        # The spoken-style tail keeps Whisper writing "nein"/"äh" as words instead of "9"
        # (with a bare term list it turned "eins, nein, zwei" into "1, 9, 2").
        tail = "Ähm, nein, ich meine:"
        return ("Glossar: " + ", ".join(picked) + ". " + tail) if picked else tail
    except FileNotFoundError:
        return None


def load_fixes():
    fixes = []
    try:
        with open(FIX_FILE, encoding="utf-8") as f:
            for line in f:
                if line.startswith("#") or "→" not in line:
                    continue
                old, new = (x.strip() for x in line.split("→", 1))
                if old and new:
                    fixes.append((old, new))
    except FileNotFoundError:
        pass
    return fixes


def apply_fixes(text):
    for old, new in load_fixes():
        pat = r"(?<![\w-])" + r"\s+".join(re.escape(w) for w in old.split()) + r"(?![\w-])"
        text = re.sub(pat, lambda _m: new, text, flags=re.IGNORECASE)
    return text


def clean(text):
    t = re.sub(r"\s+", " ", text).strip()
    if not re.search(r"\w", t):
        return ""
    low = t.lower()
    if any(h in low for h in HALLUCINATIONS) and len(t) < 80:
        return ""
    return apply_fixes(t)


def main():
    import mlx_whisper
    import cleanup

    # Warm-up: load weights and compile kernels once.
    mlx_whisper.transcribe(np.zeros(16000, dtype=np.float32), path_or_hf_repo=MODEL, language="de")
    try:
        cleanup.load()
        cleanup_ok = True
    except Exception as e:
        print(f"cleanup model unavailable: {e}", file=sys.stderr)
        cleanup_ok = False
    reply({"ready": True})

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        t0 = time.time()
        req = {}
        try:
            req = json.loads(line)
            a = load_wav(req["path"])
            if not has_speech(a):
                reply({"text": "", "ms": 0, "reason": "silence"})
                continue
            lang = req.get("lang") or "auto"
            vocab = vocab_list()

            def run(prompt):
                r = mlx_whisper.transcribe(
                    a,
                    path_or_hf_repo=MODEL,
                    language=None if lang == "auto" else lang,
                    initial_prompt=prompt,
                    condition_on_previous_text=False,
                    temperature=(0.0, 0.2, 0.4),
                )
                segs = [s for s in r.get("segments", [])
                        if not (s.get("no_speech_prob", 0) > 0.6 and s.get("avg_logprob", 0) < -1.0)
                        and s.get("compression_ratio", 0) < 2.4]
                return clean(" ".join(s["text"] for s in segs)), r.get("language")

            text, detected = run(vocab_prompt())
            if suspicious(text, vocab):
                print(f"suspicious with prompt, retry without: {text[:60]!r}", file=sys.stderr)
                text, detected = run(None)
                if suspicious(text, vocab):
                    text = ""
            fixed_ms = None
            if text and cleanup_ok and req.get("cleanup", True) and cleanup.needs_cleanup(text):
                text, fixed_ms = cleanup.cleanup(text, vocab)
            reply({"text": text, "ms": int((time.time() - t0) * 1000), "lang": detected,
                   "cleanup_ms": fixed_ms})
        except Exception as e:  # never die on one bad request
            reply({"error": f"{type(e).__name__}: {e}"})
        finally:
            try:
                if req.get("delete", True):
                    os.remove(req["path"])
            except Exception:
                pass


if __name__ == "__main__":
    main()
