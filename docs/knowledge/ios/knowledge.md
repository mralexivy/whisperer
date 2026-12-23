# iOS — knowledge

Facts from building the `WhispererIOS` target (2026-11-24). Decisions: `docs/design-docs/ios/adr-ios-foundation.md`.

## Project and build
- **A synchronized-group exception set can include files instead of excluding them.**
  - On the target that owns a `PBXFileSystemSynchronizedRootGroup`, `membershipExceptions` *excludes* files.
  - On any other target, the same list *includes* exactly those files.
  - The iOS target uses this to compile 37 macOS engine files without adding the whole `Whisperer/` folder to it.
- **Xcode normalises `project.pbxproj` while the project is open.** Space-separated values such as `HEADER_SEARCH_PATHS` and `OTHER_LDFLAGS` get rewritten as multi-line `( … );` arrays. Any script that edits build settings must treat a setting as a whole entry that ends at `;`, never as a single line.
  - A line-sorting script scrambled the arrays and the project stopped opening.
  - `xcodebuild` reported this as a misleading `NSCocoaErrorDomain 3840 "JSON text did not start with array"`.
- **`generic/platform=iOS Simulator` builds x86_64 as well as arm64.** An arm64-only static library therefore fails at link time. Fix: `EXCLUDED_ARCHS[sdk=iphonesimulator*] = x86_64`.
- **New targets default `IPHONEOS_DEPLOYMENT_TARGET` to the SDK version (27.2).** The app pins 26.0, the first version with SpeechAnalyzer and `BGContinuedProcessingTask`.
- **The new-target tool (`XcodeNewTarget`) puts the folder at the repo root, not where `targetGroupPath` says.** It created `WhispererIOS/`, `WhispererIOSTests/`, `WhispererIOSUITests/` and `WhispererShare/` at the top level, outside `Whisperer/`. That is why the macOS target cannot pick them up.

## Shared engine on iOS
- `LanguageModelError` (Foundation Models) is iOS 27 and later. The iOS 26 path falls back to the deprecated `LanguageModelSession.GenerationError` mapping.
- `FileManager.homeDirectoryForCurrentUser` does not exist on iOS. Logs go to `Library/Logs/Whisperer` inside the app container.
- These pull in packages iOS does not link:
  - The Graph/MMBERT polish stack needs `Hub` and `Tokenizers`.
  - Qwen3-ASR needs MLX.
  - Both are kept out of the iOS allowlist.
  - `LanguageProbe`'s Qwen case is guarded by `canImport(MLX)`.

## End-to-end pipeline validation (2026-11-24, `WhispererIOSTests/Integration/`)
- **Run on the simulator, the pipeline is real end to end** with real SQLite store, importer, scheduler, journal, CAF writer and `MeetingAnalyzer`. Only the speech decoder is substituted in the recovery suite (a word-per-second decoder behind the real chunk driver and real audio reader), so resumed and uninterrupted transcripts can be compared exactly.
- **`ggml` Metal cannot load a model on the iOS Simulator.** `whisper_init` traps (SIGTRAP in `_xpc_shmem_create_with_prot`, under `ggml_metal_buffer_set_tensor`). The sim GPU reports `has unified memory = false` and a 0 MB working set. `ModelResidency.usesGPU` is now `false` under `targetEnvironment(simulator)`. The log then reads `GPU (Metal): NO`, `using BLAS backend`, and decoding is single-threaded and slow (about 80-100% of one core). Devices keep Metal.
- **`SpeechTranscriber.isAvailable` is false on the simulator** (`AppleSpeechAssets.status` is `.unsupported`). `AppleSpeechEngine.prepare` throws `asrUnsupportedLanguage` (not `modelMissing`). The recording ends `.failed` with that code, audio untouched, and `retry` works. Real Apple Speech output needs a device.
- **`MeetingAnalyzer` reaches Apple Intelligence on the simulator** (provider `appleIntelligence` for English). Hebrew and Russian fall back to extractive notes. A notes run takes about 3 to 8 s.
- **The job table's `idempotency_key` is UNIQUE and `upsertJob` rewrites the row with the same key.** The transcribe, clean and enrich stages used the same key, so the first `clean` upsert turned the transcribe row into the clean row. The next enqueue, resume or relaunch found no transcribe job and transcribed again under a new revision. The in-memory fake store did not enforce the constraint, so unit tests missed it. Fixed by making stage keys `<key>#<stage>` in `JobJournal.stageJob`.
- **`delete(_:)` does not remove share exports** (export files are named after the title, not the id). They linger in tmp until `cleanUp` or the reconciler's one-day sweep. Recorded as a known issue in the test, not fixed.
- **`FileStoreReconciler` does not call `CAFPartFile.repairPart`.** It did not need to for the crash cases tested: AVFoundation reads a part left open (data size -1) and a closed part with a torn tail. For a closed, truncated part the header duration overstates the readable audio by about 30 ms.
- **Test environment hazard:** other agents run `xcodebuild test` on the same "WhispererTest" simulator. Each install of `com.ivy.whisperer` terminates the running test host (`installcoordinationd` terminate context) and Xcode reports "Test crashed with signal kill". A host launched by a killed run also stays stopped in dyld. Kill such stale hosts and reboot the simulator before a run. The whisper.cpp tests are opt-in (`TEST_RUNNER_WHISPERER_E2E_WHISPER=1`) for this reason.

## Tooling: an IDE session can delete `Package.resolved`
- **Symptom.** `Whisperer.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` showed as deleted in `git status` after builds, and macOS builds then resolved *newer* package versions than the pins (swift-huggingface 0.13 vs pinned 0.9, swift-collections 1.7.6 vs 1.5.0, swift-log 1.17.2 vs 1.15.0).
- **Cause.** The project had been opened in the Xcode app through the Xcode MCP (`XcodeOpenWorkspace`). While that IDE session was open, `xcodebuild` runs on the same project removed the file. A pristine checkout and a checkout with the new `project.pbxproj` both kept it; the file survived once the workspace was closed with `XcodeCloseWorkspace`.
- **Rule.** After any session that opens the workspace through the Xcode MCP, close it (`XcodeCloseWorkspace`) before running `xcodebuild`, and check `git status --short Whisperer.xcodeproj/project.xcworkspace` is clean afterwards. Restore with `git checkout -- <path>`. Never commit a deletion of the pins.

## Delete and exports
- Share exports are written to `<exports>/<recordingID>/` so `LibraryStore.delete` can remove them with the recording. Exports named only by title could not be tied to a recording and lingered until the age sweep.

## Real whisper.cpp on the simulator (2026-11-24)
- The simulator GPU reports no unified memory, so loading a model through Metal traps in `ggml_metal_buffer_set_tensor`. `ModelResidency.usesGPU` is false under `targetEnvironment(simulator)`; devices use Metal.
- On CPU, `ggml-large-v3-turbo-q5_0` transcribed the 8 s English test clip correctly and the Hebrew clip with the language pinned; about 300 s and 100 s of wall time on a quiet machine. A 5 s seam run scored 0.84 word similarity against the whole-file run, with some duplicated words ("usually I usually I"): seam behaviour at 5 s windows is a proxy only. Measure with 30 s windows on a device.
- Opt-in only: `TEST_RUNNER_WHISPERER_E2E_WHISPER=1 xcodebuild test … -only-testing:WhispererIOSTests/ImportToTranscriptTests`, and only with nothing else on the simulator.
