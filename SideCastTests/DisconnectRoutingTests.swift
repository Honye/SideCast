//
//  DisconnectRoutingTests.swift
//  SideCastTests
//
//  Verifies that disconnecting a receiver switches SideCast's audio output targets pointing
//  to that receiver back to the system default device.
//

#if os(macOS)
import Foundation
import Testing
@testable import SideCast

@MainActor
struct DisconnectRoutingTests {
    let defaults = UserDefaults(suiteName: "SideCastTests.\(UUID().uuidString)")!
    let macIdentity = LocalIdentity.ephemeral(name: "Mac", platform: .mac, role: .sender)
    let padIdentity = LocalIdentity.ephemeral(name: "iPad", platform: .iPad, role: .receiver)
    let phoneIdentity = LocalIdentity.ephemeral(name: "iPhone", platform: .iPhone, role: .receiver)

    func makeSender() -> SenderController {
        SenderController(identity: macIdentity, defaults: defaults)
    }

    /// Connects `receiver` to `sender` over an in-memory link, pre-trusted on both sides.
    @discardableResult
    func connect(
        _ receiver: LocalIdentity,
        to sender: SenderController,
        premium: Bool = true
    ) -> (mac: PeerSession, receiver: PeerSession, link: LoopbackLink) {
        sender.trustStore.trust(receiver.device, identityKey: receiver.publicKey)
        let receiverTrust = TrustStore(defaults: UserDefaults(suiteName: "SideCastTests.\(UUID().uuidString)")!)
        receiverTrust.trust(sender.identity.device, identityKey: sender.identity.publicKey)

        let link = LoopbackLink()
        let macSession = sender.makeSession(transport: link.a, isInitiator: true)
        macSession.expectedPeerID = receiver.device.id
        let receiverSession = PeerSession(
            identity: receiver,
            trustStore: receiverTrust,
            transport: link.b,
            isInitiator: false
        )
        macSession.start()
        receiverSession.start()
        link.drain()
        #expect(macSession.state == .ready)
        #expect(receiverSession.state == .ready)
        receiverSession.send(.premiumStatus(unlocked: premium))
        link.drain()
        return (macSession, receiverSession, link)
    }

    @Test func disconnectOnMacResetsAllAudioAndAppTargetsToDefault() {
        let sender = makeSender()
        connect(padIdentity, to: sender)
        let padID = padIdentity.device.id

        sender.allAudioTarget = .receiver(id: padID)
        sender.setTarget(.receiver(id: padID), forKey: "com.example.safari", name: "Safari")
        sender.setTarget(.receiver(id: padID), forKey: "com.example.music", name: "Music")
        sender.setVolume(0.4, forKey: "com.example.music", name: "Music")
        sender.setTarget(.receiver(id: padID), forKey: "com.example.chat", name: "Chat")
        sender.setMuted(true, forKey: "com.example.chat", name: "Chat")

        sender.disconnect(padID)

        #expect(sender.allAudioTarget == .systemDefault)
        #expect(sender.rule(forKey: "com.example.safari").target == .systemDefault)
        #expect(sender.ruleStore.rules["com.example.safari"] == nil)
        #expect(sender.rule(forKey: "com.example.music").target == .systemDefault)
        #expect(sender.rule(forKey: "com.example.music").volume == 0.4)
        #expect(sender.rule(forKey: "com.example.chat").target == .systemDefault)
        #expect(sender.rule(forKey: "com.example.chat").muted)
        #expect(sender.offlineApps.isEmpty)

        // Reset targets are persisted.
        let reloaded = SenderController(identity: macIdentity, defaults: defaults)
        #expect(reloaded.allAudioTarget == .systemDefault)
        #expect(reloaded.ruleStore.rules["com.example.safari"] == nil)
        #expect(reloaded.rule(forKey: "com.example.music").target == .systemDefault)
        #expect(reloaded.rule(forKey: "com.example.music").volume == 0.4)
    }

