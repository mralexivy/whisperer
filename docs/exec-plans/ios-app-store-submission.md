# Whisperer iOS — App Store submission plan

Status: not submitted. Nothing in App Store Connect has been changed for iOS. Every step in "Needs explicit confirmation" requires the owner's go-ahead, one at a time.

## Decisions already made
- **Universal purchase:** the iOS app uses bundle id `com.ivy.whisperer` and is added as an iOS platform to the existing record "Whisperer - Voice to Text" (app id 6758626671). The Mac record already has the non-consumable `com.ivy.whisperer.pro`, which unlocks iOS too.
- **Free tier:** 30 minutes of local transcription in total. Existing recordings stay readable and exportable.
- Optional subscriptions `com.ivy.whisperer.ios.pro.monthly` and `.annual` exist only in `WhispererIOSSupport/WhispererIOS.storekit` for sandbox testing.

## Build facts to verify before upload
- iOS 26.0 minimum. iPhone and iPad. Share extension `com.ivy.whisperer.share`, App Group `group.com.ivy.whisperer`.
- `UIBackgroundModes`: `audio` (recording with the screen locked) and `processing` (opportunistic catch-up). Review notes must say recording is user-initiated and shows the system recording indicator.
- Usage strings: microphone, speech recognition, Reminders (full access, only after the user confirms export). All localized (en/he/ru).
- Privacy manifest: `WhispererIOS/Resources/PrivacyInfo.xcprivacy` (no tracking, no collected data; UserDefaults CA92.1, file timestamp C617.1, disk space E174.1, boot time 35F9.1). Re-audit against the final code with the review agent's list.
- App Privacy answers: Data Not Collected, provided nothing is sent off device. No analytics SDK is linked. If analytics is ever added it must carry buckets and error codes only.
- Rules from `docs/knowledge/app-store/rules.md` that apply: 1 (entitlements need a feature), 2 (public text must match code), 3 (explain in review notes), 4 (no custom EULA), 9 (no silent downloads — every model/asset download starts from a button that names its size), 10 (no clipped text in the reviewer's window), 11.
- `com.apple.developer.background-tasks.continued-processing.gpu` is **not** requested. It is restricted. Without it, long jobs use the system progress UI but no background GPU.

## Review notes (draft)
"Whisperer transcribes speech on the device. Recording is started by the user; the microphone indicator is visible. Background audio is used only to keep an in-progress recording going when the screen locks. No audio or text leaves the device unless the user shares an export. Speech models download only after the user taps a button that shows the size. A sample meeting is available without any permission or payment."

## Needs explicit confirmation (do not run without the owner)
1. Add the iOS platform to app 6758626671 (and any metadata/age-rating answers that creates).
2. Create the subscription group and products, if the owner wants subscriptions at all (a pricing change).
3. Archive and upload to TestFlight.
4. Create a beta group and invite testers.
5. Submit for App Review.

## Pre-submission checks
- `xcodebuild archive` for scheme `WhispererIOS`, then validate the archive.
- Skills: `appstore-preflight`, `app-store-compliance`, `app-store-audit`.
- Manual: 60-minute recording through a call, Bluetooth switch, lock and app kill on a real iPhone; thermal log; StoreKit sandbox buy, restore, refund; VoiceOver pass; Hebrew RTL and Russian screenshots.
