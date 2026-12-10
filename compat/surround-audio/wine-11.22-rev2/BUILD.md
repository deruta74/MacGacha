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
most once per 250 ms. Head tracking is
still optional on the headphone mixer. Mixer setup failure uses the stereo
fallback and is retried off the render thread. A mixer that errors during
render is retired for the stream. The affected slice is downmixed from
its already-read inputs and the remaining queued frames, without
consuming any frame twice. A route that has more than two channels, including 5.1/7.1, also
receives the fallback instead of renegotiating the open Windows format.
The downmix includes all eight input channels, including LFE, and supplies
the stereo front pair through CoreAudio. Returning to a mono/stereo route
reselects the spatial mixer. Until the next client buffer-service call,
already-queued audio may still use the previous mix on the new route.

The following output streams advertise at least 4,096 client frames at
initialization, or the larger AU maximum within the bound, for clients that
cache GetBufferSize. The producer grows the ring when the new device's
callback estimate or an actual render request exceeds capacity. Wrapped
queued frames keep their order and growth waits until any outstanding
client buffer is released. The render callback does not allocate. A pull
still underruns normally if the game has not queued enough audio. For an
unusually large device quantum, a client that permanently caps its writes
at the initial advertised size can still underrun. The spatial bridge uses bounded scratch
and splits long pulls into ordinary mixer slices. A session mute is applied
per stream on every callback, including after a switch and to any spatial
mixer tail. The follow path reads device and stream latency from a single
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
MACGACHA_SURROUND_AUDIO_1122_REV2_BUILD=/tmp/s2-final-b swift test --package-path Packages/LauncherKit --scratch-path /tmp/s2-swift --filter SurroundAudioIntegrationTests
```

| Artifact | Bytes | SHA-256 |
|---|---:|---|
| `surround-audio-wine-11.22-2.zip` | 265,819 | `f8490aafefd1361adea01ede50be5ce7271a82263a10e11774ce08012917c876` |
| `x86_64-unix/winecoreaudio.so` | 112,112 | `adfaa4ba64b956d67adaa855c7ef81d74e3efb1e88a78edfb52e9169214ad94a` |

The ZIP expands to 1,001,703 regular bytes across 22 entries. `PATCHSUMS`
pins the rev 2 patch and all three frozen Wine inputs. The ZIP includes
the LGPL notices and reproducible inputs, and the checker verifies the Unix
exports, ntdll import names, system-only dependencies, signature, archived
input bytes and synthetic dyld loading. The fake-AudioUnit harness covers
live route transitions, ring growth, mute and latency without opening devices.
The package probe uses the pinned test descriptor, installs in a temporary
root, checks and loads the resulting module bytes, then removes the
component. Real hardware and games are not exercised by these checks.

The manual-only `surround-audio-1122-rev2.yml` rebuilds and attaches the ZIP
and both exact source archives to a draft. It refuses published releases.
The app baseline stays on rev 1. Catalog pairing is a separate change.
