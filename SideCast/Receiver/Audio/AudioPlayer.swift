//
//  AudioPlayer.swift
//  SideCast
//
//  Plays the jitter buffer through AVAudioEngine. Keeps running (with silence) for as long as a
//  Mac is connected, which also keeps the app alive in the background (FR-RECV-03). On a Mac in
//  receive mode it plays to the Mac's current output device.
//

import AVFoundation
import Foundation
import os
import Atomics

/// Real-time side: pulls from the ring with buffering and drift handling.
///
/// Nothing is ever cut hard, since every jump in the waveform is heard as a click: playback fades
/// out when the ring is about to run dry and fades in when it resumes, and a backlog is worked
/// off by playing very slightly faster (≤ 1.6 %) rather than by skipping samples.
nonisolated final class PlaybackRenderer: @unchecked Sendable {
    static let maxFrames = 8_192
    /// 2 ms at 48 kHz.
    static let fadeFrames = 96

    let ring: FloatRingBuffer
    /// Frames to buffer before starting, and to aim for while playing.
    let targetFrames = ManagedAtomic<Int>(2_400)
    /// Times playback ran dry and had to buffer again.
    private let underrunCount = ManagedAtomic<Int>(0)
    /// Set from another thread to discard what's buffered (a new stream); done on the render thread,
    /// the ring's only reader.
    private let flushRequested = ManagedAtomic<Bool>(false)
    private var buffering = true
    private var catchingUp = false
    private var fadeInDone = 0
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames * 2)
    private let stretch = UnsafeMutablePointer<Float>.allocate(capacity: (maxFrames + maxFrames / 64 + 1) * 2)

    init(ring: FloatRingBuffer) {
        self.ring = ring
    }

    deinit {
        scratch.deallocate()
        stretch.deallocate()
    }

    var underruns: Int { underrunCount.load(ordering: .relaxed) }

    func setTargetLatency(_ mode: AudioMode) {
        // Low latency: ~25 ms of buffer; high quality: ~120 ms to absorb Wi-Fi jitter.
        targetFrames.store(mode == .lowLatency ? 1_200 : 5_760, ordering: .relaxed)
    }

    /// Thread-safe: drops what's buffered and starts buffering again.
    func flush() {
        flushRequested.store(true, ordering: .releasing)
    }

    func render(frameCount: Int, bufferList: UnsafeMutablePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        let frames = min(frameCount, Self.maxFrames)
        let target = targetFrames.load(ordering: .relaxed)
        let fade = Self.fadeFrames

        if flushRequested.exchange(false, ordering: .acquiring) {
            ring.skip(ring.available)
            buffering = true
            catchingUp = false
        }
        let available = ring.available / 2
        if buffering && available >= target {
            buffering = false
            fadeInDone = 0
        }

        var got = 0
        if !buffering {
            if available < frames + fade {
                // About to run dry: play what's left (at most this callback's worth), fading it
                // out, then buffer again.
                got = ring.read(into: scratch, count: min(available, frames) * 2) / 2
                rampOut(frames: got)
                buffering = true
                catchingUp = false
                underrunCount.wrappingIncrement(ordering: .relaxed)
            } else {
                // A backlog (clock drift, or a burst after a stall) is played off slightly faster,
                // with hysteresis so the speed doesn't flutter.
                let excess = available - frames - target
                if excess > target / 2 + 480 {
                    catchingUp = true
                } else if excess <= target / 4 {
                    catchingUp = false
                }
                if catchingUp {
                    let extra = max(1, frames / 64)
                    let read = ring.read(into: stretch, count: (frames + extra) * 2) / 2
                    Self.resample(stretch, frames: read, into: scratch, frames: frames)
                } else {
                    _ = ring.read(into: scratch, count: frames * 2)
                }
                got = frames
            }
            if fadeInDone < fade {
                let count = min(got, fade - fadeInDone)
                for frame in 0..<count {
                    let gain = Float(fadeInDone + frame + 1) / Float(fade + 1)
                    scratch[2 * frame] *= gain
                    scratch[2 * frame + 1] *= gain
                }
                fadeInDone += count
            }
        }

        for index in 0..<buffers.count {
            guard let data = buffers[index].mData?.assumingMemoryBound(to: Float.self) else { continue }
            let channel = min(index, 1)
            for frame in 0..<frameCount {
                data[frame] = frame < got ? scratch[frame * 2 + channel] : 0
            }
        }
    }

    /// Fades the end of the `frames` in `scratch` down to silence.
    private func rampOut(frames: Int) {
        let count = min(frames, Self.fadeFrames)
        let start = frames - count
        for offset in 0..<count {
            let gain = Float(count - offset) / Float(count + 1)
            scratch[2 * (start + offset)] *= gain
            scratch[2 * (start + offset) + 1] *= gain
        }
    }

    /// Linear-interpolation resampling of interleaved stereo from `inFrames` to `outFrames`,
    /// stepping `inFrames / outFrames` input frames per output frame so the next call continues
    /// seamlessly from the following input frame.
    static func resample(
        _ input: UnsafePointer<Float>, frames inFrames: Int,
        into output: UnsafeMutablePointer<Float>, frames outFrames: Int
    ) {
        guard inFrames > 1, outFrames > 0 else { return }
        let step = Float(inFrames) / Float(outFrames)
        for frame in 0..<outFrames {
            let position = Float(frame) * step
            let index = min(Int(position), inFrames - 2)
            let t = position - Float(index)
            for channel in 0..<2 {
                let a = input[2 * index + channel]
                let b = input[2 * (index + 1) + channel]
                output[2 * frame + channel] = a + (b - a) * t
            }
        }
    }
}

