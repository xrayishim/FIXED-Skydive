# Changelog

## 0.30.2 (experimental WireGuard, manual message review)

- Allow ordinary unsent message drafts and locating an exact message for deletion when explicitly requested.
- Hand back control before the final send or delete action; stop the live session and discard all input in a handoff batch.
- Keep server safety blocks and confirmation requests terminal. No automatic final send or delete.
- Keep the 40-app direct-launch catalog, WireGuard, pairing and account code unchanged.

## 0.30.1 (experimental WireGuard, direct-launch expansion)

- Expanded the original fixed app catalog from 3 to 40 targets and instructed the assistant to attempt direct launch first.
- Kept legacy hotkeys, confirmation, paired-session, freshness, and fallback protections.
- Added a Settings catalog, deterministic Swift/Rust generation and expanded launch tests.
- No changes to WireGuard, pairing, the existing sign-in flow, or network endpoints.
- Catalog identifiers and behavior on a physical iPhone still need validation.

## 0.1.0-alpha.2

- Optional `CellUseTunnel` SwiftPM product with an embedded packet-tunnel provider
  and host connection controller.
- App-extension template, signing entitlements and standalone iOS host example
  for developers bundling the connection inside their own apps.
- IPv4 route validation, packet checksum/payload tests and unsigned iOS
  app/extension build checks.

## 0.1.0-alpha.1

Initial developer preview, derived from Phone Probe build 20.

- Root `CellUse` Swift package: observation/action protocol, ordered runner,
  bounded input delivery, replay/freshness checks and redacted diagnostics.
- Separate `CellUseRuntime` Apple adapter with native session ownership checks,
  cancellation, screenshots and tap/swipe/US-ASCII input.
- Reference iOS app branded cell-use (build 21), including local VPN routing,
  pairing, ordinary/continued background work and scripted experiments.
- Pinned, checksum-verified DeviceHub/idevice transport patches and build scripts.
- Apache-2.0 original source, retained upstream notices, setup and integration docs.
