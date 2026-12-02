//
//  ReceiverController.swift
//  SideCast
//
//  Top-level state for the receiver side (iPad / iPhone / Vision Pro, and a Mac in receive mode).
//  A receiver is connected to at most one Mac at a time (FR-CONN-10).
//

import CoreGraphics
import Foundation
import Network
import Observation
import os

/// A Mac screen being mirrored to this device (FR-SCREEN-01).
struct MirrorState: Equatable {
    /// What to call it in the UI: the mirrored display's name, or "Extended Display".
    var title: String {
        extended ? String(localized: "Extended Display") : displayName
    }

    var streamID: UInt32
    var macName: String
    var displayName: String
    /// This device is an extended display of the Mac rather than a copy (FR-SCREEN-02).
    var extended = false
    /// Known once the first picture format arrives.
    var pictureSize: CGSize?
    /// Whether the Mac can act on touch control (FR-TOUCH); nil until it says.
    var inputStatus: RemoteInputStatus?
}

@Observable
final class ReceiverController {
    let identity: LocalIdentity
    let trustStore: TrustStore
    let node: NetworkNode
    /// Devices on the same iCloud account, trusted without a pairing code (FR-CONN-05).
    let accountDirectory: AccountDeviceDirectory

    private(set) var sessions: [PeerSession] = []
    private(set) var lastError: String?
    /// SideCast's own output volume on this device, 0…1 (FR-RECV-02).
    var volume: Double = UserDefaults.standard.object(forKey: RuntimeEnvironment.profiled("receiver.volume")) as? Double ?? 1 {
        didSet {
            UserDefaults.standard.set(volume, forKey: RuntimeEnvironment.profiled("receiver.volume"))
            player.volume = Float(volume)
        }
    }
    private(set) var currentStream: StreamConfig?
    /// What the connection to the Mac runs over (FR-CONN-03).
    private(set) var link: LinkKind = .unknown
    /// The Mac screen shown here, while the Mac mirrors to this device.
    private(set) var mirror: MirrorState?
    @ObservationIgnored let mirrorRenderer = MirrorRenderer()
    /// Called when mirroring starts or stops (the Mac receiver opens / closes its window).
    @ObservationIgnored var onMirrorChanged: (() -> Void)?
    @ObservationIgnored private var videoReceiver: VideoStreamReceiver?
    @ObservationIgnored private var mirrorSessionID: UUID?
    @ObservationIgnored private var mirrorVisible = true
    /// Touches on the mirrored screen control the Mac (FR-TOUCH-05). Remembered on this device.
    var touchControlEnabled: Bool = UserDefaults.standard.object(forKey: RuntimeEnvironment.profiled("receiver.touchControl")) as? Bool ?? true {
        didSet { UserDefaults.standard.set(touchControlEnabled, forKey: RuntimeEnvironment.profiled("receiver.touchControl")) }
    }
    /// How touches move the Mac's pointer (FR-TOUCH-07). Remembered on this device.
    var touchControlMode: TouchControlMode = UserDefaults.standard.string(forKey: RuntimeEnvironment.profiled("receiver.touchMode"))
        .flatMap(TouchControlMode.init(rawValue:)) ?? .trackpad {
        didSet { UserDefaults.standard.set(touchControlMode.rawValue, forKey: RuntimeEnvironment.profiled("receiver.touchMode")) }
    }
    /// Trackpad mode: where this receiver thinks the Mac's pointer is, as a fraction of the
    /// picture. Macs that predate trackpad mode click here.
    @ObservationIgnored var trackpadCursor = CGPoint(x: 0.5, y: 0.5)
    /// SideCast Premium bought on this device (App Store).
    let store = StoreManager()

    /// Whether `hasPremium` is final yet (the App Store purchases have been read).
    var premiumStatusKnown: Bool {
#if os(macOS)
        true
#else
        store.entitlementsChecked
#endif
    }

    /// What this receiver tells the Mac. A Mac in receive mode is always treated as Premium
    /// (PRD 4, v0.5): the Mac app has no purchases.
    var hasPremium: Bool {
#if os(macOS)
        true
#else
        store.isUnlocked
#endif
    }

    @ObservationIgnored private var started = false
    @ObservationIgnored private let ring = FloatRingBuffer(capacity: 1 << 16)
    @ObservationIgnored private lazy var player = AudioPlayer(ring: ring)
    @ObservationIgnored private var audioReceiver: AudioReceiver?
    @ObservationIgnored private var audioSessionID: UUID?
#if !os(macOS)
    // Not on the Mac: a Now Playing entry there would take over the keyboard's play/pause key.
    @ObservationIgnored private let nowPlaying = NowPlayingController()
#endif
#if DEBUG
    @ObservationIgnored private var statsTimer: Timer?
#endif

