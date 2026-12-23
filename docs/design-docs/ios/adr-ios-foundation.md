# iOS foundation: architecture decision records

Status: accepted 2026-11-24. Scope: the `WhispererIOS` target (iPhone + iPad) and its share extension.

## ADR-1: Share the engine by target membership, not by moving files

**Decision.** The iOS target compiles a fixed allowlist of files from `Whisperer/`, listed in
`WhispererIOSSupport/shared-engine.txt`. `scripts/ios/configure-ios-target.py` writes that list
as a `PBXFileSystemSynchronizedBuildFileExceptionSet` on the `Whisperer` root group whose target
is `WhispererIOS`.

- For a target that does not own a synchronized group, an exception set is an **inclusion** list.
  Nothing else in `Whisperer/`, and no file added there later, joins the iOS build by accident.
- The macOS target's membership is untouched.

**Why.** macOS build 13 was pending App Store submission. Extracting Swift packages would have
meant a large refactor of the shipping app first. The allowlist reuses the real bridges
(`WhisperBridge`, `SpeechAnalyzerBridge`, `AppleIntelligenceProvider`, `MeetingNotesSchema`,
`EvidenceSelector`, `SileroVAD`, `ModelDownloader`, …) with five small guards:

- `Logger`: AppKit and the log directory.
- `ModelDownloadConsent`: the `NSAlert` prompt is macOS-only.
- `LanguageProbe`: the Qwen case requires `canImport(MLX)`.
- `HealthTypes.swift`: split out of `HealthManager`, so the iOS build doesn't need AppKit.
- `AppleIntelligenceProvider`: iOS availability on `LanguageModelError`.

**Rules.**
- A file on the allowlist must not import AppKit or reach `AppState`.
- Edit the `.txt`, then run the script. Never hand-edit the exception set.
- The script sorts whole build-setting entries. Multi-line values stay intact. An earlier
  line-based version scrambled them; that is fixed.
- **Not shared** (macOS orchestration tied to `AppState`): `StreamingTranscriber`,
  `FileTranscriptionManager`, `MeetingEngines`, `MeetingAIService`, the Graph/MMBERT polish
  stack, which pulls in Hub/Tokenizers, and MLX/Qwen. iOS has its own orchestration in
  `WhispererIOS/Processing`.

**Revisit** when a third consumer appears. At that point, extract `WhispererEngine` as a local
package from the allowlist.

## ADR-2: whisper.cpp as a separate iOS static library, Core ML off

`scripts/ios/build-whisper-xcframework.sh` builds `whisper.cpp/build-ios/{device,simulator}/libwhispercpp.a`:
- one libtool-merged archive per slice, from `libwhisper` + `ggml*`;
- Metal with the shader library embedded, plus Accelerate/BLAS;
- `WHISPER_COREML=OFF`, the same reason as macOS (`audio_ctx` incompatibility). The script fails if
  `whisper_coreml` symbols appear.

The iOS target links the archive with per-SDK `LIBRARY_SEARCH_PATHS` and `-lwhispercpp`. The
simulator is arm64-only (`EXCLUDED_ARCHS[sdk=iphonesimulator*] = x86_64`). The macOS link of
`build-static/` is unchanged. Build outputs are git-ignored (`build-*/`), so run the script on a
fresh checkout.

## ADR-3: Persistence is SQLite with FTS5 via the system module; audio is in CAF parts

- **Database:** iOS doesn't reuse the macOS Core Data store, which has no full-text search and
  whose model is macOS-shaped. It uses `SQLite3` directly with WAL, `user_version` migrations
  and an FTS5 `search_index`. The tokenizer is `unicode61 remove_diacritics 2`, applied to
  normalized text: Hebrew niqqud stripped and final letters folded, Russian ё→е.
- **No third-party package**, which keeps the iOS target free of SPM dependencies.
- **Audio:** 16 kHz mono PCM in `Recordings/<uuid>/part-NNN.caf`. A new part starts on
  start/resume and every 10 minutes. CAF tolerates truncation (data chunk size −1), so a crash
  loses at most the unflushed tail.
- **Data Protection:** `completeUntilFirstUserAuthentication`, so recording continues when the
  device locks.
- **Models** are excluded from backup.

## ADR-4: Background, ASR defaults and entitlements

**ASR default** is Apple SpeechAnalyzer: on-device, no download. Whisperer V3 (turbo q5, about
547 MB) is optional and downloads only from a button that names its size (rule 4.2.3(ii)). Qwen3-ASR
stays behind a flag until device benchmarks pass.

**Background:**
- `UIBackgroundModes audio` covers recording.
- Processing uses `BGContinuedProcessingTask` (iOS 26) for user-started jobs with system progress
  UI, and `BGProcessingTask` for opportunistic catch-up. Neither is guaranteed.
- Jobs checkpoint in audio seconds and resume after relaunch.

**Purchases are universal.** The iOS target uses bundle id `com.ivy.whisperer`, the same as the Mac
app record 6758626671, so the existing non-consumable `com.ivy.whisperer.pro` unlocks iOS Pro.
- Optional subscriptions (`com.ivy.whisperer.ios.pro.monthly` / `.annual`) exist only in
  `WhispererIOSSupport/WhispererIOS.storekit` until the user approves creating them in ASC.
- The free tier is 30 minutes of local transcription. Recordings stay readable and exportable
  after it runs out.
- Adding the iOS platform in App Store Connect, creating products, uploading to TestFlight and
  submitting each require explicit confirmation.
