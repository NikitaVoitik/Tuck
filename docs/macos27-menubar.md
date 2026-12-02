# How the macOS 27 menu bar works (reverse-engineered)

macOS 27.0.1 (26A434), Apple M1 Pro, built-in display (1800 pt wide, notch x 790–1010, bar 39 pt). Written 2026-11-03.

## How this was found

- **Static analysis** of `/System/Library/CoreServices/MenuBarAgent.app/Contents/MacOS/MenuBarAgent`, the stripped arm64e Swift binary that statically contains the `MenuBarCore` module. Tools used:
  - `ipsw` swift-dump / class-dump for type and field metadata;
  - strings and cross-references;
  - radare2 / otool disassembly;
  - Ghidra 12.2 decompilation.
- **Static analysis of the client frameworks** (`MenuBarClientCore`, `MenuBarClient`, AppKit) inside the dyld shared cache.
- **Live, read-only observation:**
  - MenuBarAgent's logs;
  - Accessibility (AX) reads and AXObservers;
  - small test programs that create their own status item and measure what happens.
- **What wasn't possible:** SIP is on, so no debugger could attach to MenuBarAgent. Every claim comes from code reading or measurement, not from stepping through it.

Evidence legend:
- **[V]** verified live on this Mac;
- **[S]** read from the binary (addresses are in the per-topic notes);
- **[I]** inferred.

The per-topic notes, with addresses and the reasoning behind each claim, are in [`menubar-re/`](menubar-re/):
- [layout.md](menubar-re/layout.md): the layout engine;
- [order-persistence-drag.md](menubar-re/order-persistence-drag.md): identity, persistence, sort, allow-list, drag;
- [overflow-input-ax.md](menubar-re/overflow-input-ax.md): the overflow «, input, AX tree, reveal;
- [client-ipc.md](menubar-re/client-ipc.md): the AppKit side, IPC, entitlements.

The probe programs are in [`menubar-re/tools/`](menubar-re/tools/).

---

## 1. Architecture

**One process draws the whole menu bar: MenuBarAgent (MBA).** This includes app menus, status items, Control Center items, the clock, Live Activities and the AV/privacy module. Apps no longer own any window in the menu bar. [V][S]

**Status items are FrontBoard scenes.** [V][S]
- Each `NSStatusItem` (concrete class `NSSceneStatusItem`) opens two FBSScenes in MBA's workspace `com.apple.appkit.status-items`, reached via mach service `com.apple.MenuBarAgent.systemservices`:
  - a control scene, `NSStatusItemScene`;
  - a rendering scene, `NSStatusItemVariantScene`, id `<UUID>-Variant[Presentation]`.
- The app still draws into an off-screen `NSStatusBarWindow` (fake window number 4294967296). MBA shows that window's CAContext inside its own slot view.
- **App → MBA** (client settings):
  - `autosaveName`, `visible`, `allowUserRemoval`, `terminateOnRemoval`;
  - `priority` (always 1000 for third parties);
  - `systemInsertOrder` (−1);
  - `savedPreferredPosition`;
  - the hosted view size, which is how the item's length reaches MBA;
  - accessibility tokens.
- **MBA → app:** only `screenOrigin`, `occlusionState`, appearance, `appearsActive`, `menuBarHeight` and `displayIdentifier`. **Nothing says "you are hidden in the overflow."**

**App main menus (File, Edit, …)** are a separate path: `MBMenuBarItemManager` over the `com.apple.MenuBarAgent.menu-items` XPC service. Each app pushes its menu titles and gets back only the frames of its *own* titles (`layoutDidUpdateWithFrames:`). [S]

**MBA's internals are a component tree:**

```
WorkspaceController
 └ SpaceComponent (one per Space)
    └ MenuBarComponent
       ├ MenuBarSteadyStateLayoutComponent → MenuBarLayoutEngine.layout()
       ├ MenuBarOverflowComponent (the «)
       ├ MenuBarRevealComponent (auto-hide)
       ├ MenuBarOrderPersistenceComponent
       ├ DragCoordinatorComponent
       └ …
```

Components are re-evaluated whenever their `Input` (Equatable) changes. [S]

---

## 2. Item identity and position persistence

### Identity

MBA keys each item by a **persistenceID**. [S][V via log]

```
status:<bundleID>::<autosaveName>                 normal case
status:<executable file name>::<autosaveName>     no bundle ID (ad-hoc binary)
```

