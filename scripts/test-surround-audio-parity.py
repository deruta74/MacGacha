#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
"""Compare fake output bytes for the original opt-in across Wine 11.22 revisions."""
from pathlib import Path
import runpy
import subprocess
import tempfile

scripts = Path(__file__).resolve().parent
inputs = scripts.parent / "compat/surround-audio"
extract_headers = runpy.run_path(str(scripts / "test-surround-audio.py"))["extract_headers"]


def render(revision):
    source = inputs / f"wine-11.22-rev{revision}"
    names = ["surround", "spatial", "buffer", "follow", "stream"]
    if revision == 3:
        names.extend(["system", "av"])
    with tempfile.TemporaryDirectory(prefix="surround-parity-") as tmp:
        scratch = Path(tmp)
        extract_headers((source / "winecoreaudio-surround.patch").read_text(),
                        [f"macgacha-{name}.h" for name in names], scratch)
        binary = scratch / "render"
        subprocess.run(["/usr/bin/clang", "-arch", "arm64", "-Wall", "-Wextra", "-Werror",
                        "-Wno-unused-parameter", "-Wno-multichar", f"-I{scratch}", f"-I{source}",
                        str(inputs / "wine-11.22-rev3/test-parity.c"), "-o", str(binary)], check=True, timeout=60)
        return subprocess.check_output([binary], timeout=60)


if __name__ == "__main__":
    reference = render(2)
    if not reference or render(3) != reference:
        raise SystemExit("MACGACHA_SURROUND=1 PCM differs from revision 2")
    print(f"PASS: revision 2 and 3 produced identical PCM ({len(reference)} bytes)")
