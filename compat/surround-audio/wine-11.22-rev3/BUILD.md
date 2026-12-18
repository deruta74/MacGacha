<!-- SPDX-License-Identifier: GPL-3.0-only -->
<!-- MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)). -->
# Surround for Wine 11.22, revision 3

`surround-audio-wine-11.22-3` overrides only the x86_64 Unix CoreAudio
module for ABI profile `d3dmetal-wine11.22mg1.0-gptk4.0b3`. It is built on
Wine 11.22 version 1.3. The three files under `wine-runtime/` are byte copies
from MacGacha/Wine commit `0e52ce151904cdb4c169deda77b39d0bbcafd0b90b5b38443d93e3f9ce53b71b`.
The build uses the same frozen source helper as rev 1. Neither revision reads
the live Wine checkout. The original rev 1 files and build commands are
unchanged.

## Output routing

Exactly `MACGACHA_SURROUND=1` retains [revision 2](../wine-11.22-rev2/BUILD.md)
including its mixer, downmix, follow behavior and endpoint namespace.
Exactly `MACGACHA_SURROUND=system` opts into the Apple renderer for validated shared virtual
7.1 playback only. Both modes preserve capture, exclusive, mono/stereo and
native discrete handling. Other values keep the stock Wine 1.3 behavior.

Each system stream owns one AVSampleBufferAudioRenderer and one
AVSampleBufferRenderSynchronizer. A dedicated pthread copies interleaved
float32 from the original ring in 5 ms packets at the negotiated rate,
applies stream gains and maps Windows 0x63f to MPEG 7.1 C with
`0,1,2,3,6,7,4,5`. Short writes coalesce for up to 5 ms before a tail is padded with silence. Only PCM advances
position. The renderer accepts multichannel spatialization and follows the
default device. Its mute also covers queued packets. The rev2 DefaultOutput
unit is initialized as a standby. Its mixer is built only on fallback.
No CoreAudio render callback enters the bridge.

## Timing and capacity

The producer sums default-output device latency, safety offset, maximum
output-stream latency and buffer frame size at the device nominal rate.
It rounds up to client frames and adds 50 ms. GetStreamLatency reports
this target lead. CoreMedia may silently discard late buffers even when
the renderer reports success. No local counter proves audibility.

GetBufferSize remains the rev2 client capacity. The producer retains the
original PCM until the synchronizer reaches its PTS. A 256-entry ledger
accounts for gaps and partial packets. Position is written minus all
unplayed frames, in bytes for the shared clock. Padding includes unsent
and scheduled PCM. To allow continuous refill on long-latency outputs,
reserve two periods and two packets of client room. Lead beyond the
remaining capacity belongs to a separate downstream queue in the ring's
65,536-frame reserve. Submitted frames within that excess interval are
credited back to the writer. Clients smaller than two packets also use
this reserve to accumulate partial writes without starving the producer. Thus written minus played equals client
padding plus downstream frames during playback. Credited frames remain
available for replay after a flush. Lead above one second or 65,536 frames
selects rev2. On fallback, a backlog above capacity reports a full client
buffer until the standby unit drains it.

Stop pauses and flushes the renderer while retaining PCM. Reset clears
the stopped ring and clock. Route changes, automatic flushes and output
configuration notifications retire elapsed PCM once and schedule remaining
PCM from the new playhead plus recomputed lead. A renderer failure, a stalled clock with scheduled audio or backpressure
blocking pending PCM for over 500 ms returns the unplayed ring to rev2.
A failed standby start reports device invalidation. Changing Control Center modes can cause an
OS-level audio gap. Test Genshin with AirPods and speakers for sync, route
handoff and Control Center Off, Fixed and Head Tracked options.

## Reproduction and checks

Use the same locked toolchain and requirements as
[revision 1](../wine-11.22/BUILD.md). Fetch the exact official Wine and
build-support archives separately. Then run both builds with networking
denied:

```sh
SURROUND_AUDIO_CACHE_DIR=/tmp/surround-cache scripts/build-surround-audio-1122-rev3.sh /tmp/surround-unused --fetch-only
work=$(mktemp -d /tmp/surround-rev3-build.XXXXXXXX)
profile='(version 1) (allow default) (deny network*)'
SURROUND_AUDIO_CACHE_DIR=/tmp/surround-cache sandbox-exec -p "$profile" scripts/build-surround-audio-1122-rev3.sh "$work/out-a" --offline --verify
SURROUND_AUDIO_CACHE_DIR=/tmp/surround-cache sandbox-exec -p "$profile" scripts/build-surround-audio-1122-rev3.sh "$work/out-b" --offline --verify
cmp "$work/out-a"/x86_64-unix/winecoreaudio.so "$work/out-b"/x86_64-unix/winecoreaudio.so
cmp "$work/out-a"/surround-audio-wine-11.22-3.zip "$work/out-b"/surround-audio-wine-11.22-3.zip
python3 -I scripts/test-surround-audio.py --wine-1122-rev3
python3 -I scripts/test-surround-audio.py --wine-1122-rev3 --sanitize
python3 -I scripts/test-surround-audio-parity.py
MACGACHA_SURROUND_AUDIO_1122_REV3_BUILD="$work/out-a" swift test --package-path Packages/LauncherKit --scratch-path /tmp/s3-swift --filter SurroundAudioIntegrationTests
```

| Artifact | Bytes | SHA-256 |
|---|---:|---|
| `surround-audio-wine-11.22-3.zip` | 292,641 | `10438527e8d6d3d980850b988a42e56a8a666fdc8e668181af236529cb4d8f82` |
| `x86_64-unix/winecoreaudio.so` | 124,272 | `5a201604900204c0bf1f9e3ec876fa2d8b1b90cde1ef5d8b2142b5899074212a` |

The ZIP expands to 1,110,306 regular bytes across 22 entries. `PATCHSUMS`
pins the rev 3 patch and all three frozen Wine inputs. The ZIP includes
the LGPL notices and reproducible inputs, and the checker verifies the Unix
exports, ntdll import names, system-only dependencies, signature, archived
input bytes and synthetic dyld loading. The fake-AudioUnit harness covers
IsFormatSupported and Initialize after removal of a saved virtual
endpoint’s original device, stopped mixer tails, the spatial pull cutoff,
live route transitions, cached capacity, observed same-ID pulls,
WinMM-style queue depth, Unix pre-start padding and drain, mixer
lease/retry, stream-only gain and latency without opening devices.
The app's local manifest loader appends the pinned descriptor from
`draftComponents`. Move it into the released list when the catalog includes it.
The package probe uses the bundled descriptor, installs in a temporary
root, checks and loads the resulting module bytes, then removes the
component. Real hardware and games are not exercised by these checks.

The checkout-only parity test compiles a single impulse sequence against
each revision's exact headers and fake HAL. It compares stereo float bytes
across route changes, mute, gain and a partial mixer failure.

The manual-only `surround-audio-1122-rev3.yml` rebuilds and attaches the ZIP,
the external `SHA256SUMS` pin and both exact source archives to a draft. It refuses published releases.
The app baseline still recommends rev 1. Catalog pairing is a separate change.

## Verify a rebuild from the release ZIP

From a directory containing the release ZIP, the separate release asset
`SHA256SUMS`, and both matching source archives, run the following with the
locked toolchain. The separate pin is also in this directory in the source
checkout. The ZIP's root `SHA256SUMS` only describes its module. The full pin
cannot be embedded in a ZIP whose SHA-256 it contains.

```sh
release_dir="$PWD"
asset=surround-audio-wine-11.22-3.zip
awk '$2 == "surround-audio-wine-11.22-3.zip" {print}' SHA256SUMS | shasum -a 256 -c -
work=$(mktemp -d /tmp/surround-verify.XXXXXXXX)
unzip -q "$asset" -d "$work/unpacked"
mkdir "$work/cache"
cp wine-source.tar.xz wine-11.20-build-support.tar.gz "$work/cache/"
cd "$work/unpacked/build-inputs"
cp "$release_dir/SHA256SUMS" compat/surround-audio/wine-11.22-rev3/SHA256SUMS
profile='(version 1) (allow default) (deny network*)'
SURROUND_AUDIO_CACHE_DIR="$work/cache" sandbox-exec -p "$profile" \
    bash scripts/build-surround-audio-1122-rev3.sh "$work/rebuilt" --offline --verify
cmp "$release_dir/$asset" "$work/rebuilt/$asset"
cmp "$work/unpacked/x86_64-unix/winecoreaudio.so" "$work/rebuilt/x86_64-unix/winecoreaudio.so"
```
