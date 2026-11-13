# Account device management design record

## Ownership

- `HomeActivity` owns the application shell, primary navigation, and the single root
  `SnackbarHostState`.
- `HomeViewModel` owns account summary, device-list, removal-progress, and trusted
  subscription-action state. Composables never call the repository directly.
- `AccountScreen` keeps the signed-in account content in `LoggedInAccount`'s
  `LazyColumn`, so the screen remains scrollable on compact and large-text layouts.
- The existing flexible app bar, large shaped avatar hero, and visible sign-out action
  remain part of the account experience.
- Device removal is confirmed with a Material 3 `AlertDialog`. The dialog says that the
  action frees a subscription slot and does not promise that an already downloaded tunnel
  is immediately revoked.

## Data and trust boundaries

- Account summary is loaded from `GET /api/v1/me`.
- Devices are loaded from `GET /api/v1/me/devices`; removal uses
  `DELETE /api/v1/me/devices/{opaque-id}`.
- Initial account loading reads the backend's local device registry. Only the explicit
  refresh control adds `?refresh=1`, which asks the backend to reconcile panel state.
- Device IDs are opaque routing values. The UI passes them back to the API but never
  renders them as an HWID or copies them into user-facing text.
- Subscription problem metadata may select one of the known device-action states, but
  `manage_url` is never opened. The only external management CTA is the application
  constant `https://idrug.pw/account/devices`.
- Device API errors and mutation results are emitted as `HomeEvent.Message` and rendered
  by the root Snackbar. Device management does not create a local Snackbar or use Toast.
- `onDeleteDevice` invokes the real repository operation. A `204` response removes the
  card optimistically; a `removing` response keeps the card with an explicit synchronizing
  state until refresh confirms completion.
- Active and synchronizing devices can be unlinked. A device already marked `removing`
  cannot start a duplicate operation.

## Interaction and accessibility

- All refresh, unlink, dialog, and CTA actions have at least a 48 dp touch target.
- Buttons and state icons have meaningful semantics; state is always expressed in text and
  is never communicated by color alone.
- Cards use Material 3 semantic container/content color pairs and flexible text without
  fixed text heights. The design targets WCAG contrast through theme-owned color roles.
