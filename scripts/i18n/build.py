#!/usr/bin/env python3
"""Generate or verify the bundled strings using the ordered English keys."""
import argparse
import json
from pathlib import Path
import re
import sys

HERE = Path(__file__).resolve().parent
OUT = HERE.parents[1] / "App" / "Resources"
FORMAT = re.compile(r"%(?:\d+\$)?(?:lld|@|d)|%%|%")


def load(name):
    return json.loads((HERE / f"{name}.json").read_text(encoding="utf-8"))


def strings(rows):
    def escape(text):
        return text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")

    return "".join(f'"{escape(k)}" = "{escape(v)}";\n' for k, v in rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="report stale files without writing")
    args = parser.parse_args()
    keys = load("keys")
    info = load("infoplist")
    if not keys or any(not isinstance(k, str) or not k.strip() for k in keys):
        sys.exit("Expected nonempty English strings")
    if len(set(keys)) != len(keys):
        sys.exit("Duplicate English keys")
    if "en" not in info:
        sys.exit("Missing English Info.plist strings")

    files = {}
    errors = []
    for lang, labels in info.items():
        values = keys if lang == "en" else load(lang)
        if len(values) != len(keys):
            errors.append(f"{lang}: {len(values)} entries for {len(keys)} keys")
            continue
        if len(labels) != 2 or any(not isinstance(v, str) or not v.strip() for v in labels):
            errors.append(f"{lang}: missing app name or network description")
            continue
        for i, (key, value) in enumerate(zip(keys, values)):
            if not isinstance(value, str) or not value.strip():
                errors.append(f"{lang}[{i}] missing translation for {key!r}")
            elif FORMAT.findall(key) != FORMAT.findall(value) or "%" in FORMAT.findall(key):
                errors.append(f"{lang}[{i}] format mismatch: {key!r} -> {value!r}")
            elif key.count("**") != value.count("**"):
                errors.append(f"{lang}[{i}] bold mismatch: {key!r} -> {value!r}")
        if errors:
            continue
        directory = OUT / f"{lang}.lproj"
        files[directory / "Localizable.strings"] = strings(zip(keys, values))
        name, network = labels
        files[directory / "InfoPlist.strings"] = strings([
            ("CFBundleDisplayName", name),
            ("CFBundleName", name),
            ("NSLocalNetworkUsageDescription", network),
        ])
    if errors:
        sys.exit("\n".join(errors))

    for path, content in files.items():
        if path.is_file() and path.read_bytes() == content.encode("utf-8"):
            continue
        if args.check:
            errors.append(f"Regenerate {path} with scripts/i18n/build.py")
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content, encoding="utf-8")
    if errors:
        sys.exit("\n".join(errors))
    print(f"{'Verified' if args.check else 'Generated'} {len(info)} languages x {len(keys)} strings")


if __name__ == "__main__":
    main()
