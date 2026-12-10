<!-- SPDX-License-Identifier: GPL-3.0-only -->
<!-- MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)). -->
# Surround for Wine 11.22, revision 2

`surround-audio-wine-11.22-2` overrides only the x86_64 Unix CoreAudio
module for ABI profile `d3dmetal-wine11.22mg1.0-gptk4.0b3`. It is built on
Wine 11.22 version 1.3. The three files under `wine-runtime/` are byte copies
from MacGacha/Wine commit `0e52ce151904cdb4c169deda77b39d0bbcafd0b90b5b38443d93e3f9ce53b71b`.
The build uses the same frozen source helper as rev 1. Neither revision reads
the live Wine checkout. The original rev 1 files and build commands are
unchanged.

## Output routing

Shared mono/stereo keeps the 1.3 DefaultOutput unit. Capture, exclusive
playback and native discrete multichannel playback still go through their
physical endpoints. The `MACGACHA_SURROUND=1` gate and virtual endpoint IDs
are unchanged.

A shared virtual stream keeps its original interleaved float 7.1 ring and
presents only stereo to DefaultOutput. CoreAudio moves the running output
unit to the new default without a physical device binding. On client buffer
service, Wine looks up the unit's current device (or the system default if
the unit cannot report it), rechecks each new route's output channel count
and selects the corresponding speaker or headphone mixer. While clients
continue servicing buffers, it also checks the same device's topology at
most once per 250 ms. Head tracking is still optional on the headphone mixer. After a mixer
setup or render error, the producer can construct a replacement off the
render thread. It allows an initial attempt plus up to three retries
with 250/500/1,000 ms backoff, reset after a device change. An in-flight
render lease prevents disposal. The affected slice is immediately
downmixed from already-read inputs and the remaining queued frames,
without consuming a frame twice. A route that has more than two channels, including 5.1/7.1, also
receives the fallback instead of renegotiating the open Windows format.
The downmix includes all eight input channels, including LFE, and supplies
the stereo front pair through CoreAudio. Returning to a mono/stereo route
reselects the spatial mixer. Until the next client buffer-service call,
already-queued audio may still use the previous mix on the new route.

For a cached `GetBufferSize`, the pre-sized handoff envelope is up to
4,096 physical frames per quantum at a nominal device rate of at least
32 kHz. The following stream advertises at least
`ceil(4096 × clientRate / 32000)` frames or the larger initially reported
AU maximum, within the 65,536-client-frame hard bound. A 48 kHz stream
reserves 6,144 frames, enough for the 4,459 frames required by a 4,096-frame
pull at 44.1 kHz. This is storage capacity, not a queue target. The driver
does not increase the requested period or prefill the ring. A client
that chooses to fill its entire reported capacity can queue more.
Within and outside the envelope, observed pulls can trigger bounded,
best-effort ring growth after any outstanding buffer is released.
Wrapped queued frames retain their order. A callback still underruns
if the game has not supplied enough audio, including when a client
permanently caps writes below an out-of-envelope pull.

Master, session-channel and stream-channel gains are applied to the
stream samples before spatial rendering, downmix or the stock mixer.
Capture gain is applied after resampling. No gain is written to a
physical device. A master mute also suppresses any spatial mixer tail.
The render callback does not allocate.
The follow path reads device and stream latency from a single
device snapshot and converts their sum with that device's nominal rate, not
the Windows client rate. Device stream enumeration uses the render scope,
while individual stream latency is queried in the global scope.

## Reproduction and checks

Use the same locked toolchain and requirements as
[revision 1](../wine-11.22/BUILD.md). Fetch the exact official Wine and
build-support archives separately. Then run both builds with networking
denied:

```sh
SURROUND_AUDIO_CACHE_DIR=/tmp/surround-cache scripts/build-surround-audio-1122-rev2.sh /tmp/surround-unused --fetch-only
profile='(version 1) (allow default) (deny network*)'
SURROUND_AUDIO_CACHE_DIR=/tmp/surround-cache sandbox-exec -p "$profile" scripts/build-surround-audio-1122-rev2.sh /tmp/s2-final-b --offline --verify
SURROUND_AUDIO_CACHE_DIR=/tmp/surround-cache sandbox-exec -p "$profile" scripts/build-surround-audio-1122-rev2.sh /tmp/s2-final-c --offline --verify
cmp /tmp/s2-final-b/x86_64-unix/winecoreaudio.so /tmp/s2-final-c/x86_64-unix/winecoreaudio.so
cmp /tmp/s2-final-b/surround-audio-wine-11.22-2.zip /tmp/s2-final-c/surround-audio-wine-11.22-2.zip
python3 -I scripts/test-surround-audio.py --wine-1122-rev2
python3 -I scripts/test-surround-audio.py --wine-1122-rev2 --sanitize
MACGACHA_SURROUND_AUDIO_1122_REV2_BUILD=/tmp/s2-final-b swift test --package-path Packages/LauncherKit --scratch-path /tmp/s2-swift --filter SurroundAudioIntegrationTests
```

| Artifact | Bytes | SHA-256 |
|---|---:|---|
| `surround-audio-wine-11.22-2.zip` | 271,214 | `a505a6daeebeb1a5b22c5be683a305e1de57fda4d42c1fb1a2dcd5633c23381a` |
| `x86_64-unix/winecoreaudio.so` | 112,160 | `f8b9e11f29189511ac5ab1a7f44ba8c49bd59f46a2072e22ff729525d6df04a3` |

The ZIP expands to 1,018,714 regular bytes across 22 entries. `PATCHSUMS`
pins the rev 2 patch and all three frozen Wine inputs. The ZIP includes
the LGPL notices and reproducible inputs, and the checker verifies the Unix
exports, ntdll import names, system-only dependencies, signature, archived
input bytes and synthetic dyld loading. The fake-AudioUnit harness covers
live route transitions, ring growth, mute and latency without opening devices.
The package probe uses the pinned test descriptor, installs in a temporary
root, checks and loads the resulting module bytes, then removes the
component. Real hardware and games are not exercised by these checks.

The manual-only `surround-audio-1122-rev2.yml` rebuilds and attaches the ZIP,
the external `SHA256SUMS` pin and both exact source archives to a draft. It refuses published releases.
The app baseline stays on rev 1. Catalog pairing is a separate change.

## Verify a rebuild from the release ZIP

From a directory containing the release ZIP, the separate release asset
`SHA256SUMS`, and both matching source archives, run the following with the
locked toolchain. The separate pin is also in this directory in the source
checkout. The ZIP's root `SHA256SUMS` only describes its module. The full pin
cannot be embedded in a ZIP whose SHA-256 it contains.

```sh
release_dir="$PWD"
asset=surround-audio-wine-11.22-2.zip
awk '$2 == "surround-audio-wine-11.22-2.zip" {print}' SHA256SUMS | shasum -a 256 -c -
work=$(mktemp -d /tmp/surround-verify.XXXXXXXX)
unzip -q "$asset" -d "$work/unpacked"
mkdir "$work/cache"
cp wine-source.tar.xz wine-11.20-build-support.tar.gz "$work/cache/"
cd "$work/unpacked/build-inputs"
cp "$release_dir/SHA256SUMS" compat/surround-audio/wine-11.22-rev2/SHA256SUMS
profile='(version 1) (allow default) (deny network*)'
SURROUND_AUDIO_CACHE_DIR="$work/cache" sandbox-exec -p "$profile" \
    bash scripts/build-surround-audio-1122-rev2.sh "$work/rebuilt" --offline --verify
cmp "$release_dir/$asset" "$work/rebuilt/$asset"
cmp "$work/unpacked/x86_64-unix/winecoreaudio.so" "$work/rebuilt/x86_64-unix/winecoreaudio.so"
```