- `autosaveName` defaults to `Item-<n>`.
- The bundle ID comes from the client's **audit token**, through BoardServices `BSProcessHandle`. The app can't spoof it.
- Pid, scene UUID and the bundle's path are *not* part of the key.

**Why Tuck's item was re-placed when its path changed:** a Nov 2 MBA state dump lists Tuck's host with no `bundleIdentifier`. That was most likely a run of the bare binary rather than the registered bundle. Its key therefore differed from later `/Applications` launches (`status:com.talialabs.tuck::tuck.main`), and the stored position no longer matched. [S + log evidence][I for the cause]

### Stored positions

- MBA keeps one dictionary `[persistenceID: distance from the right edge of the bar, in points]`. Larger values mean further left. [S]
  - Key `TrailingItemPreferredPositions`.
  - Lives in MBA's suite `com.apple.MenuBar`, a group container that is TCC/sandbox-protected and unreadable from outside.
- The value is a **sort key**, not an absolute x. [S][V]
- **When it saves:** immediately after every ⌘-drop ("Persisting trailing item positions", twice per drop). [V log]
  - New, undragged items only get a *scheduled*, coalesced save. In the logs that save never actually ran. Don't count on an undragged item being persisted. [V log][I]
- **Legacy fallback:** `NSStatusItem Preferred Position <autosaveName>`, read from the *app's own* defaults. [S][V]
  - AppKit reads it in the app process and sends it as `savedPreferredPosition`.
  - MBA uses it **only if it has no stored entry for that persistenceID** (log: "Using legacy NSStatusItemHost preferredPosition …").
  - It is read **only when the item is created**. Changing it live does nothing; removing and re-creating the item applies the new value.
  - Measured placements: 100 → x 1588, 400 → x 1340, 700 → x 1226.
  - Control Center items get the same fallback from `com.apple.controlcenter`'s `NSStatusItem Preferred Position WiFi` etc.

### Sort order

`MenuBarTrailingSortOrder` has five cases: [S]
- `leading(displayPosition:)`
- `default(creationTime:)`
- `orderedTrailing(Int)`
- `absolutePosition(Int)`
- `systemTrailing(offset:)`

How they're used:
- **Items with a stored or seeded distance** are placed by that distance.
- **A brand-new item with neither** lands at the far **left** of the status items, which is why new items usually start out hidden. [V]
- **Private AppKit knobs** (`_statusItemWithLength:withPriority:`, `_setOverflowSpecifierPriority:`) are no-ops for third parties. [V]
- **`_statusItemWithLength:systemInsertOrder:`** creates an item that is never shown. [V]

### Allow-list ("Allow in the Menu Bar")

- Each app is tracked by `.bundle(id)` or `.adhocBinary(full URL)`. [S][V log]
  - MBA walks up the executable path to the enclosing app bundle and checks its code signature, so helper processes count as their app.
  - The list lives in `group.com.apple.controlcenter`, which is protected.
- New apps are allowed by default.
- A disallowed app keeps its scene but gets **no slot** (never laid out).
- **⌘-dragging an item and dropping it far from the bar disallows the whole app** ("Drag ended far from menu bar, removing item" → "Disallowed application"). [S]
- Entitlement `com.apple.private.menubar.allow` bypasses the list. [S]

---

## 3. The layout engine (which items are visible and which are hidden)

`MenuBarSteadyStateLayoutComponent` calls `MenuBarLayoutEngine.layout()` (`0x100223aa0`). [S]

### Pass order

The engine builds a list of passes and runs them in order. Each pass works the same way: if the layout already fits it stops; otherwise it changes one thing at a time and re-checks. [S]

1. **ResolveOverflowGroups**: moves overflowable items into the «.
2. **RemoveOptionalTrailingItems**: drops non-overflowable items whose priority is below 1000.
   - In edit mode (a ⌘-drag in progress), **OptimizeLeadingItemsVisibility** runs instead of steps 1–2.
3. **SwitchToMinimalWidths**
4. **OptimizeLeadingItemsLayout**: shrinks the app-menu spacing 20 → 14, then squishes the text, then uses a condensed font, then font size −1.
5. **Truncation**: truncates app-menu titles.
6. **AdjustForExclusionAreaExpansion**: only for a growing Live-Activity "software notch".
7. **JustifyLayout**
8. **CompactForSingleItemAfterExclusionArea**
9. **AssignFrames**
10. Then: **ExpandedLayoutCalculator** (the layout used while the « is open), **AssignCollapsedOverflowFrames**, and **RTLAdjustment**.

