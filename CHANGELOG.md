## 0.30.16 (build 93)
- End supported voice commands even with sustained media audio. Expose recognition and action status without storing transcripts.
- Detect TikTok heart and search icons locally and recheck before tapping. Support “search for cats on TikTok”.
- Add a Messages-only draft flow for exact visible names and single-line drafts. Require a fresh spoken yes within 12 seconds and recheck name, draft and arrow. No automatic retries.

## 0.30.15 (build 92)
- Add local PC voice control over the existing paired connection, including named clicks, scroll, web search and screen questions. Use the matching companion for browser commands.
- Accept up to four steps separated by “then” and queue one follow-up. Cancel and stop clear pending work.
- Prefer the routed private network adapter. Preserve existing cloud modes and pairing versions.

## 0.30.14 (build 91)
- Recover a quiet, stable recognized command if background recognition fails to finalize; show progress and errors for direct commands.
- Wait for a fresh screen before delivering input. Expand search-field recognition and skip AI for clear search steps.
- Support an explicit single-video like request using visual verification; no bulk actions.

# Changelog

## 0.30.13 (experimental Local AI, based on build 88)
- Use the built-in Apple Intelligence system model, local speech recognition, local Vision OCR and the existing paired iPhone controls. No paid AI, third-party endpoint or API key.
- DeskDive-inspired bounded observe/plan/validate/act loop for supervised searches and result navigation; retain short session context, and answer visible-screen questions without taking actions.
- Exact basic commands bypass model inference; optional wake phrase, quicker endpoint, prewarm, and no continuous AI screen analysis. Search text is sent to the chosen website or app; model processing stays local.
- Stop voice session or cancel a task by voice; no overlapping tasks, automated send/delete, credential entry, payments, or arbitrary keyboard shortcuts. Questions including puzzles produce text answers, not automatic puzzle completion.
- Keep build 88's ChatGPT, PC, pairing and WireGuard connection wiring intact. On-device performance and background execution require a physical iPhone test.

## 0.30.11 (on-device Free voice mode)
- Separate local English speech recognition and exact command routing; no OpenAI login, paid model, API key or cloud fallback.
- Supports the existing direct-launch catalog, home, scrolling/video paging, screenshots, device levels and bounded focused text edits.
- Say “Skydive” before each command. No general AI reasoning, automatic message sending, or free Windows control.
- Existing ChatGPT phone and Windows modes remain unchanged.

## 0.30.10 (remember Windows PC)

- Optional 12-hour local reconnect window, explicitly enabled on the visible Windows companion; QR secret is rotated on first successful connection.
- Save only the rotated credential and pinned local address in the iPhone device-only Keychain. Start a new voice session without rescanning; each session still requires consent, a fresh lease, unlocked desktop, and a 30-minute maximum.
- Phone Stop ends sharing, while Windows Stop/close revokes all access. No remote wake, lock-screen control, background service, durable PC credential, or public internet access. The original single-use QR workflow remains available.
- Physical-device validation pending.

## 0.30.9 (direct phone brightness and volume)

- Build 86 fixes Swift return-type inference in the relative volume command parser.

- Add explicit spoken brightness and media-volume commands for relative adjustments and percentage targets.
- Brightness uses UIKit; volume uses the paired session's atomic volume-button taps and reads back the system output level. Volume percentages are approximate, and a failed or unchanged readback stops the sequence rather than guessing.
- No Control Center navigation, virtual keyboard, additional permissions, new endpoints, or session restart. Retain the screenshot fix and existing PC behavior. Physical-device validation pending.

## 0.30.8 (mobile voice screenshots)

- Say “take a screenshot” in phone control to save the current full-resolution captured frame as a PNG in Photos.
- Grant add-only Photos access once in Skydive Settings. No permission prompts, keyboard events, navigation, or session restart are initiated by the screenshot action.
- Preserve existing sharing, frame-freshness, safety and confirmation fences. Report the save result locally; do not retry automatically. No new upload endpoint or PC control changes. Device validation pending.

## 0.30.7 (Windows floating status pill)

- Redesign the Windows companion with a blue-and-white setup panel and a draggable navy status pill that collapses automatically when paired; expand without restarting, view time remaining and stop from either size.
- Keep both old and new overlay bounds masked while moving or resizing, and invalidate pre-move input frames.
- Fix Swift Observation macro compile errors in the desktop voice session by declaring its tracked properties separately.

## 0.30.6 (experimental Windows PC control)

- Add a separate Windows PC voice session and QR pairing UI. Existing iPhone control is unchanged.
- Companion uses local HTTPS, a pinned ephemeral certificate, short-lived pairing authorization, single-use frames, and explicit local arming and stopping.
- Build a Windows companion executable alongside the iOS IPA. Windows primary display and foreground iPhone sessions only; real device validation pending.

## 0.30.5 (experimental full-screen video scrolling)

- Reserve a one-page video scroll (dy ±24): long 72% center-left linear flick, nominal 240 ms, prompt release.
- Voice instructions distinguish TikTok/Reels/Shorts from comments and ordinary lists; list scroll mappings stay unchanged.
- Keep the fresh-screen fence after a page swipe but omit still-pixel list settling, since video keeps playing. No automatic repeats.
- Preserve message confirmation preferences, keyboard lifecycle, pairing, and all action gates. Physical-device swipe behavior remains to be tested.

## 0.30.4 (experimental voice message confirmation)

- Settings → Confirm message actions (on by default): ask one spoken yes/no before an explicit ordinary message send or exact single-message deletion. Off skips the extra local prompt.
- Ordinary prompts stay in the active voice session. A draft-only request never authorizes sending.
- Mandatory provider confirmations receive a failure, not approval; an isolated manual review hold preserves the voice peer where the service allows. No action in a confirmation batch is executed. Resume control requires a foreground user tap and a fresh screen/new request; held or stale commands are rejected.
- Provider safety blocks and external session termination still apply. No new endpoints, credentials, or input shortcuts.

## 0.30.3 (experimental mobile text editing)

- Focused text: select-all and bounded backspace, replacing a selection directly instead of repeated screen taps.
- PNG self-control avoids registering a persistent virtual hardware keyboard. Native Indigo key down/up pairs are tracked and released; physical iOS behavior still requires device testing.
- Faster bounded ASCII key delivery and a fresh-screen fence after edits.
- Message send/delete remain explicit manual review actions. Stop for provider confirmations; never claim a message was sent.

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
