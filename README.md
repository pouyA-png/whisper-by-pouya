# Whisper by Pouya

Eigenes Diktier-Tool für den Mac, als Ersatz für Wispr Flow. Läuft komplett lokal, ohne Abo und ohne API-Schlüssel.

- **Fn halten** = Aufnahme, **loslassen** = Text steht im aktiven Fenster (und in der Zwischenablage)
- Rotes Mini-Widget unten am Bildschirm, leiser Ton bei Start und Stopp
- Whisper large-v3-turbo auf dem Apple-Chip: ca. 0,7 s pro Satz, Deutsch und Englisch gemischt
- Selbstkorrektur beim Sprechen: „ich will 1 nein 2 ähh nein 6 Donuts“ → „Ich will 6 Donuts.“
- Lernt aus deinen Korrekturen: Wort einmal im Text richtig schreiben, danach stimmt es
- Eigene Wortliste (Namen, Trading-Begriffe), Schutz vor erfundenem Text bei Rauschen

## Installation

Voraussetzungen: Mac mit Apple-Chip, `xcode-select --install`, [uv](https://docs.astral.sh/uv/).

```sh
git clone https://github.com/pouyA-png/whisper-by-pouya && cd whisper-by-pouya
./install.sh --app
```

Beim ersten Start FnDiktat erlauben: **Mikrofon**, **Eingabeüberwachung**, **Bedienungshilfen**.
Etwa 4 GB Modelle werden einmalig geladen. Details und Fehlersuche: [`whisper-by-pouya/SKILL.md`](whisper-by-pouya/SKILL.md).
