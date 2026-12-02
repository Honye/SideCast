//
//  PlaybackSmoothnessTests.swift
//  SideCastTests
//
//  Simulates the network audio path end to end — encode on the "Mac", a Wi-Fi-like network with
//  jitter, stalls, bursts, loss and clock drift, then reorder, decode, the jitter ring and the
//  real playback renderer on the "iPad" — and counts audible clicks in what comes out.
//

import AudioToolbox
import Foundation
import Testing
@testable import SideCast

/// Deterministic random numbers, so a failing run can be replayed.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

struct NetworkProfile: CustomStringConvertible {
    var name: String
    /// Every packet: uniform extra delay up to this.
    var jitter: TimeInterval
    /// Average time between Wi-Fi stalls (power save, channel switches); 0 = none.
    var stallEvery: TimeInterval
    /// Stall length range; packets sent during a stall arrive together when it ends.
    var stallLength: ClosedRange<TimeInterval>
    var lossRate: Double
    /// Sender clock speed relative to the receiver, in parts per million.
    var driftPPM: Double

    var description: String { name }

    static let clean = NetworkProfile(name: "clean", jitter: 0.001, stallEvery: 0, stallLength: 0...0, lossRate: 0, driftPPM: 0)
    static let typicalWiFi = NetworkProfile(name: "typical Wi-Fi", jitter: 0.004, stallEvery: 3, stallLength: 0.02...0.06, lossRate: 0.002, driftPPM: 60)
    static let busyWiFi = NetworkProfile(name: "busy Wi-Fi", jitter: 0.008, stallEvery: 1.5, stallLength: 0.03...0.10, lossRate: 0.005, driftPPM: -80)
    static let lossOnly = NetworkProfile(name: "loss only", jitter: 0.004, stallEvery: 0, stallLength: 0...0, lossRate: 0.01, driftPPM: 0)
    static let stallsOnly = NetworkProfile(name: "stalls only", jitter: 0.004, stallEvery: 1, stallLength: 0.03...0.15, lossRate: 0, driftPPM: 0)
    static let fastSender = NetworkProfile(name: "fast sender clock", jitter: 0.004, stallEvery: 0, stallLength: 0...0, lossRate: 0, driftPPM: 1_000)
    static let slowSender = NetworkProfile(name: "slow sender clock", jitter: 0.004, stallEvery: 0, stallLength: 0...0, lossRate: 0, driftPPM: -1_000)
}

struct PlaybackResult {
    var clicks: Int
    /// Share of the output (after warm-up) that is silent.
    var silentShare: Double
    var underruns: Int
    /// Frames left in the jitter ring at the end.
    var bufferedAtEnd: Int
}

enum PlaybackSimulation {
    static let sampleRate = 48_000.0
    static let tone = 440.0
    static let amplitude: Float = 0.5