⇒ **Status items are pushed into the overflow *before* app menus get compressed or truncated.** A front app with long menus evicts status items first. [S]

### The fit rule

A layout fits when both of these hold, where `T` is the left edge of the leftmost visible right-side entry (including the «) and `L` is the right edge of the app menus: [S][V]

```
T ≥ notch.maxX + 20
T ≥ L + 20
```

- The notch counts as 20 pt wider on each side. Touching the line is allowed.
- App menus start at x = 20 and jump to the right of the notch if they would hit it. So with a menu-heavy front app, `L` can exceed `notch.maxX`, and the boundary moves.

**Verified on this Mac:** with the leftmost status item's right edge at 1075 and notch.maxX = 1010:

| Length | Slot | Result |
|---|---|---|
| 27, 28, 29 | x 1032 / 1031 / 1030 | visible, no « |
| 30 | x 1021 | **hidden**, « appears |
| 29 → 30 → 29 → 30 | | flips cleanly every time |

**There is no hysteresis, tolerance or timer in the fit test.** [V][S]

### Who gets hidden

- **Third-party status items:** every one has priority **250** (1000 only if `neverClip`), alignment insets of 8 pt per side, and belongs to the single overflow group `"trailingItem"` (« width 16, minimum 1 item). [S]
- **Control Center items** (Wi-Fi, Focus, Sound…) join that group behind a feature flag that is on here. Their priorities come from the ControlCenter process. [S]
- **Hide order: the leftmost eligible item first**, then the next one to its right, until the layout fits. [S][V]
  - Width plays no part, and there's no "skip the wide one".
  - Items with priority 1000 (clock, Control Center, the AV/privacy module, Live Activities) are never hidden.
  - That is why hidden items look non-contiguous: a priority-1000 item can stay between hidden ones.
  - A Live Activity (e.g. an iPhone delivery's progress) is a pill drawn first thing right of the notch, before the «. Verified 2026-11-05: notch.maxX 1010, pill 1033–1086, « at 1101. In AX it is a top-level `AXMenuBarItem` of an MBA window, with `AXIdentifier` `live-activity-pill-<bundle>-Activities` and `AXDescription` "Live Activity". It isn't nested like status-item slots. Tuck counts it as unhideable (`MenuBarScanner.currentLayout`). [V]
- **Delta layouts:** one stateful path, `prefersDeltaLayoutUpdate`, re-runs from the previous layout and can only hide more. A full layout recomputes from scratch. When MBA picks delta mode is unknown. [S]

### Geometry

- **Slot width = `NSStatusItem` length + 16.** Verified: 23→39, 60→76, 100→116. [V] The old memory note said +14; that is wrong.
- **Gap between neighbours** = `max(0, 16 − insetA − insetB)`. [S][V]
  - status item ↔ status item: 0;
  - status item ↔ CC item: 8;
  - CC ↔ CC: 16;
  - next to the AV module: 14;
  - Control Center ↔ clock: 12.5.
- **The bar is right-anchored.** The clock ends at displayWidth − 20, and changing one item's width shifts only the items to its left. [V]
- **The «** is 16 pt in the layout (≈17.5 in AX, at x 1050). It sits 8 pt left of the first visible overflowable item. [V]
- **Hidden items keep a slot**, stacked so their right edge equals the «'s right edge (1067 here).
- **While expanded,** hidden items are laid out in a strip that ends at notch.minX − 20 (x ≈ 423–770 with the notch at 790). [V]
- **The AX slot frame is the layout frame**, and the owning app's `button.window.frame` equals it exactly. [V]
- **Edge case (once):** an item wider than the space available even when expanded (length 1100) left no « at all. [V, cause unknown]

### What triggers a re-layout

Any change in the component's input: [S]
- any item's width (including live-updating icons and the front app's menu titles);
- the front app;
- the display or notch;
- items added or removed;
- a ⌘-drag;
- stored positions;
- the « opening or closing.

Frames animate. AX lags by about 0.1–0.5 s; the app's `didMove` lags by under 15 ms. [V]

---

## 4. The overflow « and its lifecycle

- **State is per Space.** Each Space's `MenuBarComponent` owns its own `MenuBarOverflowComponent`, holding `expandedOverflowGroup`. [S]
- **Only two things expand or toggle it** (`toggle` at `0x10020b080`): [S]
  - a click on the « (fires on **mouse-up**);
  - its accessibility custom action.
