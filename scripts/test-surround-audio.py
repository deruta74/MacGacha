#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
"""Run the native surround regression harness without Wine or audio devices."""
from pathlib import Path
import argparse
import re
import subprocess
import sys
import tempfile


def extract_headers(patch, names, scratch):
    for name in names:
        pattern = (r"^--- /dev/null\n\+\+\+ b/dlls/winecoreaudio\.drv/"
                   + re.escape(name) + r"\n@@ -0,0 \+1,(\d+) @@\n")
        matches = list(re.finditer(pattern, patch, re.MULTILINE))
        if len(matches) != 1:
            raise ValueError(f"Expected one new-file hunk for {name}")
        match = matches[0]
        body = patch[match.end():].split("\n--- ", 1)[0].splitlines(keepends=True)
        if len(body) != int(match.group(1)) or any(not line.startswith("+") for line in body):
            raise ValueError(f"Invalid added-header hunk for {name}")
        (scratch / name).write_text("".join(line[1:] for line in body) + ("" if body[-1].endswith("\n") else "\n"))


def run_harness(inputs, patch, source, headers, sanitize):
    with tempfile.TemporaryDirectory(prefix="macgacha-surround-tests-") as temporary:
        scratch = Path(temporary)
        extract_headers(patch, headers, scratch)
        binary = scratch / "test-spatial"
        subprocess.run([
            "/usr/bin/clang", "-arch", "arm64", "-Werror", "-Wall", "-Wextra",
            "-Wno-unused-parameter", "-Wno-multichar", f"-I{scratch}",
            *(["-fsanitize=address,undefined", "-fno-sanitize-recover=all"] if sanitize else []),
            str(inputs / source), "-o", str(binary),
        ], check=True, timeout=60)
        subprocess.run([str(binary)], check=True, timeout=60)


def main():
    repository = Path(__file__).resolve().parent.parent
    inputs = repository / "compat/surround-audio"
    parser = argparse.ArgumentParser(description=__doc__)
    versions = parser.add_mutually_exclusive_group()
    versions.add_argument('--wine-1122', action='store_true')
    versions.add_argument('--wine-1122-rev2', action='store_true')
    versions.add_argument('--wine-1122-rev3', action='store_true')
    parser.add_argument('--sanitize', action='store_true', help="Run with ASan and UBSan")
    args = parser.parse_args()
    patch_dir = inputs
    source = "test-spatial.c"
    headers = ["macgacha-surround.h", "macgacha-spatial.h"]
    if args.wine_1122 or args.wine_1122_rev2 or args.wine_1122_rev3:
        revision = "-rev3" if args.wine_1122_rev3 else "-rev2" if args.wine_1122_rev2 else ""
        build = (repository / f"scripts/build-surround-audio-1122{revision}.sh").read_text()
        if 'compat/wine/source-runtime-11.22.lock.json' in build or '"$repo_root/compat/wine"' in build:
            raise ValueError("Surround 11.22 must not read the live Wine inputs")
        subprocess.run([sys.executable, "-I", str(repository / f"scripts/check-surround-audio-1122{revision}.py"),
                        "--check-inputs"], check=True, timeout=60)
        patch_dir = inputs / f"wine-11.22{revision}"
        if args.wine_1122_rev2 or args.wine_1122_rev3:
            inputs, source = patch_dir, "test-follow.c"
            headers.extend(["macgacha-follow.h", "macgacha-buffer.h", "macgacha-stream.h"])
        if args.wine_1122_rev3:
            headers.extend(["macgacha-av.h", "macgacha-system.h"])
    run_harness(inputs, (patch_dir / "winecoreaudio-surround.patch").read_text(), source, headers, args.sanitize)


if __name__ == "__main__":
    main()
