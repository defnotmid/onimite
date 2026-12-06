# onimite

<img src="assets/logo.png" width="96" alt="Pip, onimite's mascot: a small red pixel-art firecracker">

Make videos with code. A video is a Lua script: scenes, shapes, text, images, SVG and Lottie, clips, shaders, music, sound effects and spoken lines. One small native binary renders it to MP4, plays it in a live preview that reloads on save, and checks it for you: frames, contact sheets, problems found automatically, loudness and beats. It is built so that a coding agent can make a video end to end and know it is right without watching it.

<a href="https://defnotmid.com/onimite"><img src="assets/hero.webp" width="720" alt="A four-line Lua script is typed and onimite render video.lua writes video.mp4"></a>

This repository distributes prebuilt binaries (via [Releases](https://github.com/defnotmid/onimite/releases)), the Claude Code plugin, and the `onimite-video` skill. For full documentation and examples, visit [defnotmid.com/onimite](https://defnotmid.com/onimite).

## Install

### Terminal

```sh
curl -fsSL https://defnotmid.com/install.sh | sh          # macOS (Apple Silicon), Linux (x86_64)
irm https://defnotmid.com/install.ps1 | iex               # Windows (PowerShell)
onimite update                                            # update an existing install
```

### Claude Code

```sh
/plugin marketplace add defnotmid/onimite
/plugin install onimite@defnotmid
```

### Other coding agents (Codex, Cursor, OpenCode, etc.)

```sh
npx skills add https://defnotmid.com
```

### Claude Desktop

Download the `.mcpb` bundle for your platform from the [latest release](https://github.com/defnotmid/onimite/releases/latest) and open it in Claude Desktop:

- [macOS 11+ (Apple Silicon)](https://github.com/defnotmid/onimite/releases/latest/download/onimite-macos-arm64.mcpb)
- [Windows (x86_64)](https://github.com/defnotmid/onimite/releases/latest/download/onimite-windows-x86_64.mcpb)

## Skill & Reference

- [onimite-video skill](skills/onimite-video/SKILL.md)
- [Script API reference](skills/onimite-video/references/api.md)

## Quick usage

```sh
onimite render   video.lua -o out.mp4    # render MP4 with audio
onimite preview  video.lua               # live preview with sound, reloads on save
onimite inspect  video.lua               # automated checks by script line
onimite frame    video.lua 1s -o frames  # inspect single frames
```

## License

Proprietary; see [LICENSE](LICENSE). Third-party binary notices are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
