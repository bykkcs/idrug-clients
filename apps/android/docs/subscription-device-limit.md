# Subscription device-limit enforcement

## Scope

An explicit `DEVICE_LIMIT_EXCEEDED` response blocks the affected saved subscription on this
installation. A full device count alone does not block a device that already has a slot.
Payloads, UUIDs, selection, subscription URL and reserve priorities remain saved. Other
subscriptions and manual configurations are unaffected.

The block is persisted in subscription metadata. Network failures do not clear it. Blocked
subscriptions are fetched without cache validators and require a valid nonempty full response
to regain access; an unexpected 304 is rejected. Existing device-removal recovery requests a
fresh subscription and therefore restores access only when the server authorizes it.

Controller checks cover manual and tile starts, plus automatic failover. Service command
acceptance rechecks the configuration ID. A running subscription is stopped after a limit
rejection. Failover skips blocked groups. Latency tests exclude blocked configurations and
running tests are cancelled upon rejection. Fetch commits are serialized to avoid overlapping
account/manual/worker responses overwriting each other's access state.

This is client enforcement of a server decision, not a substitute for server-side revocation.
The app learns of a new rejection when it requests the subscription.

## UI ownership and changes

- Navigation and root snackbar remain in HomeActivity; HomeViewModel owns screen state.
- ConnectionScreen's existing LazyColumn and flexible app bar are unchanged.
- Existing FAB, subscription management menu and dialogs retain their roles.
- Location selection/variant/test callbacks are disabled for blocked cards. Refresh and device
  management remain available. VPN disconnect remains available for a connected session.
- Material surface/content roles provide the disabled appearance. A lock, localized label and
  state description communicate the reason without relying on color alone.
- The failover picker retains configured entries with the limit label; blocked entries cannot
  be newly selected, but can be removed from the reserve list.

## Validation

Unit regressions cover retained variants, unrelated groups, persisted/legacy metadata and
availability after a fresh authorized response. Device validation still needs a real limit
rejection, app restart, tile start, active-session rejection and slot-release recovery.
