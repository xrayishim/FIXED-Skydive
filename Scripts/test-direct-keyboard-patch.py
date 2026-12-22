"""Verify the direct-keyboard source patch against the pinned PNG loop fixture."""
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "Rust/DeviceHubFFI/src"
    path.mkdir(parents=True)
    protocol = path / "protocol.rs"
    protocol.write_text((root / "Patches/png-input-loop.rs").read_text())
    subprocess.run([sys.executable, str(root / "Scripts/enable-direct-keyboard.py")],
                   check=True, cwd=directory)
    patched = protocol.read_text()
    assert "create_keyboard_service" not in patched
    assert "handle_direct_keyboard(intent, &mut indigo_hid, &mut direct_keys)" in patched
    assert "bounded_direct_cleanup(&mut indigo_hid, &mut direct_keys)" in patched
    assert 'include!("direct_keyboard.rs");' in patched
    assert (path / "direct_keyboard.rs").read_bytes() == (root / "Patches/direct-keyboard.rs").read_bytes()
print("Direct keyboard patch fixture passed.")
