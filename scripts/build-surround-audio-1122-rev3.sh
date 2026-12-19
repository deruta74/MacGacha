#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
set -euo pipefail
export LC_ALL=C TZ=UTC SOURCE_DATE_EPOCH=0 ZERO_AR_DATE=1
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_UPGRADE=1

repo_root=$(cd "$(dirname "$0")/.." && pwd -P)
inputs="$repo_root/compat/surround-audio/wine-11.22-rev3"
shared_inputs="$repo_root/compat/surround-audio"
runtime_inputs="$inputs/wine-runtime"
runtime_lock="$runtime_inputs/source-runtime-11.22.lock.json"
verification_pin="$inputs/SHA256SUMS"
cache=${SURROUND_AUDIO_CACHE_DIR:-"$repo_root/.build/surround-audio/sources"}
fail() { printf 'surround-audio: %s\n' "$*" >&2; exit 1; }
[[ $# -ge 1 ]] || fail 'usage: build-surround-audio-1122-rev3.sh OUTPUT [--fetch-only|--offline] [--verify|--qualification]'
output=$1; shift
mode=build; verify=0; qualification=0
for option in "$@"; do
    case "$option" in
        --fetch-only|--offline) [[ "$mode" == build ]] || fail 'conflicting modes'; mode=$option ;;
        --qualification) [[ "$qualification" == 0 ]] || fail 'duplicate --qualification'; qualification=1 ;;
        --verify) [[ "$verify" == 0 ]] || fail 'duplicate --verify'; verify=1 ;;
        *) fail "unknown option: $option" ;;
    esac
done
[[ "$mode" != --fetch-only || "$verify" == 0 ]] || fail '--verify requires build'
[[ "$qualification" == 0 || ( "$verify" == 0 && "$mode" != --fetch-only ) ]] || fail 'qualification is a local build only'
if [[ "$verify" == 1 && ! -r "$verification_pin" ]]; then
    fail "--verify needs the release's external SHA256SUMS at $verification_pin (the ZIP's root SHA256SUMS only pins the module)"
fi
python3 -I "$repo_root/scripts/check-surround-audio-1122-rev3.py" --check-inputs
python3 -I - "$repo_root" "$runtime_lock" "$cache" "$mode" <<'FETCH'
import importlib.util, json, pathlib, sys
root, runtime_lock, cache = map(pathlib.Path, sys.argv[1:4])
spec = importlib.util.spec_from_file_location('winebuild', root / 'compat/surround-audio/wine-11.22/archive-scripts/build-wine.py')
build = importlib.util.module_from_spec(spec); spec.loader.exec_module(build)
lock = json.loads(runtime_lock.read_text())
names = {lock['sourceArchive'], lock['compatibility']['archive']}
build.fetch({'inputs': [item for item in lock['inputs'] if item['name'] in names]}, cache, sys.argv[4] == '--offline')
FETCH
(cd "$inputs" && shasum -a 256 -c PATCHSUMS)
[[ "$mode" != --fetch-only ]] || exit 0
[[ $(uname -s) == Darwin && $(uname -m) == arm64 && $(uname -r) == 27.* ]] || fail 'requires arm64 macOS 27'
for tool in python3 x86_64-w64-mingw32-gcc x86_64-w64-mingw32-as x86_64-w64-mingw32-ld \
            x86_64-w64-mingw32-strip x86_64-w64-mingw32-objdump make; do
    command -v "$tool" >/dev/null || fail "missing local tool: $tool"
done
[[ $(x86_64-w64-mingw32-gcc -dumpfullversion) == 16.2.0 ]] || fail 'requires locked GCC 16.2.0'
[[ $(x86_64-w64-mingw32-gcc -dumpmachine) == x86_64-w64-mingw32 ]] || fail 'unexpected PE compiler target'
for tool in as ld strip objdump; do
    version=$("x86_64-w64-mingw32-$tool" --version)
    [[ "${version%%$'\n'*}" == *2.47.20260726* ]] || fail 'requires locked binutils 2.47.20260726'
