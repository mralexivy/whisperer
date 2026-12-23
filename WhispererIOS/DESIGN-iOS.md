# Whisperer iOS — design tokens and patterns

The iPhone/iPad app uses the editorial palette from the iOS spec §2, **not** the macOS navy palette in the root `DESIGN.md`. Tokens live in `WhispererIOS/Design/Theme.swift`; do not hard-code colors in views.

| Token | Light | Dark | Use |
|---|---|---|---|
| `Palette.canvas` | #F7F7F5 | #111211 | Screen background |
| `Palette.surface` | #FFFFFF | #1C1E1C | Cards, rows |
| `Palette.textPrimary` | #171A18 | #F4F5F2 | Body |
| `Palette.textSecondary` | #606762 | #A7AEA8 | Metadata (darker under Increase Contrast) |
| `Palette.accent` | #176B52 | #77D7B0 | Primary actions |
| `Palette.recording` | #C92D3B | #FF6975 | Recording state |

- **Type:** SF Pro through Dynamic Type roles in `TypeRole` (34 large title, 22 section, 17 body, 13 metadata at default size).
- **Spacing:** 4 / 8 / 12 / 16 / 24 / 32 (`Space`). **Radii:** 12–24 (`Radius`). **Touch targets:** at least 44 pt (`minTouchTarget`).
- **Motion:** 180–250 ms (`Motion`). Use `.motionAware(value:)` so Reduce Motion becomes a fade.
- **State is never color alone:** use `StatusBadge` (symbol + text) for recording status.
- **Waveform and scrubbers** are drawn from real RMS or playback data and stay left-to-right even in RTL layouts.
- **Haptics:** `Haptics.recordingStarted/Stopped/copied/warning`, gated by `AppSettings.hapticsEnabled`.

Screen principles (from the spec): current state first, one primary action per screen, honest copy when a capability is unavailable, and every screen has loading, empty, error and offline states. Click and flow tests use the `*.identifier` accessibility ids and the `-uiTestingPreviewServices` launch argument.