final class AudioPlayer {
    let renderer: PlaybackRenderer
    private let engine = AVAudioEngine()
    private var source: AVAudioSourceNode?
    private(set) var isRunning = false
    private var interruptionObserver: NSObjectProtocol?

    var volume: Float = 1 {
        didSet { engine.mainMixerNode.outputVolume = volume }
    }

    init(ring: FloatRingBuffer) {
        renderer = PlaybackRenderer(ring: ring)
    }

    func setTargetLatency(_ mode: AudioMode) {
        renderer.setTargetLatency(mode)
    }

    func start() throws {
        guard !isRunning else { return }
#if !os(macOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default)
        try session.setPreferredIOBufferDuration(0.005)
        try session.setActive(true)
#endif

        let format = AVAudioFormat(standardFormatWithSampleRate: AudioWireFormat.sampleRate, channels: 2)!
        let renderer = self.renderer
        let source = AVAudioSourceNode(format: format) { _, _, frameCount, bufferList in
            renderer.render(frameCount: Int(frameCount), bufferList: bufferList)
            return noErr
        }
        engine.attach(source)
        if #available(iOS 27, macOS 27, visionOS 27, *) {
            try engine.connectNode(source, to: engine.mainMixerNode, format: format)
        } else {
            engine.connect(source, to: engine.mainMixerNode, format: format)
        }
        engine.mainMixerNode.outputVolume = volume
        try engine.start()
        self.source = source
        isRunning = true
#if !os(macOS)
        observeInterruptions(of: session)
#endif
    }

#if !os(macOS)
    /// After an interruption (e.g. a phone call) resume when the system recommends it.
    private func observeInterruptions(of session: AVAudioSession) {
        if #available(iOS 27, visionOS 27, *) {
            interruptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.resumptionRecommendationNotification,
                object: session,
                queue: .main
            ) { [weak self] notification in
                guard let context = notification.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext,
                      context.recommendation == .shouldResume else { return }
                MainActor.assumeIsolated { self?.resumeAfterInterruption() }
            }
        } else {
            // Before iOS 27: the end of an interruption carries the "should resume" option.
            interruptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: session,
                queue: .main
            ) { [weak self] notification in
                guard let info = notification.userInfo,
                      let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                      AVAudioSession.InterruptionType(rawValue: rawType) == .ended,
                      let rawOptions = info[AVAudioSessionInterruptionOptionKey] as? UInt,
                      AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume)
                else { return }
                MainActor.assumeIsolated { self?.resumeAfterInterruption() }
            }
        }
    }

    private func resumeAfterInterruption() {
        guard isRunning else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        try? engine.start()
    }
#endif

    func stop() {
        guard isRunning else { return }
        engine.stop()
        if let source {
            engine.detach(source)
        }
        source = nil
        isRunning = false
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
#if !os(macOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
#endif
    }
}
