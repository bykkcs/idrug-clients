# iDrug Connections agent rules

Before any Compose UI change, read `MATERIAL3_EXPRESSIVE_REQUIREMENTS.md` and
`MATERIAL3_DESIGN_CONTRACT.md` in full.

Mandatory rules:

- Preserve working behavior during visual redesigns.
- Main destination titles use a flexible/collapsing Material 3 app bar connected to the actual
  scrollable content through nested scroll.
- Do not manually force the top app bar title text style; the component owns expanded/collapsed
  typography and placement.
- The Connections `+` opens only the Material 3 FAB menu. QR and clipboard items execute directly;
  they do not also open a bottom sheet.
- Use the root `SnackbarHostState` for in-app feedback. Do not add Android Toasts or hidden local
  snackbar hosts.
- Preserve predictive back throughout the app: editor to Connections, Settings to Account,
  Account/Routes to Connections, then let the root Connections destination return to the system.
- Profile identity uses the large avatar hero at the top; Sign out stays in that visible hero and
  must not be moved back below the long account content.
- Compact Connections layouts use the adaptive location tile grid so the primary iDrug locations
  remain visible without turning each server into a full-width settings row.
- Do not introduce a behavioral change unless the user explicitly requested it.
- Inspect the existing diff and state ownership before editing. Preserve unrelated user changes.
- Compile and test the exact release variant after UI changes whenever the build environment allows.
