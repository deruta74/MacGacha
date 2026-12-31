#!/usr/bin/env -S python3 -I
# SPDX-License-Identifier: GPL-3.0-only
# MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
"""Inspect and load the built module using an abort-only synthetic ntdll, never Wine."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import zipfile

REPOSITORY = Path(__file__).resolve().parents[1]
FROZEN_INPUTS = REPOSITORY / 'compat/surround-audio/wine-11.22-rev3'
BUILD_WINE = REPOSITORY / 'compat/surround-audio/wine-11.22/archive-scripts/build-wine.py'
WINE_LOCK = 'source-runtime-11.22.lock.json'
ARCHIVE_SCRIPTS = ('build-surround-audio-1122-rev3.sh', 'check-surround-audio-1122-rev3.py', 'test-surround-audio.py')
# The source helper embedded in the pinned ZIP. It must never change.
BUILD_WINE_SHA256 = '48b0a619a3d851991e402ef25cda4df5b1d43d674e15cde2dc93eaebb1008d09'

NTDLL_SYMBOLS = (
    'NtAllocateVirtualMemory NtClose NtDelayExecution NtFreeVirtualMemory '
    'NtQueryPerformanceCounter NtQuerySystemInformation NtSetEvent NtSetInformationThread '
    'NtWaitForSingleObject PsCreateSystemThread RtlInitUnicodeString '
    '__wine_dbg_header __wine_dbg_output __wine_dbg_strdup ntdll_umbstowcs'
).split()


def run(*arguments, env=None):
    # Tool diagnostics must not become part of the architecture or symbol data.
    return subprocess.check_output(arguments, text=True, timeout=60, env=env)


def frozen_wine_files():
    root = FROZEN_INPUTS / 'wine-runtime'
    compatibility = json.loads((root / WINE_LOCK).read_text())['compatibility']
    names = [WINE_LOCK]
    for name_key, hash_key, expected in (
        ('patch', 'sha256', 'wine-11.22-compat.patch'),
        ('resultManifest', 'resultManifestSha256', 'wine-11.22-compat-files.json'),
    ):
        if compatibility[name_key] != expected:
            raise ValueError(f'Unexpected frozen Wine input: {name_key}')
        if hashlib.sha256((root / expected).read_bytes()).hexdigest() != compatibility[hash_key]:
            raise ValueError(f'Frozen Wine input checksum mismatch: {expected}')
        names.append(expected)
    return [root / name for name in names]


def main():
    qualification = len(sys.argv) == 3 and sys.argv[2] == '--qualification'
    if len(sys.argv) != 2 and not qualification:
        raise SystemExit('usage: check-surround-audio-1122-rev3.py OUTPUT [--qualification] | --check-inputs')
    wine_files = frozen_wine_files()
    if hashlib.sha256(BUILD_WINE.read_bytes()).hexdigest() != BUILD_WINE_SHA256:
        raise ValueError('Frozen build-wine.py checksum mismatch')
    if sys.argv[1] == '--check-inputs':
        print('Frozen Wine patch and result manifest match the source lock')
        return

    root = Path(sys.argv[1]).resolve(strict=True)
    module = root / 'x86_64-unix/winecoreaudio.so'
    assert run('/usr/bin/lipo', '-archs', str(module)).strip() == 'x86_64'
    run('/usr/bin/codesign', '--verify', '--strict', str(module))
    symbols = run('/usr/bin/nm', '-gU', str(module))
    for symbol in ('___wine_unix_call_funcs', '___wine_unix_call_wow64_funcs'):
        assert re.search(r'\b' + symbol + r'$', symbols, re.M), symbol
    dependencies = run('/usr/bin/otool', '-L', str(module)).splitlines()[1:]
    for framework in ('AVFoundation', 'CoreMedia', 'AppKit', 'CoreGraphics'):
        assert any(f'/{framework}.framework/' in line for line in dependencies), framework
    for line in dependencies:
        library = line.strip().split(' (')[0]
        assert library in ('@rpath/winecoreaudio.so', '@rpath/ntdll.so') or library.startswith(
            ('/System/Library/Frameworks/', '/usr/lib/')), library
    undefined = run('/usr/bin/nm', '-m', '-u', str(module))
    imported = re.findall(r'external _(\w+) \(from @rpath/ntdll.so\)', undefined)
    assert sorted(imported) == sorted(NTDLL_SYMBOLS), imported
    data = module.read_bytes()
    markers = (b'OSLog', b'MACGACHA_SURROUND_ADAPTIVE', b'subaq_enqueueAQBufferIntoAudioQueue',
               b'Resyncing AQ timeline', b'mg_av_feedback', b'mg_av_read_logs')
    if qualification:
        assert any('/OSLog.framework/' in line for line in dependencies)
        assert all(marker in data for marker in markers[:3])
        assert not list(root.glob('*.zip'))
        print('PASS: qualification-only feedback module')
        return
    assert not any('/OSLog.framework/' in line for line in dependencies)
    assert not any(marker in data for marker in markers), 'diagnostics in release module'
    with zipfile.ZipFile(root / 'surround-audio-wine-11.22-3.zip') as archive:
        assert archive.read('x86_64-unix/winecoreaudio.so') == data
        assert not any(name.endswith('qualification-reader.h') for name in archive.namelist())
        assert not any(b'OSLogStore' in archive.read(name) for name in archive.namelist() if name.endswith('.patch'))
        assert not any(p.endswith(('.dll', '.exe')) for p in archive.namelist())
        sources = wine_files + [BUILD_WINE, *(FROZEN_INPUTS / name for name in
            ('NOTICE.md', 'PATCHSUMS', 'winecoreaudio-surround.patch', 'test-follow.c'))]
        sources += [REPOSITORY / 'scripts' / name for name in ARCHIVE_SCRIPTS]
        for source in sources:
            assert archive.read(f'build-inputs/{source.relative_to(REPOSITORY)}') == source.read_bytes(), source.name
        digest = hashlib.sha256(data).hexdigest()
        assert archive.read('SHA256SUMS').decode() == f'{digest}  x86_64-unix/winecoreaudio.so\n'
        for info in archive.infolist():
            assert info.date_time == (1980, 1, 1, 0, 0, 0)
            assert info.external_attr >> 16 == 0o100644
    # Satisfy only the pinned import names, without loading any Wine code.
    # Every stub aborts: accidentally invoking a Wine function fails the check.
    with tempfile.TemporaryDirectory(prefix='surround-load-') as scratch:
        scratch = Path(scratch)
        compiler_env = {**os.environ, 'TMPDIR': str(scratch)}
        stub = scratch / 'ntdll-stub.c'
        stub.write_text('#include <stdlib.h>\n' + ''.join(
            f'void {symbol}(void) {{ abort(); }}\n' for symbol in NTDLL_SYMBOLS))
        run('/usr/bin/clang', '-arch', 'x86_64', '-Werror', '-dynamiclib', str(stub),
            '-Wl,-install_name,@rpath/ntdll.so', '-o', str(scratch / 'ntdll.so'), env=compiler_env)
        probe = scratch / 'load-probe'
        source = REPOSITORY / 'compat/surround-audio/load-probe.c'
        run('/usr/bin/clang', '-arch', 'x86_64', '-Werror', '-Wall', '-Wextra', str(source),
            f'-Wl,-rpath,{scratch}', '-o', str(probe), env=compiler_env)
        print(run(str(probe), str(module)).strip())


if __name__ == '__main__':
    main()