    init() {
        identity = IdentityStore.loadOrCreate(role: .receiver)
        trustStore = TrustStore()
        node = NetworkNode(identity: identity)
        accountDirectory = AccountDeviceDirectory(
            store: RuntimeEnvironment.usesICloud ? ICloudKeyValueStore() : InMemoryKeyValueStore(account: .init()),
            identity: identity
        )
        trustStore.accountTrust = { [accountDirectory] device, key in accountDirectory.contains(device, identityKey: key) }
    }

    func start() {
        guard !started, !RuntimeEnvironment.isRunningTests else { return }
        started = true
        node.onIncomingConnection = { [weak self] connection in
            self?.accept(connection)
        }
        node.start()
        accountDirectory.start()
#if !os(macOS)
        nowPlaying.onDisconnect = { [weak self] in self?.disconnect() }
        store.onChange = { [weak self] in
            guard let self, self.premiumStatusKnown else { return }
            self.activeSession?.send(.premiumStatus(unlocked: self.hasPremium))
        }
        store.start()
#endif
        Log.app.info("Receiver started as \(self.identity.device.name, privacy: .public)")
    }

    /// Disconnects and stops listening, e.g. when the Mac app quits.
    func stop() {
        disconnect()
        node.stop()
    }

    // MARK: - Queries

    var senders: [DiscoveredPeer] {
        node.peers.filter { $0.device.role == .sender }
    }

    /// The connected Mac, if any.
    var activeSession: PeerSession? {
        sessions.first { $0.state == .ready }
    }

    /// A session waiting for the user to type the pairing code.
    var pairingSession: PeerSession? {
        sessions.first { $0.state == .pairingEnterCode || $0.state == .pairingVerifying }
    }

    func status(for peerID: UUID) -> LinkStatus {
        if let session = sessions.last(where: { !$0.state.isClosed && ($0.peer?.id == peerID || $0.expectedPeerID == peerID) }) {
            return session.state.linkStatus
        }
        return .available
    }

    // MARK: - Actions

    func connect(_ peer: DiscoveredPeer) {
        lastError = nil
        guard status(for: peer.id) == .available else { return }
        let session = makeSession(
            transport: NWTransport(connection: node.makeConnection(to: peer)),
            isInitiator: true
        )
        session.expectedPeerID = peer.id
        session.start()
    }

    func disconnect() {
        for session in sessions {
            session.close(reason: GoodbyeReason.userDisconnected)
        }
    }

    /// Removes trust in a Mac: it has to pair again (FR-CONN-07).
    func forget(_ peerID: UUID) {
        for session in sessions where session.peer?.id == peerID {
            session.close(reason: GoodbyeReason.userDisconnected)
        }
        trustStore.remove(id: peerID)
    }

    func submitPairingCode(_ code: String) {
        pairingSession?.submitPairingCode(code)
    }

    func cancelPairing() {
        pairingSession?.close(reason: "Pairing cancelled")
    }

    // MARK: - Sessions

    private func accept(_ connection: NWConnection) {
        makeSession(transport: NWTransport(connection: connection), isInitiator: false).start()
    }

    private func makeSession(transport: MessageTransport, isInitiator: Bool) -> PeerSession {
        let session = PeerSession(identity: identity, trustStore: trustStore, transport: transport, isInitiator: isInitiator)
        (transport as? NWTransport)?.onPathChange = { [weak self] in
            self?.refreshLink()
        }
        session.busyCheck = { [weak self] mac in
            guard let active = self?.activeSession, let current = active.peer, current.id != mac.id else { return nil }
            return current.name
        }
        session.onStateChange = { [weak self, weak session] state in
            guard let self, let session else { return }
            self.sessionChanged(session, state: state)
        }
        session.onMessage = { [weak self, weak session] message in
            guard let self, let session else { return }
            self.handle(message, from: session)
        }
        sessions.append(session)
        return session
    }

