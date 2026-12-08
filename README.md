# Cadence

A dictation-first, on-device AI writing app for iOS, designed and optimized for **iPhone Duo**.

Speak naturally to add sentence blocks onto a clean blank page, drag blocks anywhere to reorganize your thoughts, mark blocks as editorial annotations, and tap any block to refine it with spoken commands powered by Apple's on-device `FoundationModels`.

## Screenshots (iPhone Duo)

| Unfolded Writing Canvas & Vertical Bar | Slide-In Notes Sidebar |
| :---: | :---: |
| <img src="docs/screenshots/duo-unfolded.png" alt="Cadence unfolded on iPhone Duo showing sentence blocks, dashed dividers, bottom-right hold-to-dictate mic, and native right-edge Vertical Bar" width="520" /> | <img src="docs/screenshots/duo-sidebar.png" alt="Cadence on iPhone Duo showing the slide-in left Notes sidebar drawer" width="275" /> |

## Highlights

- **Hold-to-Dictate On-Device**: Uses Apple's streaming iOS 26/27 `SpeechAnalyzer` + `SpeechTranscriber` (with a hardened on-device `SFSpeechRecognizer` fallback) so continuous multi-sentence dictations and mid-thought pauses never drop earlier speech.
- **On-Device LLM Polishing & Editing**: Uses Apple's `FoundationModels` (`SystemLanguageModel.default`, `LanguageModelSession`) to turn raw transcripts into natural written prose and apply multi-turn spoken edit commands per block—100% locally.
- **Tactile Block Page**: Drag any block from anywhere to reorder live, delimit blocks with light dashed hairlines, and tap any block for a shared-geometry focus modal with per-block **Undo / Redo**, manual edit, and delete.
- **Annotation Blocks & Markdown Export**: Toggle any block between regular prose and an **Annotation** callout (e.g., *"Insert demo video here"*). Copying a note exports clean Markdown with annotations formatted as `> [Annotation] ...` blockquotes.
- **iPhone Duo Native Layout**: Supports iOS 27.1's native right-edge **Vertical Bar** (`axisBehavior(.verticalPreferred)` / `toolbarVerticalBehavior(.automatic)`), plus an interactive left-edge swipeable Notes sidebar across both portrait and unfolded Duo views.

## Requirements

- Xcode 27.2+ / iOS 26.0+ SDK (iOS 27.1+ for iPhone Duo Vertical Bar)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- Apple Intelligence enabled on device for on-device `FoundationModels` polishing and voice editing (falls back gracefully to deterministic cleanup when unavailable)

## Building Locally

1. (Optional, for physical device signing) Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and set your `DEVELOPMENT_TEAM`:
   ```bash
   cp Config/Local.xcconfig.example Config/Local.xcconfig
   ```
2. Generate the Xcode project:
   ```bash
   xcodegen generate
   ```
3. Open `Cadence.xcodeproj` in Xcode (or build/test via `xcodebuild`).
