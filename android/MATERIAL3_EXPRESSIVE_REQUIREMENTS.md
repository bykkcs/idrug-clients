# iDrug Connections — Material 3 Expressive design contract

Status: mandatory project guidance  
Last official-doc review: 2026-07-22  
Applies to: all Compose UI changes in `ui/src/main/java/pw/idrug/connections`

## 1. Source of truth

Use the official Material 3 and Android Compose documentation as the authority. Screenshots are
visual references, not permission to replace working interaction behavior.

- [Material 3 foundations](https://m3.material.io/foundations)
- [Material 3 styles](https://m3.material.io/styles)
- [Material 3 components](https://m3.material.io/components)
- [Material 3 top app bars](https://m3.material.io/components/app-bars/guidelines)
- [Material 3 FAB menu](https://m3.material.io/components/fab-menu/guidelines)
- [Android Compose app bars](https://developer.android.com/develop/ui/compose/components/app-bars)
- [Android Compose snackbar](https://developer.android.com/develop/ui/compose/components/snackbar)
- [Complete project source index](MATERIAL3_SOURCE_INDEX.md)

If the product requirement and the baseline Material guidance differ, preserve the product
requirement and document the intentional exception. Never invent a behavioral change from a
reference image.

## 2. Change protocol

Before editing a screen, record these five facts from the current code:

1. Which composable owns navigation and screen state.
2. Which child actually owns vertical scrolling.
3. Which app bar behavior is already expected: flexible/collapsing, pinned, or absent.
4. Which transient surface can be visible: FAB menu, snackbar, dialog, sheet, scanner, or picker.
5. Which callbacks cause real work and which callbacks only open UI.

Then classify every planned change as either:

- visual only: color, typography, spacing, shape, icon, or container hierarchy;
- behavioral: scroll, navigation, state ownership, modal presentation, action execution, or back.

Behavioral changes require an explicit product requirement. A visual redesign must not silently
change behavior.

## 3. Non-negotiable interaction rules

### 3.1 Flexible top app bars

The main destinations use a medium flexible/collapsing top app bar. The title starts expanded,
moves upward while the destination content scrolls, and becomes a small app bar title. It remains
collapsed until the content returns to the top.

Current Compose implementation pattern:

```kotlin
val scrollBehavior = TopAppBarDefaults.exitUntilCollapsedScrollBehavior()

Scaffold(
    modifier = Modifier.nestedScroll(scrollBehavior.nestedScrollConnection),
    topBar = {
        MediumFlexibleTopAppBar(
            title = { Text(title) },
            scrollBehavior = scrollBehavior,
            colors = TopAppBarDefaults.topAppBarColors(
                containerColor = MaterialTheme.colorScheme.surface,
                scrolledContainerColor = MaterialTheme.colorScheme.surfaceContainer,
            ),
        )
    },
) { innerPadding ->
    DestinationContent(Modifier.padding(innerPadding))
}
```

Rules:

- Always connect the app bar with `Modifier.nestedScroll(...)` on the scaffold/container that
  receives nested scroll from the actual `LazyColumn` or scrolling child.
- Always pass the same `scrollBehavior` instance into the app bar.
- Do not set an explicit `Text` style in the title slot. The component must supply the expanded
  and collapsed type styles.
- Do not replace a flexible app bar with a pinned/center-aligned bar for aesthetic reasons.
- Use a pinned top bar only for an intentionally non-scrolling surface or an explicit product
  requirement.
- Preserve full-width, straight-edged app bar containers and standard component heights.
- The app bar should start on `surface` and gain separation with `surfaceContainer` when scrolled.
- Main app bar actions are limited to one important action, or two only when necessary.

### 3.2 FAB menu

The Connections screen uses one trailing-edge `FloatingActionButtonMenu` with exactly two related
items: scan QR and import from clipboard.

Rules:

- Pressing the base FAB only toggles the FAB menu. It must not open a sheet or dialog.
- The base FAB transforms into the close button while expanded.
- Every menu item has both an icon and a visible text label.
- Items hug their content; do not force equal widths or custom square shapes.
- Back closes the menu before navigating away.
- Selecting an item first closes the menu and then executes exactly one action.
- Scan QR launches the scanner directly.
- Import from clipboard reads and imports directly.
- QR/clipboard errors are reported through the screen's shared `SnackbarHostState`.
- Do not open a `ModalBottomSheet` containing the same QR/clipboard actions. That duplicates the
  FAB menu and creates two transient layers for one user action.
- A dialog/sheet may follow a FAB item only when the selected action genuinely requires user input
  or confirmation, and the FAB menu has already closed.

### 3.3 Transient surfaces

Only one action-selection surface may be active at a time.

| Trigger | Correct surface | Incorrect extra surface |
|---|---|---|
| Base `+` FAB | FAB menu | Bottom sheet/dialog |
| QR item | System/Google scanner | Duplicate import sheet |
| Clipboard item | Immediate import | Duplicate import sheet |
| Recoverable in-app result | Snackbar | Toast plus snackbar |
| Destructive confirmation | Alert dialog | Snackbar used as confirmation |

State for a transient surface belongs as close as possible to the component that renders it. Do
not create an Activity-level nullable action merely to show a duplicate sheet after a FAB choice.

### 3.4 Snackbar policy

- Use the one shared `SnackbarHostState` supplied by the root `Scaffold`.
- Do not use Android `Toast` for in-app success, warning, or error messages.
- Do not create a second hidden `SnackbarHost` inside a modal surface.
- Do not add a close icon. Snackbars dismiss by timeout or swipe; an action label is reserved for a
  real action such as Retry or Undo.
- Keep messages brief, contextual, and non-technical unless the user opened diagnostics.
- Preserve INFO, SUCCESS, WARNING, and ERROR semantic tones without turning the snackbar into a
  permanent banner.

### 3.5 Predictive back

- Predictive back is enabled in the manifest and remains active across every in-app navigation
  level.
- Back hierarchy is editor → Connections, Settings → Account, Account/Routes → Connections, then
  the root Connections destination delegates to the system activity preview/exit.
- Gesture progress must drive a visible, restrained transform; do not replace predictive back with
  a completion-only `BackHandler`.
- Transient UI consumes back before its parent destination: dialog or menu first, then screen,
  then activity.
- A busy editor consumes back without closing or accidentally exiting the activity.

## 4. Foundations applied to this app

### Accessibility

- Every icon-only action has a localized content description.
- Decorative icons use `contentDescription = null`.
- Touch targets remain at least 48 dp even when the visible icon is smaller.
- Selected, expanded, loading, disabled, error, and connected states are exposed semantically.
- Text supports font scaling without clipping; do not use fixed heights around variable text.
- Verify light/dark contrast and do not communicate status using color alone.
- Preserve logical focus order and predictive/back behavior.

### Content design

- Labels describe the action, not the component: “Scan QR”, not “QR button”.
- Titles identify the current destination and stay short enough for the app bar.
- Errors say what failed and, when useful, what the user can do next.
- Do not repeat the same instruction in the title, body, snackbar, and modal.

### Design tokens

- Use semantic `MaterialTheme.colorScheme` roles; no screen-local arbitrary hex colors.
- Use `MaterialTheme.typography`; no ad-hoc `fontSize` for standard component text.
- Use `MaterialTheme.shapes` or shared iDrug shape tokens; no random per-card radii.
- Use `IDrugSpacing` and `IDrugSize` for project spacing and sizing.
- Prefer component defaults before introducing custom tokens.

### Layout and adaptive behavior

- Compact widths use bottom navigation; wider layouts use the navigation suite's appropriate rail.
- Content is centered with a maximum readable width while system bars and edge-to-edge insets are
  respected.
- Do not stretch compact controls merely to fill tablet width.
- App bars always span the window width.
- Use leading/trailing alignment so RTL mirroring remains correct.

### Interaction states

- Every interactive element accounts for enabled, disabled, pressed, focused, selected, loading,
  success, and error states where applicable.
- Prevent duplicate execution while scanner/import/network work is active.
- Loading state must not cause unrelated controls or titles to jump.

## 5. Style system

### Color

- On Android 12 and newer, use the system dynamic light/dark color scheme by default so wallpaper
  and appearance changes are reflected immediately; keep the static schemes only as the fallback.
- Use role-based surfaces: `surface`, `surfaceContainerLow`, `surfaceContainer`, and
  `surfaceContainerHigh` to communicate grouping and separation.
- Use primary/secondary/tertiary color roles for meaning and emphasis, not decoration density.
- Use `errorContainer`/`onErrorContainer` for persistent error surfaces.
- Avoid large saturated backgrounds. Expressiveness comes from hierarchy, shape, type, and motion.

### Typography

- Product typeface requirement: Google Sans, with an explicit platform-safe fallback.
- The current theme requests Google Sans through the Android font provider with best-effort
  fallback. Verify actual resolution on release devices; do not claim the typeface is bundled when
  it is not.
- For deterministic offline rendering, bundle only a properly licensed font asset or choose a
  product-approved fallback.
- Let Material components supply component-specific styles, especially flexible app bar titles.
- Use display/headline styles sparingly for screen hierarchy, title styles for groups, body styles
  for descriptions, and labels for controls.

### Shape

- Use stronger rounding for large tonal groups and cards, smaller rounding for nested controls.
- Use an official expressive `MaterialShapes` frame for prominent profile imagery. The account
  hero uses `Cookie9Sided`; do not replace it with a generic circle or add an unexplained badge.
- Preserve official shapes for app bars, FAB menus, buttons, fields, dialogs, and sheets.
- Avoid making every element a separate pill; related rows should often share one tonal group.

### Elevation

- Prefer tonal elevation and surface roles over large shadows.
- Reserve visible elevation for floating or temporarily overlapping elements.
- Do not add shadows to every card.

### Motion

- Use `MaterialTheme.motionScheme` effects and spatial specs.
- Use effects motion for fades/color/content changes and spatial motion for movement or container
  transforms.
- Preserve state and content continuity during destination transitions.
- A FAB menu originates from the FAB's top trailing corner and the FAB morphs to Close.
- Motion must explain hierarchy; it must not make text fall, flash, or teleport during first
  composition.

## 6. Component mapping for iDrug Connections

| Product need | Material component/pattern |
|---|---|
| Main destination title | `MediumFlexibleTopAppBar` + `exitUntilCollapsedScrollBehavior` |
| Main navigation | `NavigationSuiteScaffold` |
| Add/import choices | `FloatingActionButtonMenu` |
| QR capture | Google code scanner launched directly |
| Short result/error | Shared `SnackbarHostState` |
| Destructive action | `AlertDialog` |
| Mutually exclusive routing mode | Segmented/button group when labels fit; selection rows otherwise |
| Large related settings group | Tonal container with nested rows |
| Loading | Material loading/progress indicator without layout jumps |
| Configuration editing | Full destination/editor with predictive back; not an incidental modal |
| Account identity | Large avatar hero with immediately visible secondary Sign out action |
| Compact location choice | User-selectable adaptive grid or vertical entity cards |
| Configuration health | Full proxy round trip with an inline latency/reachability result |

## 7. Review checklist

Before marking a UI change complete:

- [ ] The screen's original navigation and state behavior is preserved unless explicitly changed.
- [ ] Scrolling the content visibly collapses and restores the flexible top app bar.
- [ ] The title moves and changes style through the app bar; it is not manually pinned.
- [ ] FAB press opens only the FAB menu.
- [ ] Each FAB item closes the menu and executes only its own action.
- [ ] No duplicate dialog/sheet appears for QR or clipboard import.
- [ ] Back closes transient UI in the correct order.
- [ ] Predictive back progress is visible and follows the defined screen hierarchy.
- [ ] All in-app messages use the shared snackbar host.
- [ ] Light, dark, long text, empty, loading, error, and disabled states were checked.
- [ ] Android 12+ follows system dynamic color; pre-Android 12 uses the static fallback.
- [ ] A location number remains visible when the preceding name is ellipsized.
- [ ] Profiles merge as variants only when their normalized location matches and transports differ.
- [ ] Bottom editor actions clear the navigation/gesture inset.
- [ ] 320–360 dp compact width and a wide/adaptive width were checked.
- [ ] Font scale and RTL do not clip or reverse meaning.
- [ ] Kotlin compilation and release resource shrinking pass.

## 8. Official documentation coverage index

This is the reading map for future design work. Open the relevant official page before changing a
component; do not rely on memory alone. The exact page inventory is maintained in
`MATERIAL3_SOURCE_INDEX.md`.

### Foundations

- Accessible design: overview, principles, designing, writing, and building for all
- Content design: overview, alt text, global writing, notifications, and style guide
- Customization: brand adaptation, watches, and XR considerations
- Design tokens: token hierarchy and implementation
- Interaction: gestures, inputs, selection, and states
- Layout: overview, scaffold, grids/spacing, breakpoints, RTL, and canonical layouts
- Usability and the Material glossary

### Styles

- Color: system, roles, choosing a scheme, static, dynamic, advanced, and resources
- Elevation
- Icons and Material Symbols
- Motion: overview, easing/duration, and transitions
- Shape
- Spacing
- Typography

### Components

- Navigation and structure: app bars, navigation bar, drawer, rail, tabs, toolbars
- Actions: all buttons, button groups, standard buttons, extended FAB, FAB menu, FAB, icon
  buttons, segmented buttons, split buttons
- Containment and display: badges, cards, carousel, divider, lists
- Selection and input: checkbox, chips, date picker, time picker, radio button, sliders, switch,
  text fields
- Feedback and progress: dialogs, loading indicator, progress indicators, snackbar, tooltips
- Menus and discovery: menus, search
- Temporary surfaces: bottom sheets and side sheets

## 9. Current dependency constraint

The project currently targets experimental Material 3 Expressive APIs. Do not casually change the
pinned Material/Compose/AGP versions as part of a visual fix. First verify that the required API is
present in the project's resolved dependency, then compile the exact release variant.