    @Test func disconnectOnReceiverResetsTargetsToDefault() {
        let sender = makeSender()
        let (_, padSession, link) = connect(padIdentity, to: sender)
        let padID = padIdentity.device.id

        sender.allAudioTarget = .receiver(id: padID)
        sender.setTarget(.receiver(id: padID), forKey: "com.example.music", name: "Music")

        padSession.close(reason: GoodbyeReason.userDisconnected)
        link.drain()

        #expect(sender.allAudioTarget == .systemDefault)
        #expect(sender.rule(forKey: "com.example.music").target == .systemDefault)
        #expect(sender.offlineApps.isEmpty)
    }

    @Test func unexpectedNetworkDropResetsTargetsToDefault() {
        let sender = makeSender()
        let (_, _, link) = connect(padIdentity, to: sender)
        let padID = padIdentity.device.id

        sender.allAudioTarget = .receiver(id: padID)
        sender.setTarget(.receiver(id: padID), forKey: "com.example.music", name: "Music")

        link.b.close()
        link.drain()

        #expect(sender.allAudioTarget == .systemDefault)
        #expect(sender.rule(forKey: "com.example.music").target == .systemDefault)
        #expect(sender.offlineApps.isEmpty)
    }

    @Test func reconnectingKeepsDefaultOutputInsteadOfRestoringReceiver() {
        let sender = makeSender()
        connect(padIdentity, to: sender)
        let padID = padIdentity.device.id

        sender.allAudioTarget = .receiver(id: padID)
        sender.setTarget(.receiver(id: padID), forKey: "com.example.music", name: "Music")

        sender.disconnect(padID)
        connect(padIdentity, to: sender)

        #expect(sender.allAudioTarget == .systemDefault)
        #expect(sender.rule(forKey: "com.example.music").target == .systemDefault)
    }

    @Test func disconnectingOneReceiverLeavesOtherReceiversAndLocalDevicesUntouched() {
        let sender = makeSender()
        connect(padIdentity, to: sender)
        connect(phoneIdentity, to: sender)
        let padID = padIdentity.device.id
        let phoneID = phoneIdentity.device.id

        sender.allAudioTarget = .receiver(id: phoneID)
        sender.setTarget(.receiver(id: padID), forKey: "com.example.music", name: "Music")
        sender.setTarget(.receiver(id: phoneID), forKey: "com.example.video", name: "Video")
        sender.setTarget(.device(uid: "AirPods"), forKey: "com.example.calls", name: "Calls")

        sender.disconnect(padID)

        #expect(sender.rule(forKey: "com.example.music").target == .systemDefault)
        #expect(sender.allAudioTarget == .receiver(id: phoneID))
        #expect(sender.rule(forKey: "com.example.video").target == .receiver(id: phoneID))
        #expect(sender.rule(forKey: "com.example.calls").target == .device(uid: "AirPods"))
    }

    @Test func replacingSessionDuringLinkSwitchKeepsReceiverTargets() {
        let sender = makeSender()
        let (firstSession, _, firstLink) = connect(padIdentity, to: sender)
        let padID = padIdentity.device.id

        sender.allAudioTarget = .receiver(id: padID)
        sender.setTarget(.receiver(id: padID), forKey: "com.example.music", name: "Music")

        // A second session becomes ready and replaces the first (e.g. Wi-Fi -> USB handoff).
        connect(padIdentity, to: sender)
        firstLink.drain()

        #expect(firstSession.state.isClosed)
        #expect(sender.allAudioTarget == .receiver(id: padID))
        #expect(sender.rule(forKey: "com.example.music").target == .receiver(id: padID))
    }

