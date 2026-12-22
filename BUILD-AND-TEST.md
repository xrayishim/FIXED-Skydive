# Full-screen video scrolling — experimental build 81

This is a modified copy of the WireGuard experimental source at
commit `1f26b54e2a99138ddcc600ef74f231076ba1f708`.
Original attribution and component licenses remain included.
See [CHANGELOG.md](CHANGELOG.md) for the changes.

## What changed

- New in 0.30.5: full-screen video scroll uses a dedicated 72% quick-release swipe (dy -24/24), rather than a tiny list scroll. It waits for fresh post-lift frames without waiting for a playing video to become still. Regular comments and list scrolling retain their old behavior.

- New in 0.30.4: optional voice yes/no confirmation under Settings → Confirm message actions. The ordinary prompt does not stop or pause the call. Disabling it skips only this extra prompt; provider and iOS confirmations remain independent.
- A mandatory provider confirmation is rejected and remote input is held without deliberately closing the voice peer. Finish manually if appropriate, then return to Skydive and tap Resume control. Screen and microphone remain shared until paused or stopped. The provider can independently close the session; safety blocks remain terminal.
- Message review markers now hold remote input rather than stopping the peer. Queued input is rejected; a fresh screen and new instruction are required after resume.

- New in 0.30.3: select all in a focused editable field, directly replace the selection, or erase a bounded suffix without screen taps.
- The PNG transport sends balanced native Indigo keyboard events without opening a persistent virtual keyboard service. This is intended to preserve the software keyboard; not verified on an iPhone.
- In 0.30.3 the final send/delete review was manual. See the 0.30.4 changes above.

- The ordered handoff marker cannot authorize sending or deletion. No input in a confirmation batch is executed; the new local hold replaces the old terminal handoff.
- The service may still decline or stop these requests. Test only with your own accounts and a harmless test draft/message. Do not assume a draft or target is correct without checking.

- 40 fixed app targets instead of the original three. Settings → Supported apps lists them.
- The assistant is instructed to use the exact direct-launch command first for a spoken request matching a catalog app.
- Existing foreground validation, session ownership, timeouts, alarm opt-in, and fallback navigation are retained.
- No new network endpoints or access to installed-app inventories. The existing live session gets the static app-name/token catalog in its instructions.
- The original external WireGuard pairing, credentials, local relay and signing mechanisms are unchanged.
- Not an installed-app scan: the catalog is a build-time list. Identifiers are best-effort and not all have been confirmed on iOS 27. Region-specific builds or apps iOS refuses to launch may use visual navigation instead.

## Build from Windows with GitHub Actions

1. Extract this source ZIP on your PC. Keep every file and folder, including .github.
2. Create an empty GitHub repository you control. For personal testing you can keep it private. If you distribute a build, keep the corresponding modified source and retained license notices available. Do not include a pairing file, WireGuard profile, Apple ID details, signing credentials, or ChatGPT credentials.
3. In GitHub Desktop, add the extracted source folder as a local repository (create a Git repository there if prompted). Commit the complete source to the main branch and publish it to your repository. Alternatively, if you already have Git on Windows, initialize and commit the extracted folder, add your empty repository as the remote, and push main.
4. In that repository, open **Actions → Validate cell-use → Run workflow**. Select main. The existing Xcode 27 iOS build is intentionally manual; check runner availability and included minutes before running it.
5. Wait for the workflow, inspect any errors, and download the **unsigned-cell-use-demo** artifact from the run. The artifact is a ZIP containing the unsigned IPA.
6. Extract the artifact and use your existing iLoader or SideStore setup to sign and install the IPA. Keep your current working Skydive app and pairing files until you have a successful build. Installation under a different bundle ID or team can require signing in and pairing again. Updating an existing app can replace it; do not uninstall the working copy as a first step.
7. Test on your own unlocked iPhone with Developer Mode and the correct WireGuard profile. Start a new session after enabling direct launch. If developer services are missing, prepare the developer image using your previous PC procedure.

## Device test checklist

- Turn on Open apps directly, start a fresh session, and say “Open Spotify.”
- Say “Open Instagram”, “Open Snapchat”, “Open TikTok”, “Open YouTube”, and “Open Discord” (for apps actually installed).
- In Usage & history, look for a Launch entry with a paired-launch acknowledgment. Confirm the destination really opened; the acknowledgment alone is not proof.
- Try a non-catalog or uninstalled app. Verify fallback never opens an unrelated app.
- Disable Open apps directly and start a fresh session. The existing visual route should work.
- Test a switch between two installed catalog apps and a request containing additional in-app steps.
- If launch or phone-check fails, stop the session and record the diagnostics, without sharing credentials or pairing files.

## Mobile keyboard test checklist

- Type a harmless long draft in Notes; ask to replace the whole draft with new text. Check selection and exact result.
- Ask to erase five characters. Check only the intended suffix was removed.
- Manually type in Notes while the session is running and after stopping. Check the on-screen keyboard is available.
- Test upper/lowercase, numbers and punctuation. Stop if text is missing or incorrect. Never replay uncertain edits.
- If the software keyboard was already hidden by a previous build, stop it and restart the iPhone before testing the new version.
- Real-device text transport can vary with iOS version; keep the previous working IPA for rollback.

## Message confirmation test checklist

- With Confirm message actions on, start a fresh session, ask to send one harmless message to a consenting contact, and check that the question appears without ending the session. Say no; check nothing sends. Repeat with a new request and say yes; verify the exact recipient and sent content if the provider permits.
- With Confirm message actions off, start a fresh session, make an unambiguous send request, and check that no extra Skydive prompt appears. Draft-only requests must stay unsent with either setting.
- Test ambiguous recipients, changed drafts, cancellation and exact single-message deletion.
- A mandatory provider confirmation must never produce an approval receipt. Verify no tap in the same batch runs, remote control is held, and the voice connection remains active if the provider permits. Finish manually only if appropriate, return to Skydive and tap Resume control; issue a new unrelated instruction. Do not retry a blocked action.
- Provider safety blocks and independent service termination remain terminal.
- The parser tests cover local prompt selection, provider-batch detection and the stale-input fence; the spoken interaction and service behavior still require testing on an iPhone.

## Video feed test checklist

- Start a fresh session in TikTok's full-screen video feed. Say “next video” once. Verify that precisely one video advances.
- Say “previous video”; verify the reverse gesture.
- Repeat on Instagram Reels and YouTube Shorts. Check continuous video playback does not trigger an unnecessary screen-settling wait.
- Open comments and an ordinary Instagram list/timeline. Verify normal scrolls still use fine/normal/large controlled gestures.
- Test cancellation or loss of the input service mid-gesture; no duplicate or uncertain swipe should be replayed.
- Unit tests cover flick endpoints, prompt release, input validation and the fresh-screen fence. Real device behavior requires testing.

## Developer notes

The catalog is in Config/quick-launch-apps.json. To add a verified identifier,
append a unique positive numeric ID, lower-case key, human-readable name, and
bundle string. Keep original IDs 1–3 and reserved alarm semantics unchanged.
Run:

    python3 Scripts/generate-quick-launch.py
    python3 Scripts/generate-quick-launch.py --check

The generator updates the Swift and Rust allowlists together. The reserved
command cannot supply an arbitrary bundle identifier, URL, arguments or shortcut.
Keep the generated changes in source control.

Local checks in the editing environment: generator consistency, upstream
bootstrap tests, shell syntax and plist parsing. Swift/Rust compilation,
macOS workflow execution and physical-device checks were not performed here.
The updated workflow includes the Swift parser and simulated Rust worker tests.
