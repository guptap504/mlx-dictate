# MLX Dictate

Voice dictation for macOS. Press `⌃⌥D` anywhere, speak, and your words are pasted into whatever app is focused.

- On-device Apple Speech (`SpeechAnalyzer` + `DictationTranscriber`) — audio never leaves the Mac
- Floating review-before-paste overlay with a live waveform
- Auto-stop on silence; `⌃⌥D` stops & pastes, `⌃⌥X` or `Esc` cancels
- Menu bar app, no dock icon

## Install

Download the DMG from [Releases](https://github.com/guptap504/mlx-dictate/releases), drag `MLX Dictate` into `/Applications`, and grant Microphone, Speech Recognition, and Accessibility on first launch.

## Build

```sh
./build.sh          # build, bundle, and install to ~/Applications
./build.sh --run    # ...and launch
./make-dmg.sh       # build and produce dist/MLX-Dictate-<version>.dmg
```

Diagnose the pipeline headlessly with `MLXDictate --selftest 4`.

## Requirements

- macOS 26 (Tahoe) or later
- Apple Silicon or Intel Mac

## License

MIT. App icon uses a CC0 microphone silhouette from [SVG Repo](https://www.svgrepo.com/svg/68253/voice-message-microphone) — see `Resources/THIRD-PARTY-NOTICES.md`.
