# iDrug Connections — Material 3 Expressive design contract

Status: mandatory project guidance. Updated: 2026-07-22.

This file is the source of truth for UI decisions in iDrug Connections. New screens and redesigns must follow it. Do not replace correct Material behavior merely to make a screenshot look closer to a reference.

## 1. Product principles

- Preserve function and interaction behavior before changing appearance.
- Use Material components and semantic theme tokens instead of one-off custom containers and hardcoded colors.
- Keep one obvious primary action per screen. Secondary actions must have visibly lower emphasis.
- Prefer hierarchy through type, spacing, color roles, and grouped surfaces. Do not wrap every section in an elevated card.
- All interactive states must remain understandable without color alone.
- Support compact phones first and adapt at 600 dp and above. Respect system bars, gesture insets, font scaling, RTL, and landscape.
- Minimum touch target is 48 dp even when the visible icon is smaller.

## 2. Screen scaffold and scrolling

Every primary scrollable screen uses a single `Scaffold` with its top app bar, snackbar host, navigation, and FAB. The scrollable child consumes `innerPadding` once.

Primary list/settings screens use a medium or large flexible app bar that collapses into a small bar. In Compose:

```kotlin
val scrollBehavior = TopAppBarDefaults.exitUntilCollapsedScrollBehavior()

Scaffold(
    modifier = Modifier.nestedScroll(scrollBehavior.nestedScrollConnection),
    topBar = {
        LargeTopAppBar(
            title = { Text(title) },
            scrollBehavior = scrollBehavior,
        )
    },
) { innerPadding ->
    LazyColumn(contentPadding = innerPadding) { /* content */ }
}
```

Use `enterAlwaysScrollBehavior()` only when the bar should immediately return on downward scroll. Use `pinnedScrollBehavior()` only for a deliberately fixed compact bar, such as a non-scrollable detail flow. Never pin a large title merely for visual convenience.

App bars contain page identity, navigation, and at most one essential action (two only when unavoidable). Put larger action sets in the relevant screen content or a toolbar.

## 3. FAB and FAB menu

A FAB represents the most important screen action. When that action has several closely related entry paths, use a FAB menu.

- The menu opens only from a standard/small/large FAB, never from an extended FAB.
- It contains 2–6 closely related actions.
- Each item always has a clear icon and short label.
- Items hug content; do not force equal or oversized widths.
- The menu stays anchored to the same trailing corner as its FAB and mirrors in RTL.
- The source FAB transforms into Close while expanded.
- Opening the menu must not open a dialog, bottom sheet, or navigation destination.
- Selecting an item closes the menu and then performs exactly that item’s action.
- Back and outside dismissal close only the menu.
- Expansion/collapse uses one coherent enter/exit transition originating at the FAB.

For tunnel import, the menu contains the actual direct choices (for example QR scan and clipboard import). Do not show a second chooser after the user already chose an item.

## 4. Snackbar policy

Use the root `SnackbarHostState`; do not use Android Toast or a custom toast overlay for in-app feedback.

- Only one snackbar is visible at a time.
- Copy is short, concrete, and normally one line; two lines maximum on compact screens.
- It may have one text action, normally Undo or Retry.
- Do not add a close icon by default. Snackbars dismiss automatically unless persistence is required for accessibility/action.
- Do not add decorative status icons, inline links, rich formatting, or filled buttons.
- Place above bottom navigation/FAB without obscuring them.
- Success: brief confirmation. Recoverable failure: message plus Retry. Blocking decisions and destructive confirmation: dialog, not snackbar.

## 5. Navigation

- Bottom navigation contains 3–5 stable top-level destinations.
- Every destination always has an icon and a 1–2 word label.
- Exactly one destination is active.
- Use filled icon variants for active destinations and outlined variants for inactive ones where available.
- Destination positions never reorder or scroll.
- Tabs switch related views within one destination; they do not replace top-level navigation.
- At medium/expanded widths, adapt to the appropriate rail or multi-pane layout instead of stretching phone UI indefinitely.

## 6. Typography

Typography is defined once in `MaterialTheme.typography`. Google Sans may be used only through an approved, reliable font source with a bundled/system fallback so offline launch never breaks text rendering.

- Large/medium flexible app-bar titles use the appropriate headline style and collapse to the small-bar title style.
- Section headings use title styles; supporting copy uses body styles; metadata uses label styles.
- Button labels are sentence case, ideally 1–3 words, never wrapped or truncated.
- Navigation labels are 1–2 clear words.
- Do not simulate hierarchy with random font sizes or weights.
- Test 200% font scale; critical labels and controls must remain usable.

## 7. Color and elevation

- Use semantic roles: `surface`, `surfaceContainer*`, `primaryContainer`, `secondaryContainer`, `errorContainer`, and matching `on*` colors.
- Never hardcode a color inside a feature composable when a theme role describes its meaning.
- Use dynamic color only if brand identity and contrast remain correct; keep a complete light/dark fallback scheme.
- Use tonal separation before shadow. Elevation is reserved for true spatial layering or floating elements.
- Selected, focused, pressed, disabled, loading, error, and success states must be consistent across the app.
- State must have at least two cues where needed (for example indicator + icon weight, or color + text).

