---
name: whisper-by-pouya
description: Pouya's own local dictation app (FnDiktat, Wispr-Flow replacement on macOS). Use to install it on a Mac, update or rebuild it, add words it should spell right, or debug it when holding Fn records nothing, pastes nothing, or writes wrong text.
---

# Whisper by Pouya

Hold **Fn** → records; release → transcript is pasted into the focused app and left in the clipboard. Everything runs locally on Apple Silicon; no account, no API key.

## Pipeline

1. `main.swift` — menu-bar app: Fn event tap, recording (`AVAudioRecorder`, 16 kHz WAV), Cmd+V paste, menu.
2. `Overlay.swift` — red pill at bottom centre with live level bars, dots while transcribing, "✓ Gelernt: …" toasts; sounds Tink (start) / Pop (stop) / Glass (learned).
3. `worker.py` — child process, models stay loaded. Order per recording:
   energy check → `vad.py` (Silero VAD; noise never reaches Whisper) → Whisper large-v3-turbo with the word list as `Glossar: …` prompt → loop/echo check (retries without prompt) → `korrekturen.txt` replacements → `cleanup.py`.
4. `cleanup.py` — Qwen3-4B (local) resolves spoken self-corrections ("1 nein 2 äh nein 6 Donuts" → "6 Donuts") and fillers. Runs only when a cue word (nein, äh, sorry, I mean …) occurs. A diff guard rejects any output that adds words or alters word-list terms; the raw transcript is used then.
5. `Learner.swift` — after a paste, watches the text field for 2 min. A word the user respells there is learned: new spelling appended to `woerter.txt`; if the dictated form was not a dictionary word it also goes to `korrekturen.txt` (auto-replace). Grammar edits (Haus→Hauses) and swaps of two real words are skipped unless macOS's name tagger sees a proper name.

## Install or update

Run `app/setup.sh` (idempotent). It copies the code to `~/fn-diktat`, creates the venv and downloads ~4 GB of models, creates a self-signed signing identity in its own keychain (`~/Library/Keychains/fndiktat.keychain-db`, random password in `~/fn-diktat/.keychain-pass`), builds `~/Applications/FnDiktat.app`, sets the Globe key to "Do nothing" (`AppleFnUsageType 0`) and adds a login item. Done when the menu bar shows the mic icon and its menu reads "Bereit: Fn halten und sprechen".

The user then grants FnDiktat: Microphone, Input Monitoring, Accessibility. These are clicks only the user can make.

After editing Swift code: `~/fn-diktat/build.sh`, then quit and reopen the app. After editing Python: quit and reopen the app (the worker restarts with it).

## Signing (why permissions survive rebuilds)

macOS ties the three permissions to the code signature. Ad-hoc signing (`codesign -s -`) changes it on every build and silently drops them: the log then shows `perms listen=false post=false`. Always sign through `build.sh`. Keep the identity out of the login keychain: on Pouya's Mac its password differs from the login password and codesign prompts fail.

## Debug

Log: `~/Library/Logs/FnDiktat.log` (lines `perms …`, `ok <ms> ms`, `gelernt: …`, worker errors).

| Symptom | Check |
|---|---|
| Fn does nothing | `perms listen=…` must be true; Globe key setting; `tccutil reset ListenEvent com.pouya.fndiktat` then reopen to re-prompt |
| Text only in clipboard | `post=false` → Accessibility missing |
| Invented text on noise | VAD missing? `~/fn-diktat/models/silero_vad.onnx` |
| Word spelled wrong | add it to `woerter.txt` (bottom lines win, ~520 chars used) or correct it once in the text field |

Self-tests without pressing Fn (nothing is pasted, the text goes to the log):
- `~/fn-diktat/fnd-test down`, speak or `say -v Anna "…"`, `~/fn-diktat/fnd-test up`
- `~/fn-diktat/fnd-learntest "<dictated>" "<corrected>"` prints the pairs it would learn (add a 3rd arg to store them).
- Worker alone: pipe `{"path": "<16 kHz wav>", "delete": false}` lines into `.venv/bin/python worker.py`.
