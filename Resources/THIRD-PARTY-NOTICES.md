# Third-Party Artwork

`AppIcon.svg` incorporates a cleaned, recolored microphone silhouette from
[SVG Repo's Voice Message Microphone](https://www.svgrepo.com/svg/68253/voice-message-microphone).

The source artwork is marked **CC0 1.0**:
https://creativecommons.org/publicdomain/zero/1.0/

The original source is retained at `ThirdParty/voice-message-microphone.svg`.

# Third-Party Runtime (MLX Whisper engine)

The MLX Whisper engine invokes a prebuilt static `ffmpeg` binary (LGPL v2.1+),
downloaded on first "Setup MLX Whisper…" to `~/.mlx-dictate/bin/ffmpeg`, and an
on-device copy of OpenAI's Whisper via `mlx-whisper` (installed into a per-user
venv with the system Python; the model downloads from Hugging Face on first use).
ffmpeg license: https://ffmpeg.org/legal.html