    private func sessionChanged(_ session: PeerSession, state: PeerSession.State) {
        switch state {
        case .ready:
            guard let peer = session.peer else { return }
            Log.net.info("Connected to \(peer.name, privacy: .public)")
            lastError = nil
            if sessions.contains(where: { $0 !== session && $0.state == .ready && $0.peer?.id != peer.id }) {
                // Another Mac got in first; this one has to wait.
                session.close(reason: "Busy")
                return
            }
            // Report Premium only once it's known: a device that bought it would otherwise say
            // "not bought" right after launch and could be disconnected by the Mac's limit.
            if premiumStatusKnown {
                session.send(.premiumStatus(unlocked: hasPremium))
            }
            // Move audio to the new session before closing the one it replaces.
            startAudio(for: session)
            for other in sessions where other !== session && other.state == .ready && other.peer?.id == peer.id {
                other.close(reason: "Replaced")
            }
            refreshLink()
        case .closed(let error):
            sessions.removeAll { $0 === session }
            if audioSessionID == session.id {
                stopAudio()
            }
            if mirrorSessionID == session.id {
                endMirror()
            }
            refreshLink()
            if let error, session.isInitiator || error.isFinal {
                lastError = error.userMessage
            }
        default:
            break
        }
    }

    // MARK: - Audio

    private func refreshLink() {
        let link = activeSession?.linkKind ?? .unknown
        if link != self.link { self.link = link }
    }

    private func startAudio(for session: PeerSession) {
        // The same Mac on a new link (e.g. a USB cable plugged in): keep the player running and
        // only swap the network side, so the switch is a short gap at most (FR-CONN-04).
        let sameMac = audioSessionID.flatMap { id in sessions.first { $0.id == id } }?.peer?.id == session.peer?.id
            && player.isRunning
        if sameMac {
            audioReceiver?.stop()
            audioReceiver = nil
            currentStream = nil
        } else {
            stopAudio()
        }
        guard let key = session.audioKey else { return }
        let receiver = AudioReceiver(key: key, ring: ring)
        do {
            try receiver.start { [weak session] port in
                MainActor.assumeIsolated {
                    session?.send(.receiverInfo(audioPort: port))
                }
            }
            player.volume = Float(volume)
            try player.start()
        } catch {
            Log.audio.error("Could not start audio: \(error.localizedDescription, privacy: .public)")
            lastError = String(localized: "Could not start audio playback.")
        }
        audioReceiver = receiver
        audioSessionID = session.id
#if !os(macOS)
        nowPlaying.show(macName: session.peer?.name ?? "Mac")
#endif
#if DEBUG
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let receiver = self.audioReceiver else { return }
                DebugTrace.write("rx packets=\(receiver.packetsReceived) lost=\(receiver.packetsLost) underruns=\(self.player.renderer.underruns) buffered=\(self.ring.available / 2) stream=\(self.currentStream?.codec.rawValue ?? "-") engine=\(self.player.isRunning) video=\(self.videoReceiver?.messagesReceived ?? 0) shown=\(self.mirrorRenderer.framesRendered)")
            }
        }
#endif
    }

    private func stopAudio() {
#if DEBUG
        statsTimer?.invalidate()
        statsTimer = nil
#endif
        audioReceiver?.stop()
        audioReceiver = nil
        audioSessionID = nil
        currentStream = nil
        player.stop()
#if !os(macOS)
        nowPlaying.hide()
#endif
    }

    private func handle(_ message: ControlMessage, from session: PeerSession) {
        switch message {
        case .ping(let id):
            session.send(.pong(id: id))
        case .startStream(let config):
            guard session.id == audioSessionID else { return }
            player.renderer.flush()
            player.setTargetLatency(config.codec == .opus ? .lowLatency : .highQuality)
            audioReceiver?.setStream(config)
            currentStream = config
        case .startMirroring(let request):
            startMirror(request, session: session)
        case .stopMirroring(let streamID):
            guard mirror?.streamID == streamID else { return }
            endMirror()
        case .remoteInputStatus(let streamID, let status):
            guard mirror?.streamID == streamID, session.id == mirrorSessionID else { return }
            mirror?.inputStatus = status
        case .stopStream(let streamID):
            guard session.id == audioSessionID, currentStream?.streamID == streamID else { return }
            audioReceiver?.setStream(nil)
            currentStream = nil
        default:
            Log.net.debug("Unhandled message \(String(describing: message), privacy: .public)")
        }
    }
}

// MARK: - Screen mirroring

extension ReceiverController {
    /// Touches act on the Mac: turned on here, and the Mac's SideCast supports it.
    var touchControlActive: Bool {
        touchControlEnabled && mirror != nil && mirror?.inputStatus != .unsupported
    }

