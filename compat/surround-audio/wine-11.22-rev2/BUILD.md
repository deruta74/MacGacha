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

A following stream's `GetBufferSize` stays at the requested Windows
duration, independent of its physical ring capacity. At 48 kHz, a WinMM
client filling its requested 100 ms still queues 4,800 frames on an
ordinary route. The initial ring reserve covers 4,096 device frames
at nominal rates of at least 32 kHz, up to a 65,536-client-frame
reservation bound. At 48 kHz this gives 6,144 backing frames. The producer
also grows the ring proactively for larger bounded device estimates,
such as 8,192 frames at 48 kHz, and from observed larger pulls. Wrapped
frames retain order across growth, and outstanding buffer loans keep
their original backing memory.

If a device estimate exceeds the advertised capacity, the producer
stages the oldest committed frames for the next device pull and reports
padding only for the remaining Windows queue. A client that caches its
capacity can refill the difference without changing `GetBufferSize`.
For example, a client with a cached 4,096-frame capacity can supply
363 more frames before the first 4,459-frame pull at 44.1 kHz, provided
its old queue is full and it services the new route before the pull.
The render callback consumes the staged prefix in FIFO order, and
the playback clock advances only when the callback consumes frames.
Returning to a smaller quantum removes the staging allowance and stops
additional admission until any excess drains. The larger route may
temporarily hold a full device quantum, but the driver does not prefill
samples or raise the queue depth on an ordinary route. A callback can
still underrun if the client supplies too little data before it fires.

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
work=$(mktemp -d /tmp/surround-rev2-build.XXXXXXXX)
profile='(version 1) (allow default) (deny network*)'
SURROUND_AUDIO_CACHE_DIR=/tmp/surround-cache sandbox-exec -p "$profile" scripts/build-surround-audio-1122-rev2.sh "$work/out-a" --offline --verify
SURROUND_AUDIO_CACHE_DIR=/tmp/surround-cache sandbox-exec -p "$profile" scripts/build-surround-audio-1122-rev2.sh "$work/out-b" --offline --verify
cmp "$work/out-a"/x86_64-unix/winecoreaudio.so "$work/out-b"/x86_64-unix/winecoreaudio.so
cmp "$work/out-a"/surround-audio-wine-11.22-2.zip "$work/out-b"/surround-audio-wine-11.22-2.zip
python3 -I scripts/test-surround-audio.py --wine-1122-rev2
python3 -I scripts/test-surround-audio.py --wine-1122-rev2 --sanitize
MACGACHA_SURROUND_AUDIO_1122_REV2_BUILD="$work/out-a" swift test --package-path Packages/LauncherKit --scratch-path /tmp/s2-swift --filter SurroundAudioIntegrationTests
```

| Artifact | Bytes | SHA-256 |
|---|---:|---|
| `surround-audio-wine-11.22-2.zip` | 273,445 | `d6d105fd7469304e2c2021167e27985a545472a640db151e8500f5ba6339563d` |
| `x86_64-unix/winecoreaudio.so` | 112,160 | `abba9338e85149bec30a2cc13e27cdb858365cf7c41f82a213f387e1ec49e5ef` |

The ZIP expands to 1,029,806 regular bytes across 22 entries. `PATCHSUMS`
pins the rev 2 patch and all three frozen Wine inputs. The ZIP includes
the LGPL notices and reproducible inputs, and the checker verifies the Unix
exports, ntdll import names, system-only dependencies, signature, archived
input bytes and synthetic dyld loading. The fake-AudioUnit harness covers
live route transitions, cached capacity, WinMM-style queue depth, mixer
lease/retry, stream-only gain and latency without opening devices.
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
