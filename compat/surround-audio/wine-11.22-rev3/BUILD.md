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
float32 from the original ring in packets of up to 5 ms at the negotiated rate,
applies stream gains and maps Windows 0x63f to MPEG 7.1 C with
`0,1,2,3,6,7,4,5`. Each ready producer tick submits available PCM immediately within the scheduling window. The sample
count, next timestamp and ledger all use the actual tail length. Adjacent
packets share a ledger entry. The renderer accepts multichannel spatialization and follows the
default device. Master mute acts only on the renderer, including queued
packets. PCM retains the last nonzero master and current channel gains.
The producer creates the rev2 DefaultOutput unit and mixer only on fallback.
A disconnected virtual render UID resolves to the current default during
shared mix and period negotiation. The virtual endpoint retains eight
float channels and mask `0x63f` even if the new default is 5.1. Only
the rate and hardware timing follow the output. Physical UIDs stay pinned.
GetMixFormat records endpoint eligibility only. Wine 11.22 calls
`main_loop_start` in both modes and passes no share mode to GetDevicePeriod.
That call therefore uses Wine's fresh HAL period lookup, including during
Initialize under the mmdevapi session lock. Only a matching shared render
create can reuse those bounds. No renderer work runs there. The system
path converts hardware bounds to the client rate, rounding the minimum
up and maximum down (up for a fixed fractional period).
Start, Stop and Reset publish generations under the ring
lock. The producer owns renderer setup, enqueue, pause, flush and teardown.
A separate Reset generation prevents old packets from retiring new PCM.
No CoreAudio render callback enters the bridge.

## Timing and capacity

The producer sums default-output device latency, safety offset, maximum
output-stream latency and buffer frame size at the device nominal rate.
It rounds up to client frames and adds 50 ms regardless of Game Mode.
The producer rechecks these properties every 250 ms even on the same
device and reads the clock after HAL queries. A new device requires a
fresh anchor. Timing updates on the same device preserve queued audio.
If a larger lead requires a gap, only the next packet starts a new span.
A fixed 500 ms override continues playing through small latency changes.

The producer tolerates the larger of one packet of refill jitter and
the target lead minus the HAL requirement. At 220 ms with a 219.5 ms
requirement, the full packet allowance still applies. With a 205 ms
requirement, a packet ending at 225 ms can still be followed at 20 ms.
One more frame misses that deadline. Seeded refill tests sweep the
override from two quanta below to two above the measured lead.

An empty or changing stream list or a failed stream-latency read invalidates
the whole measurement. The producer pauses, retries and falls back after
250 consecutive failures. Rev 2 still tolerates individual read failures.
GetStreamLatency reports the target lead during system playback and one
period before the first route measurement or after fallback. CoreMedia may silently discard late buffers even when
the renderer reports success. No local counter proves audibility.

GetBufferSize remains the rev2 client capacity. The producer retains the
original PCM until the synchronizer reaches its PTS. A 256-entry ledger
accounts for gaps and partial packets. Position is written minus all
unplayed frames, in bytes for the shared clock. Padding includes unsent
and scheduled PCM outside the device queue. The virtual device accepts
the portion of each scheduled PCM interval before now plus the current
lead. That portion earns downstream credit. Silence and timestamp
gaps earn none. Advertised capacity does not predict the client's refill
target. The fake client maintains 20 ms of padding in a 100 ms buffer
with a 220 ms lead. Separate 512-frame refill cases check contiguous
timestamps and played frames at 48 and 44.1 kHz.
The ring reserves 65,536 downstream frames (one second above 65,536 Hz
for the beta). After a successful short submission, credit extends
through that packet within the reserve, excluding concurrent writes.
The scheduling gate permits one quantum of lookahead before submission.
Tests cover 128- and 240-frame targets in a 4,800-frame buffer and seeded
refill and producer jitter at 48 and 44.1 kHz. Thus written minus played equals client
padding plus downstream frames during playback. Credited frames remain
available for replay after a flush. A HAL lead above one second or 65,536 frames
selects rev2. Fallback issues no further credit. Each rev2 pull retires existing
credits first, so pending writes remain valid and padding cannot jump up.

On Stop the producer retires presentation through the paused playhead
before clearing the ledger. Stop releases the ring lock and waits for
the producer to acknowledge its generation after pause and flush.
No AVFoundation call runs under the acknowledgment mutex. An automatic flush caps retirement at the
earliest AVSampleBufferAudioRendererFlushTimeKey, even if processing
was delayed. A missing timestamp conservatively retains all pending PCM. Reset clears
the stopped ring and clock. Route changes, automatic flushes and output
configuration notifications retire elapsed PCM once and schedule remaining
PCM from the new playhead plus recomputed lead. A renderer failure, a stalled clock with scheduled audio or backpressure
blocking pending PCM for over 500 ms returns the unplayed ring to rev2.
If standby also fails, buffer, latency, clock and started-state queries
return device invalidation. ReleaseBuffer cancels an outstanding reservation
without committing frames or advancing the write offset. Changing Control Center modes can cause an
OS-level audio gap. Test Genshin with AirPods and speakers for sync, route
handoff and Control Center Off, Fixed and Head Tracked options.

## Optional latency controls

Only shared virtual 7.1 with exact `MACGACHA_SURROUND=system` reads these
controls. The per-game beta sets `MACGACHA_SURROUND_LOW_LATENCY=1`.
The background default is the safe HAL lead above. The foreground default
is the smaller of 150 ms and that lead only when Game Mode is enabled
in MacGacha and the focused game covers a full display. Otherwise the
automatic foreground lead stays at the safe value.
With Game Mode off the resolver leaves the beta inactive unless a manual
override exists. A background-only override sets
`MACGACHA_SURROUND_SAFE_FOCUSED=1` to keep the foreground automatic
lead safe. Explicit
`MACGACHA_SURROUND_LEAD_FOCUSED_MS` (60–500) and
`MACGACHA_SURROUND_LEAD_UNFOCUSED_MS` (60–1000) replace their respective
defaults. A manual foreground value applies while focused even in a
window or with Game Mode off. Only canonical decimal integers are accepted. A short lead can
produce silent or crackling playback with no error from CoreMedia.