done
[[ $(/usr/bin/clang --version | head -1) == 'Apple clang version 21.0.0 (clang-2100.3.34.2)' ]] || fail 'host clang changed'
[[ $(xcrun --show-sdk-version) == 27.0 ]] || fail 'host SDK changed'
python3 -I "$repo_root/scripts/check-steam-shim-toolchain.py" --lock "$repo_root/compat/crypt32-fix/toolchain.lock"
toolchain_prefix=${STEAM_SHIM_TOOLCHAIN_PREFIX:-$(brew --prefix)}
export BISON="$toolchain_prefix/opt/bison/bin/bison"
export BISON_PKGDATADIR="$toolchain_prefix/opt/bison/share/bison" M4=/usr/bin/m4
[[ -x "$BISON" ]] || fail 'locked Bison is not installed locally'
[[ $("$BISON" --version | head -1) == 'bison (GNU Bison) 3.8.2' ]] || fail 'requires locked Bison 3.8.2'
# Configure's x86_64 probes and Wine's host build tools need existing Rosetta.
# This is a receipt query, not a Wine/Rosetta installation or execution probe.
/usr/sbin/pkgutil --pkg-info com.apple.pkg.RosettaUpdateAuto >/dev/null 2>&1 || fail 'requires already installed Rosetta for x86_64 host build tools'
[[ ! -e "$output" && ! -L "$output" ]] || fail 'output must be absent'
mkdir -p "$output/audit" "$output/x86_64-unix"
output=$(cd "$output" && pwd -P)
work=$(mktemp -d /tmp/macgacha-surround1122-rev3.XXXXXXXX)
trap 'status=$?; if [[ -f "$work/build/config.log" ]]; then cp "$work/build/config.log" "$output/audit/config.log"; fi; rm -rf "$work"; exit "$status"' EXIT
mkdir -p "$work/build"
python3 -I - "$repo_root" "$runtime_lock" "$cache" "$work" <<'SOURCE'
import importlib.util, json, pathlib, shutil, sys
root, runtime_lock, cache, work = map(pathlib.Path, sys.argv[1:])
spec = importlib.util.spec_from_file_location('winebuild', root / 'compat/surround-audio/wine-11.22/archive-scripts/build-wine.py')
build = importlib.util.module_from_spec(spec); spec.loader.exec_module(build)
lock = json.loads(runtime_lock.read_text())
source = build.prepare_wine_source(lock, cache, work / 'prepared', inputs=runtime_lock.parent)
shutil.move(str(source), str(work / 'wine-11.22'))
SOURCE
/usr/bin/patch --batch --fuzz=0 -d "$work/wine-11.22" -p1 < "$inputs/winecoreaudio-surround.patch" > "$output/audit/patch.log"
(
    module_flags=
    if [[ "$qualification" == 1 ]]; then
        module_flags=-DMACGACHA_SURROUND_QUALIFICATION
        driver="$work/wine-11.22/dlls/winecoreaudio.drv"
        cp "$inputs/qualification-reader.h" "$driver/"
        sed -i '' '/Insert qualification reader/c\
#include "qualification-reader.h"
' "$driver/macgacha-av.m"
        sed -i '' '/^UNIX_LIBS/s/$/ -framework OSLog/' "$work/wine-11.22/dlls/winecoreaudio.drv/Makefile.in"
    fi
    cd "$work/build"
    # crypt32 is PE-only: its native arm64 host compiler is NOT suitable here.
    # The pinned D3DMetal fixture loads x86_64-unix/winecoreaudio.so via Rosetta.
    export CC='/usr/bin/clang -arch x86_64'
    export MACOSX_DEPLOYMENT_TARGET=26.0 MSGFMT=false
    # SDK 27 exposes pipe2 even when targeting 26; keep Wine's portable fallback.
    export ac_cv_func_pipe2=no
    export CFLAGS="-O2 -mmacosx-version-min=26.0 -ffile-prefix-map=$work=. -fdebug-prefix-map=$work=."
    # Rosetta requires LC_UUID even for configure/build-tool executables.
    # Apple's default content-derived UUID is retained, then checked by rebuild.
    export LDFLAGS='-arch x86_64 -mmacosx-version-min=26.0'
    export CROSSCFLAGS="-O2 -fno-ident -frandom-seed=surround-audio-1122-3 -ffile-prefix-map=$work=. -fdebug-prefix-map=$work=."
    export CROSSLDFLAGS='-Wl,--no-insert-timestamp,--build-id=none'
    ../wine-11.22/configure --build=x86_64-apple-darwin --host=x86_64-apple-darwin \
        --enable-archs=x86_64 --disable-build-id --disable-tests --with-coreaudio \
        --without-gettext --without-x --without-freetype --without-gnutls --without-vulkan --without-opencl \
        --without-sdl --without-gstreamer --without-cups --without-sane --without-usb \
        --without-v4l2 --without-pcap --without-krb5 --without-gphoto --without-netapi \
        --without-capi --without-inotify --without-dbus --without-pulse --without-alsa \
        --without-oss > "$output/audit/configure.log" 2>&1
    # Only widl is needed for the Unix target. The frozen ntdll link
    # dependency calls deprecated Mach APIs. Keep this exception local to
    # its msync object and enforce warnings as errors on the audio build.
    make -j"${SURROUND_JOBS:-4}" tools/widl/widl > "$output/audit/tools.log" 2>&1
    make CFLAGS="$CFLAGS -Wno-deprecated-declarations" dlls/ntdll/unix/msync.o >> "$output/audit/tools.log" 2>&1
    make -j"${SURROUND_JOBS:-4}" CFLAGS="$CFLAGS -Werror $module_flags" dlls/winecoreaudio.drv/winecoreaudio.so > "$output/audit/build.log" 2>&1
)