## 8. Shape and spacing

- Shapes come from shared theme/component tokens, not arbitrary per-screen radii.
- Expressive outer containers may be more rounded; nested elements use smaller compatible radii.
- Use a consistent spacing scale (4, 8, 12, 16, 24, 32 dp). Default compact-screen horizontal content margin is 16 dp; increase to 24 dp on larger windows.
- Keep internal padding proportional. Never inflate button width with excessive empty side padding.
- Rounded shapes do not justify turning every row into a pill.

## 9. Lists, cards, settings, and forms

Lists:

- Align primary text and leading visuals consistently so rows scan as a column.
- Supporting text is limited to 1–3 lines.
- A row may contain a trailing control or action, but the whole row’s behavior must remain unambiguous.

Cards:

- One card represents one coherent subject and its closely related actions.
- Do not force content into cards when spacing, a heading, a tonal group, or divider is clearer.
- Prefer filled/tonal cards for subtle grouping; reserve elevated cards for actual layer separation.

Settings:

- A switch changes a standalone binary setting immediately; it does not require Save.
- Opposing modes (such as All apps / Selected only / All except) use a connected button group, radio choice, or full-width selection rows—not switches.
- Selection controls must have full-row labels and explanations when labels alone are ambiguous.

Forms:

- Use either filled or outlined fields consistently within one form region.
- Labels remain visible when populated. Errors use supporting error text and semantic error roles.
- Keep field/actions visible above the IME and system gesture areas.

## 10. Motion

- Motion explains hierarchy and state change; it is not decoration.
- A collapsing app bar follows scroll continuously; title position/size must not jump after first composition.
- FAB-menu items use coordinated stagger/transform from the FAB corner.
- Screen transitions preserve spatial direction and avoid simultaneous unrelated animations.
- Respect reduced-motion settings and avoid long blocking transitions.
- State is the single source of truth. Never drive the same overlay from two booleans that can become true together.

## 11. Accessibility and content

- All icon-only controls have meaningful `contentDescription`; decorative icons use `null`.
- Do not communicate state by color alone.
- Maintain contrast, logical focus order, TalkBack semantics, and keyboard behavior.
- UI copy is direct and specific. Avoid technical implementation language in user messages.
- Destructive actions name the object and consequence; irreversible actions require confirmation.

## 12. Regression checklist

Before merging any screen redesign, verify:

- [ ] Large/medium app bar collapses smoothly and title does not jump.
- [ ] `nestedScroll` is connected to the same `scrollBehavior` passed to the app bar.
- [ ] FAB opens only its inline menu; no sheet/dialog opens simultaneously.
- [ ] FAB item selection triggers one action exactly once.
- [ ] Back closes the topmost temporary layer first.
- [ ] Snackbar replaces custom toast and does not cover navigation/FAB.
- [ ] No button text wraps or has wasteful side padding.
- [ ] 48 dp touch targets, font scaling, dark theme, RTL, and system insets pass.
- [ ] Loading, empty, offline, error, disabled, selected, and success states exist where applicable.
- [ ] Existing VPN, import, routing, account, and authentication logic is unchanged unless explicitly part of the task.

## 13. Compact VPN shell product behavior

Compact phones use the standard adaptive `NavigationSuiteScaffold` bottom navigation. Do not
replace it with a floating navigation capsule or attach contextual actions to the navigation bar.
The Connections Add action remains the screen FAB menu, and Apps routing keeps its full-width
bottom Save bar.

On compact phones, the large VPN connection control and complete Locations action row are the
first items in the same server `LazyColumn` and may scroll off screen. Once the large control has
left the viewport, one compact VPN power action appears in the collapsed flexible app bar so the
user can still connect or disconnect after choosing a server. This is an intentional compact-height
product exception recorded on 2026-09-01; it replaces the former pinned-control rule to restore
usable list height on short windows. The flexible Connections app bar remains in the `Scaffold` and
is driven only by the shared Material scroll behavior; never remove the app bar at a list-offset
threshold or mutate its content padding.

## Official sources

- Material 3 Foundations: https://m3.material.io/foundations
- Layout: https://m3.material.io/foundations/layout/layout-overview/overview
- Design tokens: https://m3.material.io/foundations/design-tokens/overview
- Interaction states: https://m3.material.io/foundations/interaction/states/overview
- App bars: https://m3.material.io/components/app-bars/guidelines
- FAB menu: https://m3.material.io/components/fab-menu/guidelines
- Snackbars: https://m3.material.io/components/snackbar/guidelines
- Navigation bar: https://m3.material.io/components/navigation-bar/guidelines
- Android Compose app bars: https://developer.android.com/develop/ui/compose/components/app-bars