    /// Sends a touch (or mouse) action on the mirrored picture to the Mac (FR-TOUCH).
    /// `relative`: trackpad mode, see `PointerEvent.relative`.
    func sendPointer(_ kind: PointerEvent.Kind, at point: CGPoint, delta: CGSize = .zero, deltaUnit: PointerEvent.DeltaUnit = .picture, relative: Bool = false) {
        guard touchControlActive, let mirror,
              let session = sessions.first(where: { $0.id == mirrorSessionID }) else {
            DebugTrace.write("pointer \(kind) dropped: active=\(touchControlActive) mirror=\(mirror != nil) session=\(mirrorSessionID.map { id in sessions.contains { $0.id == id } } ?? false)")
            return
        }
#if DEBUG
        if kind != .move { DebugTrace.write("pointer \(kind) \(point)") }
#endif
        session.send(.pointer(PointerEvent(
            streamID: mirror.streamID, kind: kind,
            x: point.x, y: point.y, dx: delta.width, dy: delta.height, deltaUnit: deltaUnit,
            relative: relative ? true : nil
        )))
    }

    /// Trackpad mode (FR-TOUCH-07): an action where the Mac's pointer is. For `move`, `delta`
    /// is how far to move it; for `scroll`, how far to scroll; both in fractions of the picture.
    func sendTrackpad(_ kind: PointerEvent.Kind, delta: CGSize = .zero) {
        if kind == .move {
            trackpadCursor = CGPoint(
                x: min(max(trackpadCursor.x + delta.width, 0), 1),
                y: min(max(trackpadCursor.y + delta.height, 0), 1)
            )
        }
        sendPointer(kind, at: trackpadCursor, delta: delta, relative: true)
    }

    /// The user stopped mirroring here (confirmed: the receiver may stop it, only the Mac starts it).
    func stopMirroring() {
        guard let mirror else { return }
        activeSession?.send(.stopMirroring(streamID: mirror.streamID))
        endMirror()
    }

    /// The mirrored screen went off / on screen, e.g. the app moved to the background
    /// (FR-SCREEN-07). The Mac pauses while hidden and sends a key frame when it's back.
    func setMirrorVisible(_ visible: Bool) {
        guard visible != mirrorVisible else { return }
        mirrorVisible = visible
        guard let mirror, let session = sessions.first(where: { $0.id == mirrorSessionID }) else { return }
        if visible {
            mirrorRenderer.reset()
        }
        session.send(.mirrorVisibility(streamID: mirror.streamID, visible: visible))
    }

    fileprivate func startMirror(_ request: MirrorRequest, session: PeerSession) {
        endMirror()
        trackpadCursor = CGPoint(x: 0.5, y: 0.5)
        guard let key = session.videoKey else { return }
        let renderer = mirrorRenderer
        renderer.reset()
        renderer.onNeedKeyframe = { [weak self, weak session] in
            guard let self, let mirror = self.mirror, self.mirrorVisible else { return }
            session?.send(.requestKeyframe(streamID: mirror.streamID))
        }
        renderer.onSize = { [weak self] size in
            self?.mirror?.pictureSize = size
        }
        let receiver = VideoStreamReceiver(key: key) { message in
            renderer.handle(message)
        }
        let maxSize = ReceiverScreen.maxPixelSize
        do {
            try receiver.start { [weak self, weak session] port in
                MainActor.assumeIsolated {
                    guard let self, let session, self.mirror?.streamID == request.streamID else { return }
                    session.send(.mirrorReady(MirrorReady(
                        streamID: request.streamID,
                        port: port,
                        maxWidth: Int(maxSize.width),
                        maxHeight: Int(maxSize.height)
                    )))
                    if !self.mirrorVisible {
                        session.send(.mirrorVisibility(streamID: request.streamID, visible: false))
                    }
                }
            }
        } catch {
            Log.net.error("Could not listen for video: \(error.localizedDescription, privacy: .public)")
            session.send(.stopMirroring(streamID: request.streamID))
            return
        }
        videoReceiver = receiver
        mirrorSessionID = session.id
        mirror = MirrorState(streamID: request.streamID, macName: session.peer?.name ?? "Mac", displayName: request.displayName, extended: request.extended)
        onMirrorChanged?()
    }

    fileprivate func endMirror() {
        guard mirror != nil || videoReceiver != nil else { return }
        videoReceiver?.stop()
        videoReceiver = nil
        mirrorSessionID = nil
        mirror = nil
        mirrorRenderer.reset()
        onMirrorChanged?()
    }
}
