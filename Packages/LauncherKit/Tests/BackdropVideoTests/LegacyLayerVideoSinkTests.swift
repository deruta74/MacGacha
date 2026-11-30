// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AVFoundation
import CoreMedia
import TestSupport
import Testing
@testable import BackdropVideo

@Suite(.timeLimit(.minutes(1))) @MainActor struct LegacyLayerVideoSinkTests {
    @Test func enqueueWaitsForRendererReadiness() async throws {
        let renderer = TestLegacyVideoRenderer()
        let sink = LegacyLayerVideoSink(layer: AVSampleBufferDisplayLayer(), renderer: renderer)
        let time = CMTime(value: 1, timescale: 24)
        let frame = try testFrame(at: time)
        let enqueue = Task { try await sink.enqueue(frame) }
        defer { enqueue.cancel() }
        try await renderer.requested.wait()
        let notify = try #require(renderer.notify)
        notify()
        #expect(renderer.times.isEmpty && renderer.stops == 0)
        renderer.isReady = true
        notify()
        try await enqueue.value
        #expect(renderer.times == [time] && renderer.stops == 1 && renderer.notify == nil)
    }

    @Test(arguments: [true, false]) func cancellationOrFlushStopsTheRequestAndIgnoresItsLateCallback(cancel: Bool) async throws {
        let renderer = TestLegacyVideoRenderer()
        let sink = LegacyLayerVideoSink(layer: AVSampleBufferDisplayLayer(), renderer: renderer)
        let frame = try testFrame()
        let first = Task { try await sink.enqueue(frame) }
        defer { first.cancel() }
        try await renderer.requested.wait()
        let stale = try #require(renderer.notify)
        if cancel { first.cancel() } else { sink.flush() }
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(renderer.times.isEmpty && renderer.stops == 1 && renderer.notify == nil)
        #expect(renderer.flushes == (cancel ? [] : [true]))

        renderer.requested = TestEvent()
        let second = Task { try await sink.enqueue(frame) }
        defer { second.cancel() }
        try await renderer.requested.wait()
        let current = try #require(renderer.notify)
        renderer.isReady = true
        stale()
        #expect(renderer.times.isEmpty && renderer.stops == 1)
        current()
        try await second.value
        #expect(renderer.times == [.zero] && renderer.stops == 2)
    }

    @Test func flushAfterReadinessStillInvalidatesThePendingEnqueue() async throws {
        let renderer = TestLegacyVideoRenderer()
        let sink = LegacyLayerVideoSink(layer: AVSampleBufferDisplayLayer(), renderer: renderer)
        let frame = try testFrame()
        let enqueue = Task { try await sink.enqueue(frame) }
        defer { enqueue.cancel() }
        try await renderer.requested.wait()
        renderer.isReady = true
        renderer.notify?()
        sink.flush()
        await #expect(throws: CancellationError.self) { try await enqueue.value }
        #expect(renderer.times.isEmpty && renderer.stops == 1)
    }

    @Test func rendererFailureWakesBlockedEnqueue() async throws {
        let renderer = TestLegacyVideoRenderer()
        let sink = LegacyLayerVideoSink(layer: AVSampleBufferDisplayLayer(), renderer: renderer)
        let frame = try testFrame()
        let enqueue = Task { try await sink.enqueue(frame) }
        defer { enqueue.cancel() }
        try await renderer.requested.wait()
        renderer.hasFailed = true
        renderer.notify?()
        await #expect(throws: WebMDemuxer.invalid()) { try await enqueue.value }
        #expect(renderer.times.isEmpty && renderer.stops == 1 && renderer.notify == nil)
    }

    @Test func prepareWaitsForFlushAndRemovesTheDisplayedImage() async throws {
        let renderer = TestLegacyVideoRenderer()
        let sink = LegacyLayerVideoSink(layer: AVSampleBufferDisplayLayer(), renderer: renderer)
        let prepared = Task { await sink.prepare() }
        try await renderer.flushed.wait()
        let complete = try #require(renderer.flushCompletion)
        #expect(renderer.flushes == [true])
        complete()
        await prepared.value
        sink.flush()
        #expect(renderer.flushes == [true, true])
    }
}

@MainActor private final class TestLegacyVideoRenderer: LegacyVideoRendering {
    var requested = TestEvent()
    let flushed = TestEvent()
    var isReady = false
    var hasFailed = false
    var notify: (@MainActor @Sendable () -> Void)?
    var flushCompletion: (@Sendable () -> Void)?
    var times: [CMTime] = []
    var flushes: [Bool] = []
    var stops = 0

    func requestMediaData(_ notify: @escaping @MainActor @Sendable () -> Void) {
        self.notify = notify
        requested.signal()
    }

    func stopRequestingMediaData() {
        notify = nil
        stops += 1
    }

    func enqueue(_ sample: CMSampleBuffer) { times.append(sample.presentationTimeStamp) }

    func flush(removingDisplayedImage: Bool, completion: (@Sendable () -> Void)?) {
        flushes.append(removingDisplayedImage)
        flushCompletion = completion
        flushed.signal()
    }
}
