#!/usr/bin/env python3
"""Generate the matching Swift and Rust local app allowlists from one catalog.

Only use verified bundle identifiers; no remote-supplied identifiers, URLs,
arguments, or app enumeration are permitted by this implementation.
"""
import argparse
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SWIFT = ROOT / "Examples/CellUseDemo/GlideCommands.swift"
RUST = ROOT / "Patches/quick-launch.rs"
CATALOG = ROOT / "Config/quick-launch-apps.json"

def load_catalog():
    entries = json.loads(CATALOG.read_text())
    assert 3 <= len(entries) <= 100
    for entry in entries:
        assert set(entry) == {"id", "key", "name", "bundle"}
        assert type(entry["id"]) is int and 1 <= entry["id"] <= 65535
        assert re.fullmatch(r"[a-z][a-z0-9]{0,39}", entry["key"])
        assert entry["key"] != "routine" and not re.fullmatch(r"f[0-9]+", entry["key"])
        assert re.fullmatch(r"[A-Za-z0-9 /&+.-]{1,80}", entry["name"])
        assert re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", entry["bundle"])
    for field in ("id", "key", "name", "bundle"):
        assert len({str(e[field]).lower() for e in entries}) == len(entries), field
    assert [(e["id"],e["key"],e["bundle"]) for e in entries[:3]] == [
        (1,"clock","com.apple.mobiletimer"), (2,"spotify","com.spotify.client"), (3,"maps","com.apple.Maps")]
    return entries

def generated():
    entries = load_catalog()
    # Keep the three old shortcuts and alarm routine compatible. New apps use
    # exact reserved text tokens only, never arbitrary function-key presses.
    cases = ["    case clock = \"f1\", spotify = \"f2\", maps = \"f3\", routine = \"f4\""]
    cases += ["    case " + e["key"] + " = " + json.dumps(e["key"]) for e in entries[3:]]
    swift = "\n".join(cases) + "\n\n    var pairedTarget: UInt32? {\n        switch self {\n"
    swift += "".join(f'        case .{e["key"]}: {e["id"]}\n' for e in entries)
    swift += "        case .routine: nil\n        }\n    }\n\n"
    swift += "    var launchToken: String? {\n        switch self {\n"
    swift += "".join(f'        case .{e["key"]}: "[[skydive:{e["key"]}]]"\n' for e in entries)
    swift += "        case .routine: nil\n        }\n    }\n\n"
    swift += "    var displayName: String {\n        switch self {\n"
    swift += "".join(f'        case .{e["key"]}: {json.dumps(e["name"])}\n' for e in entries)
    swift += '        case .routine: "Alarm shortcut"\n        }\n    }\n'
    rust = "".join(f'            {e["id"]} => {json.dumps(e["bundle"])},\n' for e in entries)
    return swift, rust

def replace_block(path, start, end, value):
    text = path.read_text()
    assert text.count(start) == text.count(end) == 1, path
    before, rest = text.split(start)
    _, after = rest.split(end)
    return before + start + "\n" + value + end + after

def main():
    p = argparse.ArgumentParser()
    p.add_argument("--check", action="store_true")
    args = p.parse_args()
    swift, rust = generated()
    outputs = [
        (SWIFT, replace_block(SWIFT, "    // BEGIN GENERATED APP CATALOG", "    // END GENERATED APP CATALOG", swift)),
        (RUST, replace_block(RUST, "            // BEGIN GENERATED APP CATALOG", "            // END GENERATED APP CATALOG", rust)),
    ]
    for path, value in outputs:
        if args.check:
            assert path.read_text() == value, f"Run generator: {path}"
        else:
            path.write_text(value)
    print(f"Catalog checked: {len(load_catalog())} launch targets; legacy IDs preserved.")

if __name__ == "__main__":
    main()
