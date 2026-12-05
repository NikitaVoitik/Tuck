# Tuck

Hover the notch → your hidden menu bar icons appear in a panel that grows out of it. Click one to open its menu.

## Build & run

```sh
./scripts/build-app.sh --install   # → build/Tuck.app, copied to /Applications and relaunched
                                   # (without --install it only builds)
```

Permissions:
- **Accessibility** (required): to find menu bar icons, open them, and move them.
- **Screen Recording** (recommended): to capture the real look of icons. Without it tiles show cached icons, symbols or app icons.
- **The « button** ("Show Hidden Menu Bar Items", which macOS shows whenever an icon is hidden) is covered by a small window that shows the menu bar *live*, the way blur effects do: WindowServer backdrop layers with a displacement map show, over the «, the empty bar 26 pt to its right. Nothing is captured and nothing goes stale (changing wallpapers, VoiceInk's recorder, anything), no Screen Recording needed, no measurable cost. These are private Core Animation classes, probed at runtime; if a macOS update removes them, Tuck falls back to a picture of the bar retaken every few seconds (needs Screen Recording). While the app in front hides the menu bar (games, full-screen video) the cover steps aside. Clicks on it act like clicks on Tuck's icon.

## Using it

- **Choose icons:** open the notch and click the four-squares button. Every icon is listed: the ones in the notch first, then the ones in the menu bar (dimmed). Click an icon to move it across; quick clicks queue up, and clicking a queued icon again cancels it. Untucked icons go back where they were.
- **By hand:** ⌘-drag an icon onto the left part of the Tuck icon. Hidden icons stay hidden while you ⌘-drag other icons; ⌘-dragging the Tuck icon itself narrows it first so macOS can move it.
- **Open:** hover the notch, or click the Tuck icon. **Right-click** a tile (or ⌃-click) for the item's secondary menu.
- **Icon colours:** tiles are white, except colours on the allowlist (right-click → Icon Colours; default red, orange, yellow, green), which are kept and snapped to Apple's dark-mode system tones so status cues like a green "connected" dot survive.
- **System readings:** CPU, RAM, GPU and temperature are Tuck's own tiles, read natively (readers adapted from Stats, MIT); the Stats app isn't needed. Click one for its details in the notch, each with the last minute as a graph: **CPU** per-core load, efficiency/performance-core averages, user/system/idle, load average, uptime, process count and the busiest processes; **Memory** app / wired / compressed / cached / free, what the compressed memory holds, pressure and how much is available, swap size and swap/page traffic per second, and the biggest processes; **GPU** model, cores, utilization / renderer / tiler, memory in use and allocated, temperature and resets; **Temperature** CPU (hottest, average), GPU, SSD, battery, airflow, palm rest and Wi‑Fi, fans with their range, system / adapter / battery power, and battery charge, health, cycles, state and charger. In the CPU and Memory process lists, click a process to select it (it stays in place while the rest update) and click the × that replaces its icon to force-quit it (`kill -9`, as Stats does; Tuck and loginwindow are refused); click the row again to deselect. ‹ goes back, Activity Monitor opens it. Show or hide each tile in Choose Icons. Everything is sampled once a second while the notch is open, and (**Record Stats in Background**, on by default) every 2.5 s while it's closed, what processes are doing every 15 s (about 0.2% of one core), so the graphs (click one to switch between the last minute and the last 10 minutes) show what you missed; with it off nothing runs while the notch is closed. The details are read only while their view shows; anything a Mac doesn't report is left out.
- **What's using the CPU / memory:** the CPU and Memory views group processes into activities: a build with its compilers ("iOS build · Rise", "Swift build · Tuck"), an agent and its tools, an iOS Simulator device with everything running in it, an app with its helpers. **Now** shows them live, **Last 10 min** the average over the last 10 minutes (including builds that already finished, with when), **Processes** the plain list. Work started by an agent of T3 Code links its thread (T3 puts `T3CODE_THREAD_ID` in the agent's environment; only that variable is read): click it to open the thread in T3 Code. A simulator links the thread whose commands name its UDID. Builds count their short-lived compiler processes too (the CPU time a parent collects from its ended children), and a build that starts and ends between two samples is still named (new processes are noted every 2.5 s). Other users' processes (WindowServer, root daemons, often a third of all CPU) are read through `/bin/ps`, macOS's own background work is grouped by job (Spotlight, Time Machine, Photos, iCloud, Apple Intelligence & Siri, logging…), and what no process accounts for is shown as **macOS kernel**, so the list adds up to the CPU total. Click an activity for its processes. Each list shows up to 20 rows (Processes the top 15); scroll over it (wheel or trackpad) for the ones that don't fit.
- **Fan control:** in the Temperature view, each fan has **Auto** and **Max** buttons and a slider (drag to set a speed, applied on release; clamped to the fan's own range). Setting fan speeds needs root, so Tuck ships a tiny helper (`TuckFanHelper`, adapted from Stats' SMC code, MIT) that Tuck installs by itself at launch with one macOS password prompt (SMJobBless, as Stats does; nothing to find in System Settings), and updates the same way when a new Tuck changes it. Cancel the prompt and Tuck stops asking; **Enable fan control** in the Temperature view asks again. The helper only accepts Tuck (code-signing check both ways), and gives every fan back to macOS when Tuck quits or crashes and whenever it starts. **Remove Fan Control** in Tuck's menu resets the fans and uninstalls the helper.
- **Fresh values:** tiles show the last captured picture of each icon. Hidden icons aren't drawn anywhere, so up-to-date values in other apps' icons need Live Icons, which opens macOS's overflow under the panel (one click on «, with your pointer input held and replayed) and streams it.
- Right-click the Tuck icon for Choose Icons, Live Icons, hiding the «, Launch at Login, Save Diagnostics, Quit.
- **Screen Time Downtime** hides every app that isn't Always Allowed, Tuck included. While macOS won't show Tuck, it stops hiding icons (they're back in the menu bar) and tucks them again when Downtime ends. To keep Tuck working during Downtime, choose **Keep Working During Downtime…** in its menu and switch Tuck on under Always Allowed (Screen Time only lists apps it has seen in front, so the list may take a while to include Tuck).
- **macOS 26 and earlier** (no MenuBarAgent, no «): the divider is fitted by measuring the bar instead of from MenuBarAgent's layout, a tucked icon is shown again for a moment (the divider narrows) when you click its tile or untuck it, and Live Icons and the « cover, which need macOS 27's overflow, are left out of the menu. Not yet tried on a 26.x Mac.
- The camera/mic privacy indicator can't be moved: ⌘-dragging it crashes macOS 27's MenuBarAgent, so Tuck blocks that drag.

## How it works (macOS 27)

The reverse-engineered internals of the macOS 27 menu bar are written up in [docs/macos27-menubar.md](docs/macos27-menubar.md): the layout and fit rule, the overflow «, item identity and persistence, input, accessibility and IPC. Per-topic notes with binary addresses are in [docs/menubar-re/](docs/menubar-re/).

- `MenuBarAgent` draws every menu bar icon in one "slot" per enabled item; the slot tree (its window's accessibility children) says which app owns each slot and which are hidden under the « button. That's the source of truth for what's hidden and in what order.
- The Tuck icon is the divider: it widens itself (glyph at its right end) until there's no room left for anything on its left, so macOS hides those icons. The width is computed from MenuBarAgent's own layout rule (an icon can start no closer than 20 pt to the notch, the leftmost icons are hidden first, a hidden icon adds the 16-pt «), minus a little slack so live-updating icons on its right (percentages, the clock) can change width without anything flashing back. The bar is right-anchored, so the result doesn't depend on Tuck's current width and can't oscillate. Refits are event-driven (the icon's window moves, or a front app's menus reach past the notch); nothing polls.
- Moving an icon is a ⌘-drag (the only way macOS offers). While Tuck does one, your real pointer input is held back and then replayed (cursor position and clicks), so the two never fight and nothing leaks through the panel.
- Icons are pressed through Accessibility (`AXPress`), which works even while they're hidden; system icons hidden from `AXExtrasMenuBar` (e.g. Focus) are pressed through their slot.
- **Live icons** (opt-in): while the notch is open, Tuck expands the system overflow (which draws hidden icons left of the notch, under the panel) and streams that strip with ScreenCaptureKit.
- When the notch is closed nothing runs: no timers, no polling. A tiny window over the notch wakes Tuck when the pointer arrives.

## Layout

```
Sources/Tuck/
  main.swift                  app entry
  AppController.swift         orchestration: scan → fit → open/close → choose icons → click
  StatusIcon.swift            the Tuck status item that doubles as the divider (fitting)
  MenuBarScanner.swift        Accessibility discovery, MenuBarAgent slot tree, press, ⌘-drag
  DragGuard.swift             event taps: blocks the crashing ⌘-drag, holds/replays input during Tuck's own drags
  ChevronCover.swift          covers macOS's « button with the live bar beside it (LiveCover)
  LiveCapture.swift           ScreenCaptureKit stream, glyph extraction, glyph cache
  IconColors.swift            colour allowlist for tiles
  FanControl.swift            installs (SMJobBless) / talks to the fan helper
  SystemStats.swift           CPU / RAM / GPU / CPU-temperature readers (adapted from Stats, MIT)
  StatDetail.swift            per-core, memory breakdown, GPU, sensor/fan and per-process readers for the detail views
  StatDetailView.swift        the detail view shown in the notch
  ProcessActivity.swift       process sampling (incl. ended children), grouping into activities, T3 thread lookup
  ActivityViews.swift         the activity list in the CPU / Memory views
  MenuBarFreeze.swift         still image over the bar while macOS's overflow is expanded
  DebugRecorder.swift         test hook: records the top of the screen frame by frame
  NotchModel.swift            state + geometry
  NotchWindowController.swift panels, hover state machine, tile hit-testing
  NotchViews.swift            SwiftUI notch UI
```

Formal verification (TLA+, following pstack's create-formal-verification-skill): each folder under `Verification/` has a one-command `check.sh`, a `fingerprint.sh` that says whether the covered code changed, and a project skill in `.claude/skills/` with its coverage, assumptions and known findings.
- `PointerHold`: your clicks and pointer survive Tuck's own clicks and ⌘-drags (`verify-pointer-hold`).
- `DividerFit`: the divider settles with every icon left of it hidden, and never oscillates (`verify-divider-fit`).
- `ArrangeQueue`: Choose Icons clicks, queueing, Done and reopening (`verify-arrange-queue`).
- `NotchStates`: the notch's open/close state machine (`verify-notch-states`).

Debug hooks (for testing): `com.talialabs.tuck.debug` distributed notifications — `state`, `scan`, `arrange`, `open`, `close`, `detail <cpu|ram|gpu|temperature>`, `activities` (logs the last 10 minutes' activities), `render <cpu|ram|gpu|temperature> <path>` (draws a detail view off-screen with live data), `openthread <id>`, `panelshot <path>`, `record <dir> <secs>`, `holdtest <secs>`.

## Credits

The system readers (`SystemStats.swift`, `StatDetail.swift`) and the fan helper's SMC code and fan-control sequence (`TuckFanHelper`) are adapted from [Stats](https://github.com/exelban/stats) by Serhiy Mytrovtsiy, MIT License. The license ships in the app as `Contents/Resources/ThirdPartyNotices.txt`.

## License

Tuck is released under the [MIT License](LICENSE). Code adapted from Stats keeps its own MIT notice (see Credits).
