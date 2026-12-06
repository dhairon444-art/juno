# Notch island review

Built and captured on the built-in notched display, with Dia open behind Juno. These are 850 × 300 px crops of real screen captures, centred on the notch. The screen reports a 277 × 50 pt physical notch.

| State | Before | After |
| --- | --- | --- |
| Idle | ![Before idle](before-idle.png) | ![After idle](after-idle.png) |
| Speaking, compact | ![Before compact](before-compact.png) | ![After compact](after-compact.png) |
| Expanded | ![Before expanded](before-expanded.png) | ![After expanded](after-expanded.png) |

The installed Juno process was left running. Its old “Paused” pill remains below the menu bar in the idle and compact captures; it is separate from the preview. The blue timer in the menu bar also belongs to another app. The background page changes because the owner continued using Dia during the captures.

The before build uses the branch's original island and compact-panel sources, with the isolated preview entry point. AMOLED is enabled in both builds to reproduce the opaque rectangular background. The after build removes that background outside the island outline, adds inverse shoulders and rounded bottom corners, and reduces the panel to a reply and one quiet control row.

The compact follow-up replaces the clipped name in the [first compact capture](compact-overlap-reference.png) with a fixed-size status dot. Each wing is at most 44 pt wide. Nearby menu-extra windows reserve six points of separation, and the smaller available side sets both wing widths. If either side cannot fit its indicator, both are hidden. Juno never renders compact text.

Vorssaint currently exposes a 385 pt window across the notch and both wings. Juno detects it and suppresses its compact indicators, leaving its window inside the 277 pt physical notch. The compact screenshot still shows the speaking preview; the visible icon and timer belong to Vorssaint. Detection uses window geometry without requesting new permissions. Individual menu extras grouped inside a screen-wide system window cannot be detected this way.

Verified:

- `JUNO_SIGN_IDENTITY=- ./macos/Juno/build.sh` completes, including ad hoc signing. Existing Calendar/EventKit concurrency and Combine import warnings remain.
- Idle has no on-screen preview window. With Vorssaint occupying both wings, compact is 277 × 50 pt at screen Y=0. With clear space it can grow to 365 × 50 pt. Expanded remains 433 × 178 pt at Y=0, at window layer 25. See [window-checks.json](window-checks.json).
- Dia's PID remained frontmost before and after every launch. The preview creates no main window and starts no engine or sync.
- Shape containment checks pass for transparent shoulders and bottom corners at both sizes.
- Compact-space checks pass for clear space, a competing notch overlay, a partially occupied right wing, blocked right/left wings, and an unrelated window below the menu bar.
- `git diff --check` and `zsh -n macos/Juno/build.sh` pass.
- The idle preview reported 0.0% CPU after two seconds; this is a short observation, not a benchmark. Active animations use the display clock. Frame-rate profiling was not performed.

Hover/click opens the panel; leaving it schedules collapse after 350 ms, including while typing. Pending confirmations no longer expand or take key focus automatically. Compact clicks pass through; expanded menu-bar areas outside the physical notch also pass through. These paths were reviewed in code; physical pointer interaction, multiple displays and full-screen Space transitions were not exercised on the owner's desktop.

No app was installed and no owner's Juno process was stopped. The first default-signing attempt waited on the existing local signing identity and was cancelled; verification builds used the new ad hoc signing override. No permission dialog was accepted or changed.