The producer reads the thread-safe active property of
`NSRunningApplication.currentApplication` every 10 ms. Wine's macOS driver
pumps AppKit events in the game process, so its main run loop updates that
property. No dispatch to the main queue or work in a render callback is
required. A process that never becomes active keeps its background lead.
Only focused automatic streams with a safe lead above 150 ms request
geometry. A process-wide utility queue task scans at most once per
500 ms. Producers use the atomic result without waiting for Quartz.
Positive results expire one second after the scan began. An on-screen
window owned by this PID must contain the bounds of an active display.
Accept layer zero and the borderless levels in Wine 11.22
`dlls/winemac.drv/cocoa_window.m` (status or shielding plus one,
plus another one for floating windows). Both use global Quartz coordinates.
The probe reads no titles or pixels and requests no Screen Recording
permission. Missing metadata and errors count as windowed. Display
coverage is a proxy for Game Mode eligibility. Actual engagement remains
under macOS control.

Allow two continuous seconds focused in full screen before reducing
automatic lead. Leaving full screen restores safe lead on the next cache update
and resets the delay. Manual foreground values retain the focus delay
and skip the window probe. The producer logs each transition once and
reduces the scheduling window by at most one client period every 50 ms. Enqueue waits for the excess to play out.
No PCM is skipped. A higher background target takes effect on detection
by pausing, accounting and rescheduling retained PCM with a gap.

A standalone x86_64 test app on macOS 27 confirmed Rosetta translation
and denied Screen Recording preflight before and after the test. The
bridge accepted display-covering windows at all five levels and rejected
inset windows at each level. A status-level control failed both checks.
Test actual Wine windows, AirPods synchronization and Game Mode separately.

### Diagnostic feedback

Release builds omit the log reader and adaptive policy. The checker
rejects OSLog linkage, diagnostic symbols and gate strings in the module.
For local qualification only, run
`scripts/build-surround-audio-1122-rev3.sh OUTPUT --offline --qualification`
from the checkout. This adds `qualification-reader.h`, defines
`MACGACHA_SURROUND_QUALIFICATION` and emits a module without a ZIP.
Only an explicit `MACGACHA_SURROUND_ADAPTIVE=1` in system mode starts diagnostics.
It supersedes the fixed beta and starts at safe lead. The launcher never
forwards inherited diagnostic flags. A utility thread reuses a process-only
OSLogStore, advancing its date position and filtering com.apple.coremedia.
It waits 750 ms between reads, backing off to two seconds on stable or
absent feedback. Only the worst queue state crosses to the producer.
The detached reader owns a reference to independent feedback state.
Teardown signals cancellation and releases the producer reference without
waiting for a query. No messages are copied to the game log. Three seconds at or above 50 ms
permits a 10 ms decrease down to 60 ms. Below 30 ms, a discard, resync
or absent feedback restores safe lead and holds for ten seconds.

A failed enumeration, a poll over one second or more than 250 ms of
reader CPU in a measurement window disables feedback for the stream.
The reader logs thread CPU normalized per minute at shutdown due to cost
or every minute. On macOS 27 under Rosetta, 31 empty CoreMedia queries
using one store took 1.177–1.334 s each (median 1.209 s) and 22.2 ms of
process CPU per minute over 61.67 s. This excludes logging daemon CPU.
The bridge disabled feedback on its first poll on this host. Use the
fake harness for deterministic policy tests. Verify audio, focus changes,
Game Mode engagement and route transitions separately on hardware.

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
| `surround-audio-wine-11.22-3.zip` | 310,011 | `dbd99f47021f1857f90872366f24690a24074b09b38bc0a4fb9ee6a3d4a0e9ee` |
| `x86_64-unix/winecoreaudio.so` | 135,072 | `b3dc946192b154f45a25d86a7e2d95a6c5ab23c8c537186cf99706053e8c52cf` |

The ZIP expands to 1,181,008 regular bytes across 22 entries. `PATCHSUMS`
pins the rev 3 patch and all three frozen Wine inputs. The ZIP includes
the LGPL notices and reproducible inputs, and the checker verifies the Unix
exports, ntdll import names, system-only dependencies, signature, archived
input bytes and synthetic dyld loading. The fake-AudioUnit harness covers
IsFormatSupported and Initialize after removal of a saved virtual
endpoint’s original device, stopped mixer tails, the spatial pull cutoff,
live route transitions, cached capacity, observed same-ID pulls,
WinMM-style queue depth, Unix pre-start padding and drain, mixer
lease/retry, stream-only gain and latency without opening devices.
Only explicit Debug qualification with `-MacGachaDebugDraftComponents`
(or `includeDraftComponents: true` in package tests)
loads the pinned descriptor from `draftComponents`. A draft requires the
current ZIP digest in its installation receipt for setup, activation and
launch. New draft receipts carry `localDraft: true`. They require an exact
digest match even after publication. Reinstall if the bytes change.
Unmarked receipts keep the usual kind and version checks for published
components. A verified signed catalog supersedes a local draft with the
same ID during refresh and restoration, even when the bytes match.
Published IDs remain immutable.
Ordinary dependencies
and Release exclude it. A previously selected local draft falls back to a
compatible published recommendation without changing unrelated pins.
Move it into the released list when the catalog includes it.
The package probe uses the rev 3 fixture directly, installs in a temporary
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