module="$work/build/dlls/winecoreaudio.drv/winecoreaudio.so"
[[ -f "$module" ]] || module="$work/build/dlls/winecoreaudio.drv/x86_64-unix/winecoreaudio.so"
[[ -f "$module" ]] || fail "CoreAudio Unix module not produced; inspect $output/audit"
target="$output/x86_64-unix/winecoreaudio.so"
cp "$module" "$target"
[[ $(/usr/bin/lipo -archs "$target") == x86_64 ]] || fail 'wrong Unix module architecture'
/usr/bin/strip -S "$target"
/usr/bin/codesign --force --sign - --timestamp=none "$target"
/usr/bin/codesign --verify --strict "$target"
/usr/bin/file "$target" > "$output/audit/module.txt"
/usr/bin/otool -L "$target" > "$output/audit/dependencies.txt"
if /usr/bin/grep -E '/opt/homebrew/|/usr/local/|macgacha-surround\.' "$output/audit/dependencies.txt"; then
    fail 'non-system/build-path dependency in module'
fi
# Qualification builds never produce a distributable ZIP.
if [[ "$qualification" == 1 ]]; then
    python3 -I "$repo_root/scripts/check-surround-audio-1122-rev3.py" "$output" --qualification
    exit 0
fi
cp "$work/wine-11.22/COPYING.LIB" "$output/COPYING.LIB"
cp "$inputs/NOTICE.md" "$output/NOTICE.md"
archive_root="$output/build-inputs"
rev_dir="$archive_root/compat/surround-audio/wine-11.22-rev3"
helper_dir="$archive_root/compat/surround-audio/wine-11.22/archive-scripts"
mkdir -p "$rev_dir/wine-runtime" "$helper_dir" "$archive_root/compat/crypt32-fix" \
    "$archive_root/compat/steam-shim" "$archive_root/scripts"
cp "$inputs/winecoreaudio-surround.patch" "$inputs/PATCHSUMS" "$inputs/NOTICE.md" "$inputs/test-follow.c" "$rev_dir/"
cp "$runtime_lock" "$runtime_inputs/wine-11.22-compat.patch" "$runtime_inputs/wine-11.22-compat-files.json" "$rev_dir/wine-runtime/"
cp "$shared_inputs/load-probe.c" "$archive_root/compat/surround-audio/"
cp "$repo_root/compat/crypt32-fix/toolchain.lock" "$archive_root/compat/crypt32-fix/"
cp "$repo_root/compat/steam-shim/toolchain.lock" "$archive_root/compat/steam-shim/"
# The same frozen tool reconstructs both versions, without reading the Wine checkout.
cp "$shared_inputs/wine-11.22/archive-scripts/build-wine.py" "$helper_dir/"
for script in build-surround-audio-1122-rev3.sh check-surround-audio-1122-rev3.py \
        install-steam-shim-toolchain.py check-steam-shim-toolchain.py test-surround-audio.py; do
    cp "$repo_root/scripts/$script" "$archive_root/scripts/"
done
cp "$repo_root/LICENSE" "$repo_root/NOTICE" "$archive_root/"
python3 -I "$repo_root/scripts/test-surround-audio.py" --wine-1122-rev3 > "$output/audit/native.log" 2>&1
(cd "$output" && shasum -a 256 x86_64-unix/winecoreaudio.so > SHA256SUMS)
python3 -I - "$output" <<'ZIP'
import pathlib, sys, zipfile
root = pathlib.Path(sys.argv[1])
with zipfile.ZipFile(root / 'surround-audio-wine-11.22-3.zip', 'w', compression=zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
    for path in sorted(root.rglob('*')):
        relative = path.relative_to(root)
        if not path.is_file() or relative.parts[0] == 'audit' or path.suffix == '.zip':
            continue
        info = zipfile.ZipInfo(relative.as_posix(), date_time=(1980, 1, 1, 0, 0, 0))
        info.create_system = 3
        info.external_attr = 0o100644 << 16
        info.compress_type = zipfile.ZIP_DEFLATED
        archive.writestr(info, path.read_bytes(), compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)
ZIP
python3 -I "$repo_root/scripts/check-surround-audio-1122-rev3.py" "$output"
if [[ "$verify" == 1 ]]; then
    (cd "$output" && shasum -a 256 -c "$verification_pin")
fi
shasum -a 256 "$output/surround-audio-wine-11.22-3.zip"
