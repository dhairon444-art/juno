# Juno

Juno is a private voice assistant for the Mac (`macos/Juno`, see [Juno: macOS app](#juno-macos-app)). It is built on
this repository's upstream project, PersonaPlex-MLX, whose description and licence follow unchanged.

## PersonaPlex-MLX

MLX inference for NVIDIA PersonaPlex on Apple Silicon.

This package supports:

- Realtime local mode (`personaplex_mlx.local`)
- Realtime web mode (`personaplex_mlx.local_web`)
- Offline WAV-to-WAV mode (`personaplex_mlx.offline`)

Console entrypoints are also installed: `personaplex-local`, `personaplex-local-web`, `personaplex-offline`.

## Requirements

- Apple Silicon Mac
- Python 3.12
- Hugging Face access to `nvidia/personaplex-7b-v1`

Install:

```bash
pip install -e .
```

## Model Access

Accept the model license:
`https://huggingface.co/nvidia/personaplex-7b-v1`

Set your token:

```bash
export HF_TOKEN=<your_token>
```

## Quickstart

Launch realtime web mode (recommended first):

```bash
python -m personaplex_mlx.local_web \
  -q 4 \
  --voice NATF2 \
  --text-prompt "You enjoy having a good conversation."
```

Open `http://localhost:8998` in your browser.

Realtime local terminal mode:

```bash
python -m personaplex_mlx.local \
  -q 4 \
  --voice NATF2 \
  --text-prompt "You enjoy having a good conversation."
```

Offline inference:

```bash
python -m personaplex_mlx.offline \
  --voice NATF2 \
  --text-prompt "You are a wise and friendly teacher. Answer questions or provide advice in a clear and engaging way." \
  --input-wav input.wav \
  --output-wav output.wav \
  --output-text output.json \
  --seed 42424242
```

## Juno: macOS app

`macos/Juno` is a native macOS voice assistant, Juno, with local speech recognition, language models and speech synthesis. The pipeline uses adaptive turn detection, Parakeet TDT 0.6B speech-to-text, a streamed talker with an optional thinker, then Breeze TTS 2 or Ming 3.0 speech. You can interrupt while Juno speaks, and both sides are transcribed. Web tools and the optional cloud heavy brain use the network as described below.

- When the app opens it starts Juno's model process, bound to `127.0.0.1` on a free port, with `HF_HUB_OFFLINE=1`. Model files are read from the local Hugging Face cache.
- Quitting the app stops the models. If the app crashes or is force-quit, the model process notices that its parent has gone and exits on its own.
- **Talk screen:** the voice line sits above the conversation, with numbered tasks and a live topic map in movable, resizable side panels. The interface supports zoom from 75% to 150%. Voice settings offer Breeze woman or man and Ming Emma or James, with previews and changes during a conversation.
- **Settings:** the Brain map (below), and an editor for each personality.
- **Talker and Thinker:** the talker (default Gemma 4 E4B) handles conversation and simple actions. A thinker (default Qwen3.5 9B) handles reasoning, writing and multi-step requests. Rules route clear requests; unclear ones use one talker pass. Web requests search first. The thinker loads when needed, keeps a prompt cache and unloads after five idle minutes. Slow loads and long prompts fall back to the talker while the thinker warms in the background.
- **Brain map** (Settings): presets (Light, Balanced, Best), a flow map whose path lights up for the last request, drag and drop of installed models onto the talker, thinker and heavy-brain roles, and a memory meter that warns before a combination that's too big for 24 GB.
- **Cloud heavy brain (optional):** keys for Claude (Anthropic) and Gemini (Google) are stored in the macOS Keychain. With one set as the heavy brain, Juno asks before each use ("Should I use Claude for this?"), badges replies that used it, logs a cost estimate and falls back to local when offline. Only the question and the conversation are sent; the profile and recalled notes only if you allow it, and never screenshots.
- **Personalities:** Analyst (default), Sparring Partner and Mentor, plus Custom. Each is a layered spec: identity, ranked values (truth, then usefulness, then comfort), rules for facts and confidence, anti-flattery rules, spoken style, memory and tool use, and example exchanges. They ship in `Resources/personas.json`.
- **Memory:** after each conversation Juno writes a summary into the session note and adds new facts to `Profile.md` in the vault (goals, preferences, decisions, corrections, open threads). It never deletes lines there, so your edits stay. At the start of a conversation, the profile and the three most recent summaries are loaded. Older summaries are recalled turn by turn with BM25.
- **Notes:** each conversation is saved in the `Juno` Obsidian vault (`~/Library/Mobile Documents/com~apple~CloudDocs/Obsidian vaults/Juno`) at `Sessions/YYYY/MM/YYYY-MM-DD HHmm.md`, with timestamped `You:` and `Juno:` lines (older notes say `Juno:`). `Juno Index.md` lists every session.
- Use headphones.


### Renamed from Air

Juno was called Air (with an assistant called Aria) up to v0.6. On its first launch the installed app moves
`~/Library/Application Support/Air`, `~/Library/Logs/Air`, `~/Library/Caches/Air` to their Juno names in background steps and leaves a
link at each old path, so nothing is lost and older paths keep working. Settings keys and the
Keychain entries for cloud keys are copied over; the old ones are kept. The Obsidian vault moved from
`Obsidian vaults/Air` to `Obsidian vaults/Juno` (the vault
location is a setting in Settings > Memory). Documents exports are not renamed automatically: iCloud/File Provider can block that operation. If `Air Exports` exists, Juno continues to use it through the legacy fallback. Filesystem migrations never hold up the startup thread, and slow steps are reported after two seconds without interrupting an in-flight rename. The bundle identifier is `local.personaplex.juno` (Air's was
`local.personaplex.air`), so macOS asks once more for the microphone, Calendar, Reminders, Automation and, when first
used, Screen Recording; Juno copies Air's settings from the old domain on its first launch. `JUNO_BUNDLE_ID` in
`build.sh` sets the identifier.

### Juno's tools

Juno can act on the Mac using the language model's tool calling. The app runs the tools in Swift (`macos/Juno/Sources/Tools.swift`); the definitions and the confirmation wording are in `server/juno_tools.py`.

| Area | Runs directly | Needs your spoken "yes" first |
| --- | --- | --- |
| Apps | list running apps, open, switch to | quit |
| Calendar (EventKit) | read a day or a week | create, move, delete events |
| Reminders (EventKit) | read lists and open reminders | add, complete, delete |
| Obsidian vault | search and read past conversations | create or append a note in `Notes` in the vault |
| Files | find (Spotlight), open, reveal in Finder | (no file deletion at all) |
| System | date and time, battery, read volume | set volume, mute or unmute |
| Music | now playing, play, pause, next, previous | |
| Shortcuts | list | run a shortcut |
| Mail / Messages | unread mail count and senders (Mail must be open) | send email, send message |
| Web (only the query or link leaves the Mac) | search and fact-check (DuckDuckGo, Wikipedia), open a link or a numbered source, read a page, extract tables, links, prices and dates, get a video transcript from its captions | transcribe a video without captions here (temporary audio, deleted afterwards) |
| Exports | save the last transcript or extraction as Excel, Word, CSV or a vault note in `~/Documents/Juno Exports` (never overwrites) | |

- For anything that needs a "yes", Juno reads back exactly what it will do. Only a clear yes runs it; "no" or anything else cancels it.
- Every tool call (time, tool, arguments, confirmation, result) is logged in the session's Obsidian note.
- macOS asks for Calendar, Reminders or Automation access the first time a tool needs it. Juno says so and asks you to try again.
- Not available: brightness, Focus or Do Not Disturb (you can use a Shortcut for these), and unread iMessages, which macOS doesn't expose without Full Disk Access.
- Before each sentence is spoken, it is checked for a claim of an action that no tool performed. If it contains one, Juno stops, is asked once to make the call, and otherwise says it hasn't done it.
- Online fact-check is on by default (Settings). Connectivity is checked in the background. Searches have a seven-second budget with a fallback provider. Offline answers say they could not be verified; failed searches are reported as failures. Sources and every URL opened or read are listed in the session note.
- Think first (Settings; brains that can reason, not Fast) reasons silently before answering, with a 256-token budget.

Build and install (needs Xcode):

```bash
cd macos/Juno
./build.sh             # builds macos/Juno/build/Juno.app
./build.sh --install   # also copies it to /Applications/Juno.app (quit Juno first)
```

Python environments:

- `JUNO_PYTHON` defaults to `~/Library/Application Support/Juno/venv-smart/bin/python`. This venv has `mlx-audio`, `mlx-lm`, `misaki`, `spacy` with `en_core_web_sm`, `num2words`, `phonemizer-fork`, `espeakng-loader`, `scipy`, `aiohttp`, `trafilatura`, `youtube-transcript-api`, `yt-dlp`, `openpyxl` and `python-docx`. ffmpeg (Homebrew) is only needed to transcribe videos that have no captions. Install `misaki` without its `[en]` extra to avoid pulling in torch.

The default brains are `mlx-community/gemma-4-e4b-it-4bit` and `mlx-community/Qwen3.5-9B-4bit`; speech recognition uses `mlx-community/parakeet-tdt-0.6b-v2`. Download the selected brains and speech model once into the Hugging Face cache. Voice weights must also be available locally: `server/voice_packs.py` expects Breeze at `~/.cache/juno-voice-models/mlx-community/Breeze-TTS-2-mlx-4bit` and Ming at `~/.cache/juno-voice-models/mlx-community/Ming-3.0-tts-0.5B-8bit`. Breeze uses research and non-commercial weights for personal use; Ming is listed as MIT in the voice catalogue. Kokoro is no longer loaded. The bundled WAVs are fixed synthetic Breeze reference clips and short synthetic voice previews, not recordings from conversations. The server log is written to `~/Library/Logs/Juno/server.log`.

On first launch, allow microphone access when macOS asks. To use "Open in Obsidian", add the vault to Obsidian once: Open another vault → Open folder as vault → `Obsidian vaults/Juno`.

## Voices

Built-in voice IDs:

- `NATF0` `NATF1` `NATF2` `NATF3`
- `NATM0` `NATM1` `NATM2` `NATM3`
- `VARF0` `VARF1` `VARF2` `VARF3` `VARF4`
- `VARM0` `VARM1` `VARM2` `VARM3` `VARM4`

`--voice NATF2` resolves to `NATF2.pt` from the downloaded `voices/` bundle.

## Notes

- First run downloads model assets from Hugging Face.
- Local and web clients are barebone and do not include echo cancellation. Use headphones to avoid feedback.

## Attribution

This project is an MLX port of NVIDIA PersonaPlex for Apple Silicon.

- NVIDIA PersonaPlex repo: `https://github.com/NVIDIA/personaplex`
- PersonaPlex model card: `https://huggingface.co/nvidia/personaplex-7b-v1`

## Citation

If you use PersonaPlex in research, cite:

```bibtex
@misc{roy2026personaplexvoicerolecontrol,
  title={PersonaPlex: Voice and Role Control for Full Duplex Conversational Speech Models},
  author={Rajarshi Roy and Jonathan Raiman and Sang-gil Lee and Teodor-Dumitru Ene and Robert Kirby and Sungwon Kim and Jaehyeon Kim and Bryan Catanzaro},
  year={2026},
  eprint={2602.06053},
  archivePrefix={arXiv},
  primaryClass={cs.CL},
  url={https://arxiv.org/abs/2602.06053}
}
```

## License

- Code: MIT (`LICENSE`)
- Model weights: NVIDIA Open Model License (via Hugging Face model card)
