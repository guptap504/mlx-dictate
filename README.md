# MLX Dictate

Voice dictation for macOS. Press `⌃⌥D` anywhere, speak, and your words land on the clipboard — paste with `⌘V` wherever you want them.

**Website & Interactive HUD Demo:** [https://prashgu.pt/mlx-dictate/](https://prashgu.pt/mlx-dictate/)

- On-device Apple Speech (`SpeechAnalyzer` + `DictationTranscriber`) — audio never leaves the Mac
- Optional **MLX Whisper** engine (GPU): menu bar → Setup MLX Whisper… — one click downloads a static ffmpeg (LGPL), creates a private Python venv, and installs mlx-whisper. No terminal needed
- Floating review-before-paste overlay with a live waveform
- Auto-stop on silence; `⌃⌥D` stops & pastes, `⌃⌥X` or `Esc` cancels
- Menu bar app, no dock icon

## Install

Download the DMG from [Releases](https://github.com/guptap504/mlx-dictate/releases), drag `MLX Dictate` into `/Applications`, and grant Microphone and Speech Recognition on first launch. No Accessibility permission needed — transcriptions go to the clipboard.

## Build

```sh
./scripts/build.sh          # build, bundle, and install to ~/Applications
./scripts/build.sh --run    # ...and launch
./scripts/make-dmg.sh       # build and produce dist/MLX-Dictate-<version>.dmg
```

Diagnose the pipeline headlessly with `MLXDictate --selftest 4`.

## Requirements

- macOS 26 (Tahoe) or later
- Apple Silicon or Intel Mac
- MLX Whisper engine (optional): installed with one click from the menu bar — no Homebrew, Python, or terminal knowledge needed; model (~1.6 GB) downloads on first use

## License

MIT. App icon uses a CC0 microphone silhouette from [SVG Repo](https://www.svgrepo.com/svg/68253/voice-message-microphone) — see `Resources/THIRD-PARTY-NOTICES.md`.
