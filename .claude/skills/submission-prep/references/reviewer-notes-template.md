# Reviewer Notes Template (regular edition)

Must be under 4000 characters. Update the NEW IN section each release and re-check every claim against the code.
The last submitted text is in `docs/exec-plans/app-store-*/review-notes.txt`.

```
Whisperer is an offline voice-to-text and meeting-notes app for macOS. The base app ($4.99) is dictation, file transcription, search, history and a dictionary. Meetings and AI notes are a one-time in-app purchase (Pro, $14.99).

NEW IN 2.1
- Quick Search: Option+Command+K (changeable in Settings) opens a panel that searches the user's own recordings. The shortcut uses Carbon RegisterEventHotKey; no keystrokes are monitored.
- Ask AI across meetings (Pro): in Quick Search or Workspace > Ask.
- Meetings: speaker talk time, merging speakers, and an option to record without opening the meeting window.

COMPLIANCE (2.4.5). No Accessibility API, CGEventTap, IOHIDManager, keystroke monitoring or synthetic key events. Text is copied to the clipboard and pasted by the user with Cmd+V. The Fn key is read as modifier state only (flagsChanged). No Accessibility or Input Monitoring permission is requested.

HOW TO TEST
1. Finish onboarding (microphone permission, then press the Download button on the last page; nothing downloads until you do).
2. Hold Fn, speak, release, then Cmd+V. Press Option+Command+K to search.
3. Pro: Workspace > "+" > "Meeting or call" shows "Part of Pro". Buy "Whisperer Pro" (com.ivy.whisperer.pro) with the sandbox account; Meetings, Calendar, LLM, Ask and MCP unlock. "Restore Purchases" is on the upgrade card.

PERMISSIONS AND ENTITLEMENTS
- device.audio-input: microphone for dictation and meetings. System audio (Pro, Core Audio process tap): the other side of a call, only after the user starts a meeting.
- files.user-selected.read-write: import and export through open/save panels.
- network.client: model downloads (Hugging Face), optional calendar sign-in (Google, Microsoft) and optional AI providers.
- network.server: listens on 127.0.0.1 only, in two places. (1) The optional local MCP server (Pro), OFF by default, bearer token required, so AI apps on the same Mac can read the user's own meetings. (2) The one-shot OAuth redirect listener of "Sign in with ChatGPT". Neither opens a port to the network.
- The camera is not captured or requested.

OPTIONAL CLOUD AI (Pro). By default notes and answers come from a model on the Mac (Qwen, or Apple's on-device model where available). The user may instead connect their own ChatGPT account or OpenAI, Anthropic or Gemini API key (Keychain). Text then goes directly from the Mac to that provider; audio is never sent and there is no developer server. For one meeting: that meeting's transcript and the question. For Ask across meetings: the question and matching passages from meeting transcripts and notes, and from dictations only if the user includes them in the search. A consent screen naming the provider is shown before anything is sent.

DOWNLOADS (4.2.3). Every model download starts from a button that names its size. Nothing is fetched at launch.

No account required. No analytics, ads or subscription. Privacy: https://whispererapp.com/privacy
Export compliance: HTTPS only (exempt).
```