    @Test func processOverridesResetToDefaultWithoutInheritingParentRule() {
        let sender = makeSender()
        connect(padIdentity, to: sender)
        let padID = padIdentity.device.id

        let browserHelper = ProcessGroup(
            id: "com.example.browser#com.example.browser.helper",
            appID: "com.example.browser",
            kind: "com.example.browser.helper",
            processes: []
        )
        let editorHelper = ProcessGroup(
            id: "com.example.editor#com.example.editor.helper",
            appID: "com.example.editor",
            kind: "com.example.editor.helper",
            processes: []
        )
        let dawPlugin = ProcessGroup(
            id: "com.example.daw#com.example.daw.plugin",
            appID: "com.example.daw",
            kind: "com.example.daw.plugin",
            processes: []
        )

        // Browser routed to local device; helper routed to iPad.
        sender.setTarget(.device(uid: "AirPods"), forKey: "com.example.browser", name: "Browser")
        sender.override(browserHelper, name: "Browser · helper") { $0.target = .receiver(id: padID) }

        // Editor has no app rule; helper routed to iPad at full volume.
        sender.override(editorHelper, name: "Editor · helper") { $0.target = .receiver(id: padID) }

        // DAW routed to iPad at 50%; plugin routed to iPad at 100%.
        sender.setTarget(.receiver(id: padID), forKey: "com.example.daw", name: "DAW")
        sender.setVolume(0.5, forKey: "com.example.daw", name: "DAW")
        sender.override(dawPlugin, name: "DAW · plugin") {
            $0.target = .receiver(id: padID)
            $0.volume = 1
        }

        sender.disconnect(padID)

        #expect(sender.rule(forKey: "com.example.browser").target == .device(uid: "AirPods"))
        #expect(sender.hasOverride(browserHelper))
        #expect(sender.effectiveRule(for: browserHelper).target == .systemDefault)

        #expect(!sender.hasOverride(editorHelper))
        #expect(sender.effectiveRule(for: editorHelper).target == .systemDefault)

        #expect(sender.rule(forKey: "com.example.daw").target == .systemDefault)
        #expect(sender.rule(forKey: "com.example.daw").volume == 0.5)
        #expect(sender.hasOverride(dawPlugin))
        #expect(sender.effectiveRule(for: dawPlugin).target == .systemDefault)
        #expect(sender.effectiveRule(for: dawPlugin).volume == 1)
    }

    @Test func resetDisconnectedReceiverTargetsClearsPersistedStaleTargets() {
        let sender = makeSender()
        let padID = padIdentity.device.id
        let phoneID = phoneIdentity.device.id
        connect(phoneIdentity, to: sender)

        // Simulate stale targets persisted from an earlier run (e.g. crash) alongside a connected receiver.
        sender.allAudioTarget = .receiver(id: padID)
        sender.setTarget(.receiver(id: padID), forKey: "com.example.music", name: "Music")
        sender.setVolume(0.5, forKey: "com.example.music", name: "Music")
        sender.setTarget(.receiver(id: phoneID), forKey: "com.example.video", name: "Video")
        sender.setTarget(.device(uid: "AirPods"), forKey: "com.example.calls", name: "Calls")

        sender.resetDisconnectedReceiverTargets()

        #expect(sender.allAudioTarget == .systemDefault)
        #expect(sender.rule(forKey: "com.example.music").target == .systemDefault)
        #expect(sender.rule(forKey: "com.example.music").volume == 0.5)
        #expect(sender.rule(forKey: "com.example.video").target == .receiver(id: phoneID))
        #expect(sender.rule(forKey: "com.example.calls").target == .device(uid: "AirPods"))
    }

    @Test func stoppingSenderResetsConnectedReceiverTargetsToDefault() {
        let sender = makeSender()
        connect(padIdentity, to: sender)
        let padID = padIdentity.device.id

        sender.allAudioTarget = .receiver(id: padID)
        sender.setTarget(.receiver(id: padID), forKey: "com.example.music", name: "Music")

        sender.stop()

        #expect(sender.allAudioTarget == .systemDefault)
        #expect(sender.rule(forKey: "com.example.music").target == .systemDefault)
    }

    @Test func routerInvalidateForcesApplyWhenRoutesBecomeEmpty() {
        let router = AudioRouter()
        router.apply([], defaultDeviceUID: "BuiltInSpeakerDevice")
        #expect(!router.needsApply([], defaultDeviceUID: "BuiltInSpeakerDevice"))

        // Disconnecting the last receiver resets passthrough apps so the new route list is empty,
        // and `invalidate()` must still let `apply([])` tear down active engines and taps.
        router.invalidate()
        #expect(router.needsApply([], defaultDeviceUID: "BuiltInSpeakerDevice"))

        router.apply([], defaultDeviceUID: "BuiltInSpeakerDevice")
        #expect(!router.needsApply([], defaultDeviceUID: "BuiltInSpeakerDevice"))
    }
}
#endif
