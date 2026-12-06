# Notch island review

Built and captured on the built-in notched display, with Dia open behind Juno. These are 850 × 300 px crops of real screen captures, centred on the notch. The screen reports a 277 × 50 pt physical notch.

| State | Before | After |
| --- | --- | --- |
| Idle | ![Before idle](before-idle.png) | ![After idle](after-idle.png) |
| Speaking, compact | ![Before compact](before-compact.png) | ![After compact](after-compact.png) |
| Expanded | ![Before expanded](before-expanded.png) | ![After expanded](after-expanded.png) |

The installed Juno process was left running. Its old “Paused” pill remains below the menu bar in the idle and compact captures; it is separate from the preview. The blue timer in the menu bar also belongs to another app. The background page changes because the owner continued using Dia during the captures.

The before build uses the branch's original island and compact-panel sources, with the isolated preview entry point. AMOLED is enabled in both builds to reproduce the opaque rectangular background. The after build removes that background outside the island outline, adds inverse shoulders and rounded bottom corners, and reduces the panel to a reply and one quiet control row.

Verified:

- `JUNO_SIGN_IDENTITY=- ./macos/Juno/build.sh` completes, including ad hoc signing. Existing Calendar/EventKit concurrency and Combine import warnings remain.
- Idle has no on-screen preview window. Compact is 433 × 50 pt at screen Y=0. Expanded is 433 × 178 pt at Y=0, at window layer 25. See [window-checks.json](window-checks.json).
- Dia's PID remained frontmost before and after every launch. The preview creates no main window and starts no engine or sync.
- Shape containment checks pass for transparent shoulders and bottom corners at both sizes.
- `git diff --check` and `zsh -n macos/Juno/build.sh` pass.
- The idle preview reported 0.1% CPU after two seconds; this is a short observation, not a benchmark. Active animations use the display clock. Frame-rate profiling was not performed.

Hover/click opens the panel; leaving it schedules collapse after 350 ms, including while typing. Pending confirmations no longer expand or take key focus automatically. Compact clicks pass through; expanded menu-bar areas outside the physical notch also pass through. These paths were reviewed in code; physical pointer interaction, multiple displays and full-screen Space transitions were not exercised on the owner's desktop.

No app was installed and no owner's Juno process was stopped. The first default-signing attempt waited on the existing local signing identity and was cancelled; verification builds used the new ad hoc signing override. No permission dialog was accepted or changed.
