# Notch island

The compact island uses the notched display's safe-area height and auxiliary menu-bar areas. It widens within the menu bar, with a short live voice line on the left and a fixed-size status dot on the right. The wings are symmetric and at most 44 pt each. Visible menu-extra windows reserve six points of separation; the smaller free side sets both widths. If another notch app occupies the wings, Juno keeps its compact window inside the physical notch and hides both indicators. Screen-wide menu-bar backing windows do not expose individual item bounds, so detection is best effort. At rest its window is hidden.

Hover over the physical notch for 180 ms, or click it, to open the panel. When another app keeps a window over the notch (Vorssaint, for example), hovering belongs to that app: Juno opens only on a click on the notch or with Control-Option-J, and its open panel sits one window level above the other app (back below it at rest). A panel opened with the hotkey stays until the pointer has visited it and left, or the hotkey is pressed again. Leaving the panel collapses it after 350 ms, including when the type field was focused. Confirmations wait in the compact island until opened. Opening the panel never makes it key; clicking its type field can accept keyboard input without activating Juno.

The pure-black outline includes inverse shoulder curves and rounded bottom corners. It deliberately bypasses the window-wide AMOLED background modifier, which otherwise paints an opaque rectangle behind its transparent corners. Expansion takes 450 ms; Reduce Motion skips the window animation. The voice line uses the display clock while active and pauses at rest or under Reduce Motion.

For an isolated UI preview, build without accessing the local signing key:

```sh
JUNO_SIGN_IDENTITY=- ./macos/Juno/build.sh
JUNO_HOME=/tmp/juno-island-home macos/Juno/build/Juno.app/Contents/MacOS/Juno \
  -JunoVault /tmp/juno-island-vault \
  -JunoIslandPreview YES -JunoDemo speaking \
  -JunoIslandMode expanded -junoShowInDock NO -junoBackground amoled
```

Use `idle`, `compact`, or `expanded` for `JunoIslandMode`. Omit that argument to exercise normal hover behaviour. The preview creates no main window and starts no models, check-ins, sync or screen tracking. It requests no microphone, Calendar, Reminders or screen permission. Forced preview states deliberately bypass full-screen hiding to allow screenshots; ordinary operation retains it. Use a notched display.

Do not install the preview or quit another running copy of Juno. A running installed copy may still show its old overlay in preview screenshots.