    /// Runs `duration` seconds of a 440 Hz tone through the whole path.
    static func run(
        codec: AudioCodecKind,
        network: NetworkProfile,
        ioFrames: Int,
        duration: TimeInterval = 20,
        seed: UInt64 = 1
    ) throws -> PlaybackResult {
        var random = SplitMix64(state: seed)
        let framesPerPacket = AudioWireFormat.framesPerPacket(for: codec)
        let packetDuration = Double(framesPerPacket) / sampleRate
        let encoder = try makeEncoder(for: codec)

        // Sender: encode the tone packet by packet and work out when each one arrives.
        var arrivals: [(time: TimeInterval, sequence: UInt32, payload: Data)] = []
        var stallEnd: TimeInterval = -1
        var nextStall = network.stallEvery > 0 ? Double.random(in: 0.5...(2 * network.stallEvery), using: &random) : .infinity
        var samples = [Float](repeating: 0, count: framesPerPacket * 2)
        let packetCount = Int(duration / packetDuration)
        for index in 0..<packetCount {
            for frame in 0..<framesPerPacket {
                let n = Double(index * framesPerPacket + frame)
                let value = amplitude * Float(sin(2 * .pi * tone * n / sampleRate))
                samples[2 * frame] = value
                samples[2 * frame + 1] = value
            }
            guard let payload = try samples.withUnsafeBufferPointer({ try encoder.encode($0.baseAddress!) }) else { continue }
            // The sender's clock runs at (1 + drift) of the receiver's.
            let sent = Double(index + 1) * packetDuration / (1 + network.driftPPM / 1_000_000)
            if sent >= nextStall {
                stallEnd = sent + Double.random(in: network.stallLength, using: &random)
                nextStall = sent + Double.random(in: (0.5 * network.stallEvery)...(1.5 * network.stallEvery), using: &random)
            }
            if Double.random(in: 0..<1, using: &random) < network.lossRate { continue }
            var arrival = sent + 0.002 + Double.random(in: 0...network.jitter, using: &random)
            if sent < stallEnd { arrival = max(arrival, stallEnd + Double.random(in: 0...0.002, using: &random)) }
            arrivals.append((arrival, UInt32(index), payload))
        }
        arrivals.sort { $0.time < $1.time }

        // Receiver.
        let config = StreamConfig(streamID: 1, codec: codec, sampleRate: sampleRate, channels: 2, framesPerPacket: framesPerPacket)
        let ring = FloatRingBuffer(capacity: 1 << 16)
        let input = ReceivedAudioInput(ring: ring)
        try input.configure(config)
        let renderer = PlaybackRenderer(ring: ring)
        renderer.setTargetLatency(codec == .opus ? .lowLatency : .highQuality)

        let bufferList = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(bufferList.unsafeMutablePointer) }
        let left = UnsafeMutablePointer<Float>.allocate(capacity: ioFrames)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: ioFrames)
        defer { left.deallocate(); right.deallocate() }
        for (index, pointer) in [left, right].enumerated() {
            bufferList[index] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(ioFrames * 4), mData: pointer)
        }

        var output: [Float] = []
        output.reserveCapacity(Int(duration * sampleRate) + ioFrames)
        var next = 0
        let callbacks = Int(duration * sampleRate) / ioFrames
        for callback in 0..<callbacks {
            let now = Double(callback * ioFrames) / sampleRate
            while next < arrivals.count, arrivals[next].time <= now {
                input.receive(sequence: arrivals[next].sequence, payload: arrivals[next].payload)
                next += 1
            }
            renderer.render(frameCount: ioFrames, bufferList: bufferList.unsafeMutablePointer)
            output.append(contentsOf: UnsafeBufferPointer(start: left, count: ioFrames))
        }

        // A clean 440 Hz tone at this level changes its slope by at most ~0.002 per sample; a
        // jump to or from silence, or a splice, shows up as a much bigger kink.
        let warmUp = Int(sampleRate)
        var clicks = 0
        var lastClick = -1_000
        var silent = 0
        for n in max(2, warmUp)..<output.count {
            let kink = abs(output[n] - 2 * output[n - 1] + output[n - 2])
            if kink > 0.02 {
                if n - lastClick > 48 { clicks += 1 } // one click per ~1 ms
                lastClick = n
            }
            if abs(output[n]) < 1e-4 && abs(output[n - 1]) < 1e-4 { silent += 1 }
        }
        let measured = max(1, output.count - warmUp)
        return PlaybackResult(clicks: clicks, silentShare: Double(silent) / Double(measured), underruns: renderer.underruns, bufferedAtEnd: ring.available / 2)
    }
}

@Suite(.serialized)
struct PlaybackSmoothnessTests {
    static let cases: [(AudioCodecKind, Int)] = [(.pcm24, 256), (.pcm24, 1024), (.opus, 256), (.opus, 1024)]

    /// Lost packets, Wi-Fi stalls with bursts afterwards, and clock drift in either direction must
    /// never put a hard jump in the waveform (heard as crackling). Before the fix: up to 560
    /// clicks in 20 s.
    @Test(arguments: [NetworkProfile.clean, .typicalWiFi, .busyWiFi, .lossOnly, .stallsOnly, .fastSender, .slowSender])
    func noClicks(network: NetworkProfile) throws {
        for (codec, ioFrames) in Self.cases {
            let result = try PlaybackSimulation.run(codec: codec, network: network, ioFrames: ioFrames)
            #expect(result.clicks == 0, "\(network) \(codec) io=\(ioFrames): \(result.clicks) clicks")
        }
    }

    @Test func cleanNetworkPlaysWithoutGaps() throws {
        for (codec, ioFrames) in Self.cases {
            let result = try PlaybackSimulation.run(codec: codec, network: .clean, ioFrames: ioFrames)
            #expect(result.underruns == 0)
            #expect(result.silentShare == 0)
        }
    }

    /// A Mac clock running fast builds up a backlog; it must be played off (slightly faster)
    /// rather than grow, without clicks.
    @Test func backlogFromAFastSenderIsPlayedOff() throws {
        for codec in [AudioCodecKind.pcm24, .opus] {
            let result = try PlaybackSimulation.run(codec: codec, network: .fastSender, ioFrames: 512, duration: 60)
            let target = codec == .opus ? 1_200 : 5_760
            #expect(result.bufferedAtEnd < target + target / 2 + 480 + 512 + AudioWireFormat.framesPerPacket(for: codec))
            #expect(result.clicks == 0)
        }
    }

    @Test func resamplingStepsEvenlyAcrossCalls() {
        // 260 input frames → 256 output frames: first matches, steps are even.
        let input = (0..<260).flatMap { [Float($0), Float($0)] }
        var output = [Float](repeating: 0, count: 512)
        input.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { PlaybackRenderer.resample(source.baseAddress!, frames: 260, into: $0.baseAddress!, frames: 256) }
        }
        #expect(output[0] == 0)
        let step = Float(260) / 256
        for frame in 1..<256 {
            #expect(abs(output[2 * frame] - Float(frame) * step) < 1e-3)
        }
        // The next call starts at input frame 260, one step after the last output.
        #expect(abs((Float(260) - output[2 * 255]) - step) < 1e-3)
    }
}
