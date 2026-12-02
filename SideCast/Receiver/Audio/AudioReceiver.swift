//
//  AudioReceiver.swift
//  SideCast
//
//  Receives encrypted audio datagrams from the Mac, decodes them and feeds the jitter buffer.
//

import CryptoKit
import Foundation
import Network
import os

nonisolated final class AudioReceiver: @unchecked Sendable {
    let ring: FloatRingBuffer

    private let key: SymmetricKey
    private let queue = DispatchQueue(label: "SideCast.receive", qos: .userInteractive)
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var config: StreamConfig?
    private let input: ReceivedAudioInput
    var packetsReceived: Int { input.packetsReceived }
    var packetsLost: Int { input.packetsLost }

    init(key: SymmetricKey, ring: FloatRingBuffer) {
        self.key = key
        self.ring = ring
        input = ReceivedAudioInput(ring: ring)
    }

    /// Starts listening; `onReady` gets the UDP port on the main queue.
    func start(onReady: @escaping @Sendable (UInt16) -> Void) throws {
        let parameters = NWParameters.udp
        parameters.includePeerToPeer = true
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connections.append(connection)
            connection.start(queue: self.queue)
            self.receive(on: connection)
        }
        listener.stateUpdateHandler = { state in
            if case .ready = state, let port = listener.port?.rawValue {
                DispatchQueue.main.async { onReady(port) }
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        queue.async { [self] in
            listener?.cancel()
            listener = nil
            connections.forEach { $0.cancel() }
            connections = []
        }
    }

    /// Switches to a new stream (or none).
    func setStream(_ config: StreamConfig?) {
        queue.async { [self] in
            self.config = config
            if let config {
                do {
                    try input.configure(config)
                } catch {
                    self.config = nil
                    Log.audio.error("No decoder for \(config.codec.rawValue, privacy: .public): \(String(describing: error), privacy: .public)")
                }
            }
        }
    }

    private func receive(on connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data {
                self.handle(data)
            }
            if error == nil {
                self.receive(on: connection)
            }
        }
    }

    private func handle(_ datagram: Data) {
        guard let config,
              let (header, payload) = try? AudioPacket.open(datagram, key: key),
              header.streamID == config.streamID, header.codec == config.codec else { return }
        input.receive(sequence: header.sequence, payload: payload)
    }
}

/// Turns the packets of one stream into samples in the jitter ring: puts them back in order,
/// decodes them and fills packets that never came. The producer side of the ring.
///
/// Silence is never spliced in hard: the newest `fadeFrames` of audio are held back, so before a
/// gap they can be faded out, and the first packet after a gap fades in.
nonisolated final class ReceivedAudioInput {
    /// 2 ms at 48 kHz.
    static let fadeFrames = 96
    private static let maxDecodedFrames = 4_096

    let ring: FloatRingBuffer
    private var config: StreamConfig?
    private var decoder: AudioPacketDecoder?
    private var reorder = PacketReorderBuffer<Data>(maxHeld: 4)
    /// Held-back audio followed by the newest decoded packet, interleaved stereo.
    private var staging = [Float](repeating: 0, count: (maxDecodedFrames + fadeFrames) * 2)
    private var heldFrames = 0
    private var fadeInNext = true
    private(set) var packetsReceived = 0
    private(set) var packetsLost = 0

    init(ring: FloatRingBuffer) {
        self.ring = ring
    }

    /// Starts a new stream.
    func configure(_ config: StreamConfig) throws {
        decoder = try makeDecoder(for: config.codec)
        self.config = config
        reorder = PacketReorderBuffer(maxHeld: PacketReorderBuffer<Data>.maxHeld(framesPerPacket: config.framesPerPacket))
        heldFrames = 0
        fadeInNext = true
    }

    func receive(sequence: UInt32, payload: Data) {
        guard let config else { return }
        packetsReceived += 1
        // Packets that arrive a little out of order are put back in order (test report,
        // 2026-11-25); only packets that never come are replaced with silence.
        for output in reorder.insert(sequence: sequence, payload: payload) {
            switch output {
            case .packet(let payload):
                play(payload)
            case .missing(let lost):
                packetsLost += lost
                fillGap(frames: min(lost * config.framesPerPacket, 4_800)) // at most 100 ms
            }
        }
    }

    private func play(_ payload: Data) {
        guard let decoder else { return }
        let fade = Self.fadeFrames
        staging.withUnsafeMutableBufferPointer { buffer in
            let base = buffer.baseAddress!
            let decoded = base + heldFrames * 2
            let frames = (try? decoder.decode(payload, into: decoded, maxFrames: Self.maxDecodedFrames)) ?? 0
            guard frames > 0 else { return }
            if fadeInNext {
                Self.ramp(decoded, frames: min(fade, frames), rising: true)
                fadeInNext = false
            }
            // Write all but the newest `fade` frames; those stay held for a possible fade-out.
            let total = heldFrames + frames
            let ready = max(0, total - fade)
            _ = ring.write(base, count: ready * 2)
            heldFrames = total - ready
            if ready > 0 {
                // The regions can overlap when a packet is shorter than the held tail.
                memmove(base, base + ready * 2, heldFrames * 2 * MemoryLayout<Float>.stride)
            }
        }
    }

    private func fillGap(frames: Int) {
        staging.withUnsafeMutableBufferPointer { buffer in
            Self.ramp(buffer.baseAddress!, frames: heldFrames, rising: false)
            _ = ring.write(buffer.baseAddress!, count: heldFrames * 2)
        }
        heldFrames = 0
        ring.writeSilence(count: frames * 2)
        fadeInNext = true
    }

    /// Fades interleaved stereo in (0 → 1) or out (1 → 0) over `frames`.
    static func ramp(_ samples: UnsafeMutablePointer<Float>, frames: Int, rising: Bool) {
        guard frames > 0 else { return }
        for frame in 0..<frames {
            let step = Float(frame + 1) / Float(frames + 1)
            let gain = rising ? step : 1 - step
            samples[2 * frame] *= gain
            samples[2 * frame + 1] *= gain
        }
    }
}
