# Third-party dependencies

What this fork pulls in from outside, when, and how to remove it.

Everything below is optional: it exists only to make on-device transcription
work. Final Cut Pro itself, the injected dylib, the bridge and the MCP server
have **no** third-party dependencies — they build from the source in this repo
against Apple's own frameworks.

`make install` downloads only what it needs to build and run (Homebrew and
Python if they are missing, the `mcp` package, `insert_dylib`, and the
transcriber packages when a helper needs rebuilding; all listed in the last
section), and nothing phones home. Crash reporting (Sentry),
the patcher's update feed (Sparkle) and its log upload (filebin.net) were
removed from this fork entirely; crashes are logged locally under
`~/Library/Logs/SpliceKit`. The section "What talks to the network" at the end
lists every remaining outbound path and who starts it.

---

## Build time

The small audio helpers (`helpers/audio-levels.swift` for `get_audio_levels`,
`helpers/silence-detector.swift` for the silence remover, `helpers/word-aligner.swift`
for the transcript's word-edge refinement) are single files compiled
with the `swiftc` that ships with the Command Line Tools; they use only Apple's
AVFoundation and Accelerate frameworks and fetch nothing. The rest of this section
is about the transcription helpers.

Fetched by SwiftPM when `scripts/build-transcribers.sh` compiles the helper
CLIs. Pinned to exact revisions in each package's `Package.resolved`, so the
versions do not drift between machines or over time.

### helpers/parakeet-transcriber — transcript panel, Parakeet engine

**One dependency. No transitive packages. No prebuilt binaries.**

| Dependency | Source | Version | Licence |
| --- | --- | --- | --- |
| FluidAudio | `github.com/FluidInference/FluidAudio` | exactly 0.13.6 | Apache-2.0 |

FluidAudio 0.13.6 declares `dependencies: []`, so that table is the whole tree.

**Why the pin is exact.** `helpers/parakeet-transcriber/Sources/main.swift` only
compiles against 0.13.6, and fails on both sides of it:

| Version | Problem |
| --- | --- |
| 0.13.7 and newer | renamed `transcribe(_:source:)` to `transcribe(_:decoderState:)` |
| 0.13.1 and older | no `AsrModelVersion.tdtCtc110m` |
| 0.14.0 and newer | additionally pulls `NemoTextProcessing.xcframework`, a ~111 MB **precompiled binary** from a GitHub release that cannot be audited as source |

The declaration used to be `from: "0.12.0"`, which floats to the newest 0.x. It
had drifted to 0.15.7, so a clean checkout no longer compiled — and because the
build was never wired into the patcher, the failure was invisible. The
transcript panel just reported "rerun the SpliceKit patcher app or copy the
binary manually to ..." for a binary that had never been built.

`Package.resolved` is committed next to it (`.gitignore` carries a
`!helpers/*/Package.resolved` exception) so a new Mac resolves the same revision.

**The keychain prompt.** A first build makes macOS ask whether "a Swift package
wants to use your confidential information stored in github.com in your
keychain". That is `git` consulting the keychain helper for a `github.com`
credential before cloning. FluidAudio is public, so **Deny** is correct and the
fetch proceeds anonymously (it logs a harmless
`Failed to find credentials for 'https://github.com' in keychain: status -128`).

### helpers/whisper-transcriber — caption panel, Whisper engines

| Dependency | Source | Version | Licence |
| --- | --- | --- | --- |
| WhisperKit | `github.com/argmaxinc/WhisperKit` | exactly 0.18.0 | MIT |

Transitive packages, pinned by the committed `Package.resolved`: swift-transformers
and swift-jinja (Hugging Face), swift-crypto, swift-asn1, swift-collections and
swift-argument-parser (Apple), and yyjson. All are source packages; none ships a
precompiled binary.

**Built by default**, alongside Parakeet: Whisper large-v3 is the caption panel's
default engine. `make install`, `make deploy` and `make transcribers` all build it
(cached in `build/whisper-transcriber` after the first, few-minute build). A
failed build is not fatal; the caption panel then falls back to Parakeet v3 and
says so in its status line. To build only this helper:

```sh
./scripts/build-transcribers.sh --only whisper-transcriber
```

## Vendored, not downloaded

| What | Where | Licence |
| --- | --- | --- |
| Lua 5.4.7 | `vendor/lua-5.4.7/` | MIT |

Checked into the repo and compiled from source. Nothing is fetched for it.

---

## Runtime

Downloaded by the helper CLIs on the **first transcription only**, never during
installation. All are CoreML conversions hosted on HuggingFace.

| Model | Source | Size | When |
| --- | --- | --- | --- |
| Parakeet TDT 0.6B v3 | `huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml` | ~475 MB | default transcript engine |
| Parakeet TDT 0.6B v2 | `huggingface.co/FluidInference/parakeet-tdt-0.6b-v2-coreml` | ~475 MB | only if you select v2 |
| Speaker diarization | `huggingface.co/FluidInference/speaker-diarization-coreml` | ~100 MB | only with speaker detection on |
| Whisper large-v3 | `huggingface.co/argmaxinc/whisperkit-coreml` (`openai_whisper-large-v3`), via WhisperKit | ~3 GB | default caption engine, first caption run |
| Whisper large-v3-turbo | same repo (`openai_whisper-large-v3_turbo`) | ~950 MB | only if you select it in the caption panel |

Transcription itself runs entirely on-device. The download is the only network
access; no audio, transcript or project data leaves the machine.

### Where it all lives

| Path | Contents |
| --- | --- |
| `~/Library/Application Support/FluidAudio/Models/` | Parakeet + diarization models |
| `~/Library/Application Support/SpliceKit/Models/whisper/` | Whisper models (caption panel) |
| `~/Library/Application Support/SpliceKit/tools/` | the built helper binaries |
| `<patched FCP>.app/Contents/Frameworks/SpliceKit.framework/Versions/A/Resources/` | the same binaries, travelling with the app |
| `build/*-transcriber` | the cached build output re-used across installs |
| `helpers/*/.build/` | SwiftPM checkouts and artifacts |

### Removing everything

```sh
rm -rf ~/Library/Application\ Support/FluidAudio          # downloaded models
rm -rf ~/Library/Application\ Support/SpliceKit/Models    # downloaded Whisper models
rm -rf ~/Library/Application\ Support/SpliceKit/tools     # helper binaries
rm -rf helpers/*/.build build/*-transcriber                 # build state
```

Final Cut Pro keeps working; the Parakeet and Whisper engines revert to
reporting that they are unavailable. The FCP Native engine needs none of this.

### Updating

Versions are pinned. To take a newer FluidAudio or WhisperKit:

```sh
cd helpers/parakeet-transcriber && swift package update   # or helpers/whisper-transcriber
cd ../.. && make transcribers
```

Commit the changed `Package.resolved` so other machines get the same revision.

---

## What talks to the network

Every code path in this repository that opens a network connection, who
starts each one, and where it goes. There is no analytics, no usage reporting,
no update check and no crash upload anywhere in the tree; this section is what
is left.

### Loopback only (never leaves this Mac)

| Path | Where | Goes to |
| --- | --- | --- |
| JSON-RPC bridge inside Final Cut Pro | `Sources/Bridge/SpliceKitServer.m` (`INADDR_LOOPBACK`) | listens on 127.0.0.1:9876 only; runs nothing until a connection answers its nonce with HMAC-SHA256 under the bridge key (`~/Library/Application Support/SpliceKit/bridge-key`, mode 0600; the key is never sent) and closes a connection whose first line is not JSON (a browser's HTTP request) |
| MCP server, `scripts/splicekit_client.py`, the Loupedeck haptics plugin | `mcp/splicekit_mcp/config.py` and the named files, `plugins/logi-haptics/FCPHapticsPlugin/src/FCPHapticsPlugin.cs` | connect to 127.0.0.1:9876; the MCP server refuses a non-loopback `SPLICEKIT_HOST` unless `SPLICEKIT_ALLOW_REMOTE=1` |
| Test suites | `tests/` | a fake bridge on 127.0.0.1 |

### Only when you start it inside Final Cut Pro

| Feature | What happens | Goes to |
| --- | --- | --- |
| Transcript / caption panels, Parakeet or Whisper engine | model download on first use (table above); recognition is on-device | huggingface.co |
| Transcript panel, Apple Speech engine | `SFSpeechRecognizer` with `requiresOnDeviceRecognition = YES` set on every request (`Sources/Panels/Transcript/SpliceKitTranscriptPanel.m`), so recognition stays on this Mac where macOS supports it | Apple framework, on-device |
| URL import | downloads the URL you pasted: direct media links with `NSURLSession`, YouTube/Vimeo through `yt-dlp` and `ffmpeg` found on PATH (or `SPLICEKIT_YTDLP_PATH` / `SPLICEKIT_FFMPEG_PATH`); `make url-import-tools` only symlinks binaries already on PATH and prints a `brew install` hint otherwise; it downloads nothing | the site you gave it |

### Only during installation (`make install`)

Homebrew and Python sit behind a yes/no prompt; `scripts/install.sh` answers
yes for you with `--yes`, or when it is not run from a terminal (a pipe, CI).
The other rows have no prompt of their own: they run when what they fetch is
missing, as part of the one-command install.

| Step | Command | Goes to |
| --- | --- | --- |
| Homebrew, if missing (prompted) | `scripts/install.sh` | raw.githubusercontent.com (Homebrew's installer), then Homebrew's own mirrors |
| Python 3.10+, if missing (prompted) | `brew install python@3.13` | Homebrew |
| MCP virtualenv, on first install | `make mcp-setup`: `pip install -r mcp/requirements.txt` (`mcp`, plus `opentimelineio` and `otio-fcpx-xml-adapter` for the OTIO tools) | PyPI |
| `insert_dylib`, if not already built | `patcher/patch_fcp.sh` (`git clone`) | github.com/tyilo/insert_dylib |
| Transcriber helpers, if they need rebuilding | SwiftPM (tables above) | github.com (FluidAudio, WhisperKit) |
| Optional EDL adapter | `pip install otio-cmx3600-adapter` into the MCP virtualenv, only if you run it (needed for `.edl` in `export_otio` / `import_otio`) | PyPI |

### Links that open your browser

The patcher's "SpliceKit Help" menu item opens `https://splicekit.fcp.cafe/installation/`
when you click it. Nothing is fetched until then.

### What is deliberately not here

Removed from this fork, with their configuration and call sites: the Sentry
SDK and its stubs (dylib and patcher), the Sparkle update feed (`SUFeedURL`,
`appcast.xml`, "Check for Updates"), the patcher's "Share Logs" upload to
filebin.net, `release.sh` (dSYM upload, feed signing), and the GitHub Pages
site.
