import CoreMedia
import CoreVideo
import Foundation
import os
@preconcurrency import ScreenCaptureKit

/// Captures exactly one selected window with ScreenCaptureKit.
///
/// Uses a window-specific content filter (never a display), no cursor and no
/// audio. The sample callback only parses metadata, swaps the newest pixel
/// buffer into a ``LatestFrameStore`` and forwards a ``CapturedSample``; it
/// returns immediately.
public final class WindowCaptureService: NSObject, CaptureStreamControlling, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public static let maximumLongEdge: UInt32 = 1600
    public static let maximumFramesPerSecond: Int32 = 15
    public static let queueDepth = 3

    private let window: SCWindow
    private let clock: SessionClock
    private let frames: LatestFrameStore
    private let onSample: @Sendable (CapturedSample) -> Void
    private let onStop: @Sendable () -> Void
    private let sampleQueue = DispatchQueue(label: "swoop.capture.samples", qos: .userInteractive)
    private let streams = NativeStreamLifecycle<SCStream>()
    /// Mutated only inside `streams.ifCurrent`, which serializes access.
    private var sequence: UInt64 = 0
    /// Keeps capture times monotonic across display-time fallbacks. Same serialization.
    private var timeline = CaptureTimeline()
    /// Remember the requested size even when the stream is idle.
    private let output = OSAllocatedUnfairLock(initialState: CaptureOutputState())

    /// - Parameters:
    ///   - onSample: Called on the capture queue for every sample. Must return promptly.
    ///   - onStop: Called if the system stops the stream (window closed, permission revoked).
    public init(window: SCWindow, clock: SessionClock, frames: LatestFrameStore, onSample: @escaping @Sendable (CapturedSample) -> Void, onStop: @escaping @Sendable () -> Void) {
        self.window = window
        self.clock = clock
        self.frames = frames
        self.onSample = onSample
        self.onStop = onStop
    }

    /// Stream configuration for a window: at most 1600 px on the long edge,
    /// never upscaled, 15 FPS, queue depth 3, no cursor, no audio, sRGB and
    /// no window shadow (so the content fills the configured output).
    public static func configuration(windowSize: CGSize, scale: CGFloat) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        let size = (try? CoreEngine.recommendedCaptureSize(windowSize: windowSize, scale: scale, maxLongEdge: maximumLongEdge)) ?? (width: 1, height: 1)
        configuration.width = Int(size.width)
        configuration.height = Int(size.height)
        configuration.ignoreShadowsSingleWindow = true
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: maximumFramesPerSecond)
        configuration.queueDepth = queueDepth
        configuration.showsCursor = false
        configuration.capturesAudio = false
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        // Frames may be prepared as window images, which are tagged sRGB.
        configuration.colorSpaceName = CGColorSpace.sRGB
        // Scale only to shrink an oversized window. At native size the system
        // must not stretch content into the output (for example while a
        // shrinking window waits for its reconfiguration).
        configuration.scalesToFit = max(windowSize.width, windowSize.height) * scale > CGFloat(maximumLongEdge)
        configuration.preservesAspectRatio = true
        return configuration
    }

    public func startCapture() async throws {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let requested = output.withLock { $0.requested }
        let configuration = Self.configuration(windowSize: requested?.size ?? window.frame.size,
                                               scale: requested?.scale ?? CGFloat(filter.pointPixelScale))
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        // Stop during the suspended start makes this throw CancellationError
        // after the stream it started was stopped.
        try await streams.start(stream, start: { try await $0.startCapture() }, stop: { try? await $0.stopCapture() })
    }

    public func stopCapture() async {
        let stream = streams.detach()
        // Release first: callbacks from the detached stream can no longer write buffers.
        frames.releaseAll()
        if let stream {
            try? await stream.stopCapture()
        }
    }

    /// Reconfigures the output after the window was resized or moved to a
    /// display with another scale. Samples delivered after the new
    /// configuration applied carry the returned output generation.
    public func updateOutput(windowSize: CGSize, scale: CGFloat) async -> UInt64? {
        let configuration = Self.configuration(windowSize: windowSize, scale: scale)
        if let stream = streams.current {
            do {
                try await stream.updateConfiguration(configuration)
            } catch {
                if streams.current != nil { return nil }
            }
            // A replacement may have started with the previous configuration.
            if let current = streams.current, current !== stream { return nil }
        }
        // A sample rendered during the await may still use the old configuration.
        // Publish the completion time and expected dimensions in one transaction.
        let width = configuration.width
        let height = configuration.height
        return output.withLock { state in
            state.requested = (windowSize, scale)
            state.appliedAt = mach_absolute_time()
            state.width = width
            state.height = height
            state.generation += 1
            return state.generation
        }
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        let receivedAt = mach_absolute_time()
        guard type == .screen, sampleBuffer.isValid,
              let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let attachments = attachmentsArray.first
        else { return }
        let imageBuffer = sampleBuffer.imageBuffer
        let width = imageBuffer.map(CVPixelBufferGetWidth) ?? 0
        let height = imageBuffer.map(CVPixelBufferGetHeight) ?? 0
        guard let metadata = CaptureMetadataParser.parse(attachments, pixelWidth: width, pixelHeight: height) else { return }
        // Callback delivery can lag behind configuration completion. Check the
        // original display time before assigning a generation or retaining pixels.
        let outputGeneration = output.withLock { $0.generation(for: metadata.displayTime, width: width, height: height) }
        // Keep discontinuities visible to the core. Silently dropping a complete
        // frame could make the next relative update miss changes.
        let status: FrameStatus = metadata.status == .complete && outputGeneration == nil ? .blank : metadata.status
        let candidateTime = metadata.displayTime.map { clock.relative(machAbsoluteTime: $0) } ?? clock.now()
        // Only the current stream may number samples, time them and store pixels.
        let accepted: (sequence: UInt64, time: UInt64, generation: UInt64)? = streams.ifCurrent(stream) {
            sequence += 1
            if status == .complete, width > 0, height > 0, let imageBuffer {
                let presented = Self.trustedPresentationTime(sampleBuffer.presentationTimeStamp, displayTime: metadata.displayTime,
                                                             receivedAt: receivedAt)
                frames.replacePending(sequence: sequence, buffer: imageBuffer, presentationTime: presented)
            }
            return (sequence, timeline.next(candidateTime), outputGeneration ?? 0)
        }
        guard let accepted else { return }
        onSample(CapturedSample(
            sequence: accepted.sequence,
            captureTime: accepted.time,
            status: status,
            pixelWidth: UInt32(clamping: width),
            pixelHeight: UInt32(clamping: height),
            contentRect: metadata.contentRect,
            dirtyRects: metadata.dirtyRects,
            outputGeneration: accepted.generation
        ))
    }

    /// Longest disagreement between a sample's presentation time and its
    /// display time that still counts as one host timebase.
    static let presentationTolerance: UInt64 = 1_000_000_000

    /// A sample's presentation time in `mach_absolute_time` units, or nil
    /// unless it is a numeric host-clock time no later than the callback that
    /// delivered it and, when ScreenCaptureKit reported a display time, within
    /// ``presentationTolerance`` of it. Callback timing alone never stands in.
    static func trustedPresentationTime(_ time: CMTime, displayTime: UInt64?, receivedAt: UInt64) -> UInt64? {
        guard time.isNumeric, time.value > 0, time.timescale > 0 else { return nil }
        let host = CMClockConvertHostTimeToSystemUnits(time)
        guard host > 0, host <= receivedAt else { return nil }
        if let displayTime {
            let tolerance = SessionClock.machUnits(nanoseconds: presentationTolerance)
            guard (host > displayTime ? host - displayTime : displayTime - host) <= tolerance else { return nil }
        }
        return host
    }

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        // An old stream's error must not end a replacement.
        guard streams.detach(ifCurrent: stream) else { return }
        frames.releaseAll()
        onStop()
    }
}

struct CaptureOutputState: Sendable {
    var requested: (size: CGSize, scale: CGFloat)?
    var generation: UInt64 = 0
    var appliedAt: UInt64?
    var width = 0
    var height = 0

    func generation(for displayTime: UInt64?, width: Int, height: Int) -> UInt64? {
        guard let appliedAt else { return generation }
        guard let displayTime, displayTime > appliedAt,
              self.width == width, self.height == height else { return nil }
        return generation
    }
}
