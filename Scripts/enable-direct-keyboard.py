"""Patch only the verified, disposable PNG self-control transport build tree."""
from pathlib import Path

root = Path(__file__).resolve().parents[1]
src = Path("Rust/DeviceHubFFI/src")
protocol = src / "protocol.rs"
text = protocol.read_text()
start = text.index("async fn run_png_input_probe(")
end = text.index("fn png_input_command_allowed(", start)
body = text[start:end]

def replace(before, after):
    global body
    if body.count(before) != 1:
        raise SystemExit("Unexpected PNG input loop while enabling direct keyboard: " + before[:80])
    body = body.replace(before, after)

replace("""    let keyboard_service_id = stage(INPUT_TIMEOUT, input_service_connection_failed(),
        universal_hid.create_keyboard_service(&KeyboardServiceConfiguration::default())).await?;
    tokio::time::sleep(Duration::from_millis(300)).await;""",
        """    // The iPhone must retain its own software keyboard. Do not register a
    // virtual hardware keyboard for PNG self-control.
    let mut direct_keys = Vec::<u64>::new();""")
replace("""                    if let Err(failure) = handle_control_command(command, None, 0,
                        &mut universal_hid, keyboard_service_id, &mut indigo_hid,
                        &mut orientation, &mut cleanup).await {
                        break 'probe Err(failure);
                    }""",
        """                    let outcome = match command {
                        ControlCommand::Keyboard(intent) => {
                            handle_direct_keyboard(intent, &mut indigo_hid, &mut direct_keys).await
                        }
                        ControlCommand::ReleaseAllInput => {
                            let keys = bounded_direct_cleanup(&mut indigo_hid, &mut direct_keys).await;
                            // No virtual keyboard exists on this path. The ordinary
                            // cleanup state only tracks touch and hardware buttons.
                            let other = release_all_inputs_bounded(&mut cleanup, &mut universal_hid,
                                0, &mut indigo_hid).await;
                            keys.and(other)
                        }
                        other => handle_control_command(other, None, 0,
                            &mut universal_hid, 0, &mut indigo_hid,
                            &mut orientation, &mut cleanup).await,
                    };
                    if let Err(failure) = outcome { break 'probe Err(failure); }""")
replace("""    cleanup_inputs(&mut cleanup, &mut universal_hid, keyboard_service_id, &mut indigo_hid).await;""",
        """    let keyboard_cleanup = bounded_direct_cleanup(&mut indigo_hid, &mut direct_keys).await;
    cleanup_inputs(&mut cleanup, &mut universal_hid, 0, &mut indigo_hid).await;
    if result.is_ok() { keyboard_cleanup?; }""")
assert "create_keyboard_service" not in body and "keyboard_service_id" not in body
(src / "direct_keyboard.rs").write_bytes((root / "Patches/direct-keyboard.rs").read_bytes())
protocol.write_text(text[:start] + body + text[end:] + '\ninclude!("direct_keyboard.rs");\n')
