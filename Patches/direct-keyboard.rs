// PNG self-control only: send bounded native keyboard edges without registering
// a persistent UniversalHID virtual keyboard. This leaves touch and paired app
// launching on their existing authenticated services.
fn direct_key_order(usage: u16, modifiers: u8) -> Result<Vec<u64>, PublicFailure> {
    // Printable US-ASCII, Backspace, and Command-A are all within this range.
    // Return, Escape, Tab, and system shortcuts are not part of the mobile editor.
    if !(0x04..=0x38).contains(&usage) || [0x28, 0x29, 0x2b].contains(&usage) {
        return Err(invalid_keyboard_transition());
    }
    // Permit Shift for printable characters and Command exclusively for A.
    const SHIFT: u8 = 1 << 1;
    const GUI: u8 = 1 << 3;
    if modifiers & !(SHIFT | GUI) != 0 || (modifiers & GUI != 0 && (usage != 0x04 || modifiers != GUI)) {
        return Err(invalid_keyboard_transition());
    }
    let mut order = Vec::new();
    for bit in 0..8 {
        if modifiers & (1 << bit) != 0 {
            order.push(0xe0 + bit as u64);
        }
    }
    order.push(u64::from(usage));
    Ok(order)
}

async fn release_direct_keys(
    indigo: &mut IndigoHidClient<Box<dyn idevice::ReadWrite>>,
    held: &mut Vec<u64>,
) -> Result<(), PublicFailure> {
    // Track ambiguous writes pessimistically; release key before modifiers.
    let mut first_error = None;
    for key in held.clone().into_iter().rev() {
        match indigo.send_keyboard(key, ButtonState::Up).await {
            Ok(()) => held.retain(|&k| k != key),
            Err(error) => {
                if first_error.is_none() {
                    first_error = Some(classify_hid_error(error, "keyboard_cleanup"));
                }
            }
        }
    }
    match first_error { Some(error) => Err(error), None => Ok(()) }
}

async fn handle_direct_keyboard(
    intent: KeyboardIntent,
    indigo: &mut IndigoHidClient<Box<dyn idevice::ReadWrite>>,
    held: &mut Vec<u64>,
) -> Result<(), PublicFailure> {
    match intent {
        KeyboardIntent::Tap { usage, modifiers } => {
            if !held.is_empty() { return Err(invalid_keyboard_transition()); }
            let order = direct_key_order(usage, modifiers)?;
            for key in order {
                held.push(key);
                if let Err(error) = indigo.send_keyboard(key, ButtonState::Down).await {
                    let _ = release_direct_keys(indigo, held).await;
                    return Err(classify_hid_error(error, "keyboard_input"));
                }
            }
            tokio::time::sleep(Duration::from_millis(26)).await;
            release_direct_keys(indigo, held).await
        }
        KeyboardIntent::CancelAll => release_direct_keys(indigo, held).await,
        _ => Err(invalid_keyboard_transition()),
    }
}

async fn bounded_direct_cleanup(
    indigo: &mut IndigoHidClient<Box<dyn idevice::ReadWrite>>,
    held: &mut Vec<u64>,
) -> Result<(), PublicFailure> {
    tokio::time::timeout(INPUT_CLEANUP_TIMEOUT, release_direct_keys(indigo, held))
        .await
        .map_err(|_| PublicFailure::new("keyboard_cleanup_timeout", "keyboard_cleanup", true,
            "Releasing held keyboard input timed out."))?
}

#[cfg(test)]
mod direct_keyboard_tests {
    use super::*;
    #[test]
    fn bounded_editor_key_order() {
        assert_eq!(direct_key_order(0x04, 0).unwrap(), vec![0x04]);
        assert_eq!(direct_key_order(0x04, 2).unwrap(), vec![0xe1, 0x04]);
        assert_eq!(direct_key_order(0x04, 8).unwrap(), vec![0xe3, 0x04]);
        assert_eq!(direct_key_order(0x2a, 0).unwrap(), vec![0x2a]);
        for (usage, modifiers) in [(0x28,0), (0x29,0), (0x2b,0), (0x04,1), (0x05,8), (0x04,10), (0xff,0)] {
            assert!(direct_key_order(usage,modifiers).is_err());
        }
    }
}
