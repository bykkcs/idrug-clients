# Release 105 — 2.0.85-alpha.8

This release applies the Material 3 Support/Referrals FAB update from the supplied archive.

- Support uses a compact extended FAB; Referrals uses a secondary small FAB.
- FAB actions are hidden while account sheets are open and content reserves bottom clearance.
- Support sheet uses a compact top app bar, filter chips, denser ticket cards, and constrained message bubbles.
- Duplicate support message IDs are normalized before Compose list keys are created.
- Existing device-limit handling, support polling, and automatic failover behavior remain enabled.

Validation is performed locally with unit tests, lint, bundle validation, and production signing checks.
