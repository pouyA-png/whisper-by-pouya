"""Optional second pass: resolves spoken self-corrections and fillers with a small local LLM.

Runs only when the transcript contains a correction or filler cue, so normal dictation stays fast.
"""
import re
import time

LLM = "mlx-community/Qwen3-4B-Instruct-2507-4bit"

CUES = re.compile(
    r"(?<!\w)(nein|nee|äh+|ähm+|öh+|ah+|ahm+|hm+|ehm+|sorry|ich meine|ich mein|besser gesagt|"
    r"no|nope|uh+|umm+|i mean|scratch that|oder besser|oder nein)(?!\w)",
    re.IGNORECASE,
)

SYSTEM = """Du bereinigst diktierten Text. Regeln:
1. Wenn sich der Sprecher selbst korrigiert (z. B. "1 nein 2 äh nein 6" oder "18.200, äh, 18.250"), behalte NUR die LETZTE genannte Version. Das gilt für Deutsch und Englisch.
2. Entferne Füllwörter (äh, ähm, ahh, hm, uh, um) und abgebrochene Wortanfänge.
3. Korrigiere offensichtlich falsch erkannte Wörter, wenn der Zusammenhang eindeutig ist (z. B. "dinuts" -> "Donuts").
4. Fachbegriffe (Trading, Namen, Englisch im deutschen Satz wie "long", "short", "Leg") sind korrekt und bleiben exakt.
5. Sonst NICHTS ändern: gleiche Sprache, gleiche Wortwahl, gleicher Stil, keine Ergänzungen, keine Umformulierung, keine Antwort auf den Inhalt.
6. Wenn "nein" oder "no" inhaltlich gemeint ist (z. B. "Nein, das mache ich nicht"), bleibt es stehen.
Gib ausschließlich den bereinigten Text aus."""

EXAMPLES = [
    ("ich will 1 nein 2 ahhhh nein 6 dinuts", "Ich will 6 Donuts."),
    ("Wir treffen uns um 3, äh nein, um 4 Uhr im Büro.", "Wir treffen uns um 4 Uhr im Büro."),
    ("Nein, das mache ich heute nicht.", "Nein, das mache ich heute nicht."),
    ("Nein, ich gehe heute nicht short, ähm, erst morgen.", "Nein, ich gehe heute nicht short, erst morgen."),
    ("I need 4 no wait 5 tickets for Friday", "I need 5 tickets for Friday."),
    ("Entry bei 18.200, äh, 18.250 und Ziel bei 18.400.", "Entry bei 18.250 und Ziel bei 18.400."),
    ("Sorry für die späte Antwort, ähm, ich war unterwegs.", "Sorry für die späte Antwort, ich war unterwegs."),
]

_model = None


def needs_cleanup(text):
    return bool(CUES.search(text))


def load():
    global _model
    if _model is None:
        from mlx_lm import load as mlx_load
        _model = mlx_load(LLM)
    return _model


WORD = re.compile(r"[\w'’-]+")


def acceptable(raw, out, vocab):
    """Allowed edits: deleting words, and replacing misheard words that are not vocabulary.
    Anything else (new words, touched vocabulary) means the model rewrote too much."""
    import difflib
    a = [w.lower() for w in WORD.findall(raw)]
    b = [w.lower() for w in WORD.findall(out)]
    protected = {w.lower() for term in vocab for w in WORD.findall(term)}
    for op, i1, i2, j1, j2 in difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes():
        if op == "insert":
            return False
        if op == "replace":
            if j2 - j1 > i2 - i1:
                return False
            if any(w in protected for w in a[i1:i2]):
                return False
    return True


def cleanup(text, vocab=()):
    """Returns (cleaned_text, ms). Falls back to the input on anything odd."""
    from mlx_lm import generate
    model, tok = load()
    t0 = time.time()
    msgs = [{"role": "system", "content": SYSTEM}]
    for raw, good in EXAMPLES:
        msgs += [{"role": "user", "content": raw}, {"role": "assistant", "content": good}]
    msgs.append({"role": "user", "content": text})
    prompt = tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=False)
    max_tokens = int(len(tok.encode(text)) * 1.3) + 10
    out = generate(model, tok, prompt=prompt, max_tokens=max_tokens, verbose=False).strip()
    out = out.strip('"„“').strip()
    ms = int((time.time() - t0) * 1000)
    # Guard rails: the cleaned text must be a shortened/edited version, not something new.
    if not out or len(out) > len(text) * 1.15 + 5 or len(out) < len(text) * 0.25:
        return text, ms
    if not acceptable(text, out, vocab):
        return text, ms
    return out, ms