- **Nothing expands it** from: [S]
  - hovering;
  - keyboard navigation;
  - AXPress on a hidden item;
  - an app opening its menu.
- **It collapses only when:** [S]
  - (a) the « is clicked again;
  - (b) **the front app changes** (any app activation, including Tuck activating itself, ⌘-Tab, clicking the desktop so Finder becomes front);
  - (c) everything fits again, so the overflow disappears;
  - (d) MBA restarts.
- **There is no timer and no "pointer left" logic.** That's why it can stay open 20 s or more. The old note "collapses ~0.9 s after the pointer leaves" was really a front-app change. [S][I]
- **The accessibility route is a dead end for third parties.** [V]
  - The « is an `NSImageView` (AXButton, owned by MBA's pid, description "Show Hidden Menu Bar Items" / "Hide Menu Bar Items"), with a handler-based `NSAccessibilityCustomAction`.
  - From outside, `AXActionNames` is empty and reading `AXCustomActions` fails with −25200.
  - These all fail: performing `AXPress`, `AXShowMenu`, `AXPick`, `AXConfirm`, the bare label, `Name:<label>`, and `Name:<label>\nTarget:0x0\nSelector:(null)` (−25206 / −25200).
- **A real click is the only way to expand it.**
- **Analytics on expand only:** MBA logs `com.apple.ec.MenuBar.overflow.expanded` when it expands. Nothing is logged on collapse. [V]

---

## 5. Input and event routing

- **MBA is an AppKit app** (`MBApplication : NSApplication`, overriding `sendEvent:` but always passing events through). Clicks are handled as follows: [S]
  - the menu bar is `DisplayItemAppKitWindow` windows;
  - clicks go through gesture recognizers (`StatusItemCompatibilityGestureRecognizer`, `HoverGestureRecognizer`, click-outside recognizers that use global NSEvent monitors);
  - clicks on a status item are forwarded to the owning app as `NSStatusItemSendEventAction`.
- **Why `CGEventPostToPid` clicks are ignored while HID-level clicks work is still unknown.** The `sendEvent:` override isn't a filter. [S]
  - The likely causes are window/hit-test resolution for per-pid events, or the recognizer needing a consistent down/up gesture. [I]
  - Test: post a per-pid click while streaming MBA's log and look for `(AppKit) sendAction:`.
- **⌘-drag works like this:** [S]
  1. MBA's own recognizer detects it.
  2. MBA synthesizes a mouse event at the cursor.
  3. It calls `performWindowDragWithEvent:` on a ghost window.
  4. From then on **WindowServer tracks the real cursor and button**, so the drag only progresses while a HID-level button is held.
- **The app-side drag request** (`_dragStatusItemWithOffset:` → `NSStatusItemStartDragAction`) has no handler in MBA. [S]
- **Dropping near the bar** persists the order immediately. **Dropping far away** disallows the app (§2).
- **⌘-dragging the AV/privacy module crashes MBA.** The best clue: the drag session's source-element enum only has cases for status items and Control Center items, and the AV module has no persistenceID. The exact crash frame is unknown, and there is no crash report on disk. [S][I]
- **Background key input:** MBA receives keys in the background via `CGSSetBackgroundEventMaskAndShape(keyDown)` and tracks the front app via a `FocusObserver` on its own CGS connection. [S]

---

## 6. MBA's accessibility tree

```
AXApplication MenuBarAgent
├ AXWindow (0,0,1800,39) [AXRaise]
│  ├ <role-less slot> ×N, one per enabled item (not x-ordered), actions [AXPress]
│  │    ├ system item: AXGroup → AXMenuBarItem  id com.apple.menuextra.*  [AXShowMenu, AXPress, "Name:Remove from Menu Bar…"]
│  │    └ app item:    AXButton  (remote element, pid = owning app; hidden ones may report a zero frame)  [AXPress]
│  └ « AXButton (pid = MBA, only while something overflows; no actions)
└ AXExtrasMenuBar "Menu Extras": MBA-hosted system items + the « twin
```

[V]

- **Slots stay in the tree while hidden.**
- **AXPress on a hidden app item** runs inside the owning app and opens its menu without revealing the overflow. MBA logs `menu.opened source "app"`. [V][S]
- **Notifications from MBA you can observe:** [V]
  - `AXUIElementDestroyed` (slot or « removed);
  - `AXLayoutChanged` (an item's hosting registered);
  - `AXValueChanged` when the « appears.
- **Notifications that don't come:** `AXMoved`/`AXResized` on slots never fire. Whether `AXValueChanged` fires on a toggle is unverified.
- **Filter by pid.** An AXObserver on MBA's pid also receives the *front app's* notifications, because MBA hosts its remote UI. Check `AXUIElementGetPid == MBA`.

---

## 7. What a third-party app can observe

| Want to know | How | Notes |
|---|---|---|
| My own item moved, re-laid out or was hidden | `NSWindowDidMoveNotification` on `statusItem.button.window` | Frame = slot frame. Fires within 15 ms. The first placement animates through transient y values. [V] |
| My own item is in the overflow | Geometry only: `frame.maxX ≈ «.maxX`, or `minX < notch.maxX + 20` | `occlusionState`, `isVisible` and KVO don't change. [V] |
| Overflow open or closed | Read the «'s AXDescription ("Hide…" = open). Expect a collapse on `NSWorkspace.didActivateApplicationNotification` | No darwin or distributed notification exists. [S][V] |
| Other apps' items | MBA's AX slot tree | The utilities XPC that would list them needs an entitlement. [V] |
| A menu-bar menu is open | Distributed `com.apple.HIToolbox.beginMenuTrackingNotification` / `endMenuTrackingNotification` (MBA posts them) | Not verified live. [S] |

---

## 8. MBA services and entitlements

From MBA's `Info.plist` `BSServiceDomains`, with the gating checked statically and probed live: [S][V]

| Service | Purpose | Unentitled app |
|---|---|---|
| `frontboard.workspace-service` (`com.apple.appkit.status-items`) | Status-item scenes | Open (all apps) |
| `menu-items` | App main menus, full-screen auto-hide, `setGloballyHidden` | Open, but scoped to the caller's own menus |
| `utilities` | `ping`, `listMenuBarItems`, `get`/`clearPreferredTrailingItemPositions`, `getDiagnosticState` (the full layout as JSON) | **Rejected**: `com.apple.private.menubar.utilities`. Verified: MBA logs "Connection missing entitlement" and calls throw `sessionNotActive`. |
| `visibility-restriction` | Allow-list assertions (assessment mode, session transition, Campo drag) | No entitlement check found. Untested (it's a setter). |
| `hide-attached-av-module`, `control-center-items`, `campo`, `av-module-provider`, `system-banners` | System features | Rejected (entitlements) |

---

## 9. Auto-hide reveal (full screen / "automatically hide menu bar")

- `MenuBarRevealComponent` uses a pointer "show" rect and a larger "keep visible" rect, with show/hide timers. Constants seen: 0, 0.05 s and 4 s; which one is which isn't attributed.
- The reveal mode is per Space (`alwaysVisible`, `autoHide`, `alwaysHidden`).
- The reveal progress is pushed to the full-screen app via `revealValuesChangedForSpaceID:…`.
- It does not interact with the overflow. [S]

---

## 10. What this means for Tuck

1. **Compute the divider width instead of probing it.**
   - Let `B = max(notch.maxX, leadingMaxX) + 20`, where `leadingMaxX` is the right edge of the front app's menus; it matters only if they wrap past the notch.
   - Let `R` = the item right of the divider. It doesn't move when the divider resizes. Then `D.maxX = R.minX − gap`, with gap 0 next to a status item and 8 next to a CC item.
   - The largest divider *slot* that stays visible with everything to its left hidden is `Wmax = D.maxX − (B + 24)`. The 24 is the 16-pt « plus its 8-pt gap.
   - Any slot width in `(Wmax − L.slotWidth, Wmax]` hides exactly the items left of it, where `L` is the item just left of the divider. Leave slack for live-width icons on the right.
   - Set `length = slot − 16`.
   - Items with priority 1000 to the left (e.g. the AV module) can't be pushed out; subtract their width.
2. **The 267↔285 oscillation is Tuck's own feedback loop. MBA has no hysteresis.**
   - Hiding the first item also *adds* the 16-pt «, so the space freed is never what the loop expects.
   - Fix: compute once from settled frames, ignore the moves Tuck's own resize causes, and re-fit only on outside changes (a width change to the right, front app, display, items added or removed, the « toggling).
3. **Collapse the overflow without the cursor:** any front-app change does it. Note that Tuck's own `NSApp.activate` or activation-policy flips also collapse it as a side effect.
4. **Expand: only a real click works.** The AX route is closed, so keep the current hold-and-replay click with the cursor hidden.
5. **Stable identity:** always launch the registered bundle (`open /Applications/Tuck.app`) and never change autosave names. Then the stored position survives relaunches and moves.
6. **Delete the stale legacy seeds** in Tuck's defaults (`NSStatusItem Preferred Position tuck.main = 500`, `tuck.divider = 110`). They silently re-place Tuck whenever its key has no stored entry.
7. **Moving Tuck's own item without a drag:**
   1. Pick a fresh autosaveName.
   2. Write `NSStatusItem Preferred Position <name>` = the wanted distance from the right edge in Tuck's defaults.
   3. Remove the item and create it again.

   Costs: each new name may leave an entry in MBA's store that can't be removed. Other apps' items still need a real ⌘-drag.
8. **Never end a synthetic drag far from the bar** (that disallows the app), and **keep blocking ⌘-drags on the AV module**.

---

## 10a. Covering the « live (verified 2026-11-06)

There is no API to turn the « off: it appears whenever a status item is in the overflow, and only an item whose own app sets `allowsOverflow = false` is dropped without one. Tuck covers it with a window that shows the bar live:

- **`CABackdropLayer`** (private QuartzCore), in a borderless window at `mainMenu + 1`, renders what's behind the window, every frame, in WindowServer: no capture, no recording indicator.
  - It renders only with a filter attached. Without one it is transparent.
  - It also sees its own window's layers below it.
  - `windowServerAware = true`.
  - `backdropRect` only clips where it draws. `zoom` scales around the layer's centre. `scale` lowers the resolution. `marginWidth` doesn't extend the capture past about 12 pt.
  - `CAReplicatorLayer` and `CAPortalLayer` copies re-sample at their own position, so neither moves the source.
- **`CAFilter` `displacementMap`** moves the source.
  - Inputs: `inputMaskImage`, `inputAmount`, `inputOffset`, `inputSourceSublayerName`.
  - Per pixel, it samples at x + R × amount and y + G × amount (in points). Blue is the output opacity. `inputOffset` is added to the map values.
  - The map is colour-managed into the screen's space, so build it in that space. In device RGB, pure red arrived on a P3 display as about (0.92, 0.20), a shorter diagonal shift.
- **One backdrop lets about 2.7% of the content behind it through.** A second backdrop with the same filter, stacked on top, reduces that to about 0.1%.
- **Tuck's layout:**
  - The window spans the « plus 2 pt either side (`cover`), and then `cover + 4` pt more.
  - The map is red 1 over `cover` and 0 elsewhere, with `inputAmount = cover + 4`.
  - The result: over the « it shows the empty bar right of it (the start of Tuck's divider), and elsewhere it shows itself.
  - It spans the bar's full height except the bottom row. Starting at y = 1 clamped the top edge and smeared it downward.
- **Measured:**
  - The shift is exact to the point, and the content is identical to the real bar within one level.
  - It's live: a window flashing behind it shows through every frame.
  - WindowServer CPU is unchanged within noise (sampled with `top`).
- **Limit:** the strip over the « shows what's 26 pt to its right, so anything with detail there would show twice. In practice that area is the empty start of Tuck's divider.

## 11. Still unknown

- **Delta layouts:** when `prefersDeltaLayoutUpdate` is used, and whether delta layouts keep earlier removals.
- **Control Center item priorities**, and the name of the feature flag that lets them overflow.
- **Exact frame formulas** for the collapsed and expanded overflow (the observed geometry is in §3).
- **Why per-pid posted events don't reach MBA's click recognizer.**
- **Whether `AXValueChanged` on the « fires on every toggle.**
- **Sorting:** the exact sort comparator, the save-coalescing delay, and whether a ⌘-dragged stored position always overrides a legacy seed.
- **The AV-drag crash frame.**
- **Why Tuck's host lacked a bundle ID on Nov 2.**
- **When MBA marks an item `occluded`.** It isn't overflow.

## 12. Side effects of the investigation

Throw-away status items were created (no clicks, AX actions, drags or setter calls were sent to MBA). MBA recorded each unbundled test binary as a tracked app: `sitest`, `sitest2`–`sitest7`, `ovfprobe`, `rev`, `rev2`, `dump`, `fit`. They may appear in System Settings → Menu Bar. They're harmless, but only removable from that settings pane, because the store is protected.
