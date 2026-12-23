# iOS — hypotheses

Each needs a measurement on a real device before it becomes a rule.

- **CAF parts survive a crash.** A CAF part killed mid-write should be readable after the data-chunk size is patched to −1. Test with the Capture fault-injection tests and with a real force-quit.
- **Whisperer V3 (turbo q5) speed.** It should reach a final-pass RTF ≤ 0.5 on A17-class and newer iPhones with Metal. Older 6 GB devices are unknown. Spec §6 sets the gate.
- **Apple SpeechAnalyzer quality for Hebrew and Russian.** It may need `DictationTranscriber` assets rather than `SpeechTranscriber`, as on macOS (see `transcription/knowledge.md`). Confirm with a file transcription on iOS 26.
- **`BGContinuedProcessingTask` run time.** It should let a user-started 60-minute transcription finish with the screen locked. Measure how long the system keeps the task alive.
- **Background GPU for whisper.cpp.** Whisperer V3 runs on Metal, so a backgrounded `BGContinuedProcessingTask` needs `requiredResources = .gpu` *and* the `com.apple.developer.background-tasks.continued-processing.gpu` entitlement; without it the decode should fail or stall once the app leaves the foreground. Apple speech should be unaffected. Verify on a device that reports `.gpu` in `BGTaskScheduler.supportedResources`.
- **SpeechTranscriber result times follow `bufferStartTime`.** `AppleSpeechEngine` feeds part-local `bufferStartTime`s and treats `result.range` as part-local seconds. Confirm on a resumed file (startAt > 0) that segment times line up with playback.
- **`AssetInventory.status` on iOS.** On macOS it under-reported installed locales; `AppleSpeechAssets.status` therefore also trusts `SpeechTranscriber.installedLocales`. Check whether iOS needs that fallback.
