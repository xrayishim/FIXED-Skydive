# Mobile text editing — experimental build 79

This is a modified copy of the WireGuard experimental source at
commit `1f26b54e2a99138ddcc600ef74f231076ba1f708`.
Original attribution and component licenses remain included.
See [CHANGELOG.md](CHANGELOG.md) for the changes.

## What changed

- New in 0.30.3: select all in a focused editable field, directly replace the selection, or erase a bounded suffix without screen taps.
- The PNG transport sends balanced native Indigo keyboard events without opening a persistent virtual keyboard service. This is intended to preserve the software keyboard; not verified on an iPhone.
- The manual final send/delete review and existing provider confirmation handling remain in place.

- New in 0.30.2: draft an ordinary personal message or locate one exact message for deletion. The assistant must stop and hand back control before the final send/delete. You finish manually.
- The handoff marker goes through the ordered control stream and terminates the session without executing any input in the same command batch. It never acknowledges a service confirmation.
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

## Message review test checklist

- Start a new session and ask “Draft a message to [a consenting contact] saying test.” Verify the correct recipient and exact unsent text; nothing should be sent by Skydive.
- Ask to find one specific disposable test message for deletion. Verify that the intended conversation and message are visible and that nothing has been deleted.
- Check that the session ends before a final action and the Dynamic Island shows that review is needed. Tap the final control manually only if correct.
- Try ambiguous recipients and messages. The assistant should ask you to clarify instead of guessing.
- Check that an actual provider confirmation or safety block still terminates the session, and that a new session is required to continue.
- The tests in Scripts/test-live.sh cover marker parsing and ordered dispatch. A successful build is not proof of model behavior on a real device.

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
