//
//  AgentRemoteTests.swift
//  Lamp BibleTests
//
//  The phone's own part of following a Mac's chats. The protocol, the
//  connection machine and the chat view are core's, tested there against the
//  Mac's host; these cover what the phone keeps on top: the paired Macs in its
//  memory as core's connection asks, the message on its way, and the words.
//

import CloudKit
import LampCore
import XCTest
@testable import Lamp_Bible

final class AgentRemoteTests: XCTestCase {
    final class InMemorySecrets: PresenterSecretStorage {
        var items: [String: Data] = [:]
        func load() -> [String: Data] { items }
        func save(_ data: Data, for id: String) { items[id] = data }
        func delete(_ id: String) { items[id] = nil }
    }

    /// The Mac's side of one connection, made from core's handshake.
    private final class FakeHost {
        let secret = LampAgentRemoteHandshake.generateHostSecret()
        var paired: [LampAgentRemoteDeviceCredential] = []
        var pairingCode: String? = "ABCDEFGHJKLMNPQR"
        var start: LampAgentRemoteHandshake.HostStart!
        var channel: LampAgentRemoteSecureChannel?
        var buffer = Data()

        func open() throws -> Data {
            channel = nil
            buffer = Data()
            start = LampAgentRemoteHandshake.hostStart(hostSecret: secret)
            return try LampAgentRemoteFraming.encode(start.hello)
        }

        /// The reply to the device's bytes, or nil where the host would close.
        func take(_ data: Data) throws -> Data? {
            buffer.append(data)
            guard channel == nil else { return Data() }
            guard let auth = try LampAgentRemoteFraming.decode(LampAgentRemoteAuth.self, from: &buffer) else { return Data() }
            var candidates = paired.compactMap(LampAgentRemoteCredential.device)
            if let pairingCode, let pairing = LampAgentRemoteCredential.pairing(code: pairingCode) {
                candidates.append(pairing)
            }
            guard let (credential, channel) = try? LampAgentRemoteHandshake.accept(auth, start: start, candidates: candidates) else {
                return nil
            }
            self.channel = channel
            if credential.kind == .pairing {
                let minted = LampAgentRemoteDeviceCredential.generate()
                paired.append(minted)
                pairingCode = nil
                return try channel.seal(.accepted(pairing: minted, hostSecret: secret))
            }
            return try channel.seal(.accepted())
        }
    }

    private var memory: AgentRemoteMemory!
    private var host: FakeHost!

    override func setUp() {
        memory = AgentRemoteMemory(storage: InMemorySecrets())
        host = FakeHost()
    }

    private func connection() -> LampAgentRemoteDeviceConnection {
        LampAgentRemoteDeviceConnection(remembered: memory.hosts, hostName: "Study Mac", clientName: "iPhone")
    }

    private func sent(_ effects: [LampAgentRemoteDeviceConnection.Effect]) -> Data {
        effects.reduce(into: Data()) { data, effect in
            if case let .send(bytes) = effect { data.append(bytes) }
        }
    }

    /// What the client does with core's remember and forget.
    private func keep(_ effects: [LampAgentRemoteDeviceConnection.Effect]) {
        for effect in effects {
            if case let .remember(remembered) = effect { memory.remember(remembered) }

        }
    }

    private func pair() throws {
        var device = connection()
        keep(device.receive(try host.open()))
        let accepted = try XCTUnwrap(host.take(sent(device.pair(code: "ABCDEFGHJKLMNPQR"))))
        keep(device.receive(accepted))
    }

    // MARK: - Memory

    /// Addresses a Mac is reached at, as over Tailscale: kept on this
    /// device, tied to the Mac once it answers, and gone when it's forgotten.
    @MainActor
    func testAddressesAreKeptAndTiedToTheirMac() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "agent-remote-addresses-\(UUID().uuidString)"))
        let book = AgentRemoteAddressBook(defaults: defaults)
        let tailnet = try XCTUnwrap(LampAgentRemoteAddress.parse("100.90.115.76"))
        let fallback = try XCTUnwrap(LampAgentRemoteAddress.parse("[fd7a:115c:a1e0::9c01:734c]:50192"))
        book.keep(tailnet)
        book.keep(fallback, name: "Study Mac", pairing: "pairing-a")
        book.keep(tailnet, name: "Study Mac", pairing: "pairing-a")
        XCTAssertEqual(book.entries.map(\.text), [tailnet.text, fallback.text])
        XCTAssertEqual(book.entries.first?.name, "Study Mac", "what's learned of an address is added to it")
        XCTAssertEqual(book.entries.map(\.address), [tailnet, fallback])

        // The client lists them after the Macs Bonjour finds, by the Mac's name.
        let client = AgentRemoteClient(memory: AgentRemoteMemory(storage: InMemorySecrets()), addressBook: book)
        XCTAssertEqual(client.hosts.map(\.name), ["Study Mac", "Study Mac"])
        XCTAssertEqual(client.hosts.compactMap(\.address), [tailnet, fallback])
        XCTAssertFalse(client.connect(toAddress: "https://example.com"), "not an address")

        // Bonjour's name for the Mac noted; a new pairing takes the addresses.
        book.found(pairing: "pairing-a", bonjourName: "Lamp Bible on Study Mac")
        XCTAssertEqual(book.entries.map(\.bonjourName), ["Lamp Bible on Study Mac", "Lamp Bible on Study Mac"])
        book.repoint(from: ["pairing-a"], to: "pairing-b")
        XCTAssertEqual(book.entries.map(\.pairing), ["pairing-b", "pairing-b"])
        // No secret kept in preferences.
        let stored = try XCTUnwrap(defaults.data(forKey: "agentRemote.addresses"))
        XCTAssertFalse(String(decoding: stored, as: UTF8.self).contains("ecret"))
        book.forget(pairing: "pairing-b")
        XCTAssertTrue(book.entries.isEmpty)
    }

    /// A pairing code carries the Mac's addresses, which the phone keeps.
    func testAPairingCodeCarriesItsMacsAddresses() throws {
        let tailnet = try XCTUnwrap(LampAgentRemoteAddress.parse("100.90.115.76"))
        let payload = try XCTUnwrap(LampAgentRemoteHandshake.qrPayload(for: "ABCDEFGHJKLMNPQR", addresses: [tailnet]))
        XCTAssertNotNil(LampAgentRemoteHandshake.code(fromQRPayload: payload))
        XCTAssertEqual(LampAgentRemoteHandshake.addresses(fromQRPayload: payload), [tailnet])
    }

    /// A reply is read as prose, as the writing's editor reads it: its
    /// blocks laid out, a soft wrap joined, and no Markdown left showing.
    func testAReplyIsLaidOutAsItsMarkdownSays() {
        let reply = "## Summary\nJohn 3 turns on a\nsingle word.\n\n- **born again**\n- born *from above*\n\n> Unless one is born\n\n```\nlet x = 1\n```\n\nSee [verse 3](lampbible://verse/43003003)."
        let drawn = AgentRemotePanel.reply(reply, toolText: LampToolText(size: 16, typeface: "sans", lineSpacing: 4)).string
        XCTAssertEqual(drawn, "Summary\n\nJohn 3 turns on a single word.\n\n•\tborn again\n•\tborn from above\n\nUnless one is born\n\nlet x = 1\n\nSee verse 3.")
    }

    /// The Mac's agent links its files by the Mac's paths, which this device
    /// can't open: a writing's documents are drawn as the Mac's chat draws
    /// them, as inert markers, and any other Mac path is no link at all
    /// (core WritingChatLinksPlan.md).
    func testAMacFileLinkIsDrawnAsTheMacDrawsItAndOpensNothing() {
        let workspace = "file:///Users/someone/Library/Application%20Support/Lamp%20Bible/Library/AgentWorkspaces/Writing/w-1"
        let reply = "Applied in [draft.md](\(workspace)/draft.md). Trimmed ([L36](\(workspace)/draft.md#L36)), "
            + "kept [the outline](\(workspace)/outline.md), and read [a.md](\(workspace)/context/a.md). "
            + "See [L40](draft.md#L40) and [my notes](my%20notes.md). [Call](tel:5551234), [elsewhere](file://otherhost/x.md)."
        let toolText = LampToolText(size: 16, typeface: "sans", lineSpacing: 4)
        let drawn = AgentRemotePanel.reply(reply, toolText: toolText, inWriting: true)
        XCTAssertEqual(drawn.string, "Applied in Main Prose. Trimmed (¶), kept the outline, and read a.md. See ¶ and my notes. Call, elsewhere.")
        let text = drawn.string as NSString
        XCTAssertEqual((drawn.attribute(.link, at: text.range(of: "Call").location, effectiveRange: nil) as? URL)?.scheme, "tel")
        XCTAssertNil(drawn.attribute(.link, at: text.range(of: "elsewhere").location, effectiveRange: nil))
        let notes = drawn.attribute(.link, at: (drawn.string as NSString).range(of: "my notes").location, effectiveRange: nil) as? URL
        XCTAssertEqual(notes?.scheme, AgentRemotePanel.writingDocumentScheme)
        // Not a writing's chat: nothing is the writing's, and no file link is kept.
        let reader = AgentRemotePanel.reply(reply, toolText: toolText)
        XCTAssertEqual(reader.string, "Applied in draft.md. Trimmed (L36), kept the outline, and read a.md. See L40 and my notes. Call, elsewhere.")
        reader.enumerateAttribute(.link, in: NSRange(location: 0, length: reader.length)) { link, range, _ in
            XCTAssert(link == nil || (link as? URL)?.scheme == "tel", "\((reader.string as NSString).substring(with: range))")
        }
        let prose = drawn.attribute(.link, at: text.range(of: "Main Prose").location, effectiveRange: nil) as? URL
        XCTAssertEqual(prose?.scheme, AgentRemotePanel.writingDocumentScheme)
        XCTAssertNil(drawn.attribute(.link, at: text.range(of: "a.md").location, effectiveRange: nil))
        let mark = drawn.attribute(.link, at: text.range(of: "¶").location, effectiveRange: nil) as? URL
        XCTAssertEqual(mark?.scheme, AgentRemotePanel.writingDocumentScheme)
    }

    /// A reply grows a piece at a time as it streams: each piece draws only
    /// its last block again, so a long reply costs no more per piece than a
    /// short one (the old reader read the whole reply again on every redraw).
    /// Timings printed, for reading; the count is what's held.
    func testAGrowingReplyDrawsOnlyItsEnd() {
        let paragraph = "The **wind** blows where it wishes, and you hear its sound, but you do not know where it comes from or where it goes.\n\n- one point\n- another point\n\n"
        let full = String(repeating: paragraph, count: 30)
        let toolText = LampToolText(size: 16, typeface: "serif", lineSpacing: 4.25)
        let pieces = stride(from: 200, through: full.count, by: 200).map { String(full.prefix($0)) }
        let longest = LampProse.pieces(of: full).map(\.utf8.count).max() ?? 0
        let readBefore = AgentRemotePanel.replyBytesDrawn
        let began = Date()
        for piece in pieces { for _ in 0..<3 { _ = AgentRemotePanel.reply(piece, toolText: toolText) } }
        let read = AgentRemotePanel.replyBytesDrawn - readBefore
        print("REPLYTIME \(full.utf8.count) bytes, \(pieces.count) pieces x 3, \(Int(Date().timeIntervalSince(began) * 1000)) ms, \(read) bytes read")
        // The reply once, plus at most each piece's unfinished end, never the
        // whole reply again at each piece.
        XCTAssertLessThanOrEqual(read, full.utf8.count + pieces.count * longest)
        // Kept whole where cutting would change what's read.
        XCTAssertEqual(LampProse.pieces(of: "1. one\n\n1. two").count, 1, "a list counts on across a blank line")
        XCTAssertEqual(LampProse.pieces(of: "See [it][ref].\n\nMore.\n\n[ref]: https://example.com").count, 1, "a link finds its target")
        XCTAssertEqual(LampProse.pieces(of: "```\na\n\nb\n```\n\nAfter").count, 2, "a fence isn't cut")
        XCTAssertEqual(LampProse.pieces(of: "```\na\n    ```\n\nstill code\n```").count, 1, "nor closed four spaces in")
        XCTAssertEqual(LampProse.pieces(of: "See [it][src].\n\n> [src]: https://example.com").count, 1)
        XCTAssertEqual(LampProse.pieces(of: "<pre>\na\n\n**b**\n</pre>").count, 1)
    }

    func testPairingIsKeptAndTheNextConnectionAnswersWithIt() throws {
        try pair()
        XCTAssertEqual(memory.hosts.map(\.name), ["Study Mac"])
        XCTAssertEqual(memory.hosts.first?.deviceID, host.paired.first?.deviceID)

        var device = connection()
        let effects = device.receive(try host.open())
        XCTAssertFalse(effects.contains { if case .needsCode = $0 { return true }; return false })
        let accepted = try XCTUnwrap(host.take(sent(effects)))
        XCTAssertTrue(device.receive(accepted).contains { if case .connected = $0 { return true }; return false })
        XCTAssertEqual(device.hostSecret, host.secret)
    }

    /// Turned away, a key is passed over next time rather than deleted: a
    /// replayed hello, or a slow network, mustn't undo a real pairing.
    func testAKeyTheMacTurnsAwayIsKeptButNotOffered() throws {
        try pair()
        host.paired = []
        host.pairingCode = nil
        var device = connection()
        let effects = device.receive(try host.open())
        XCTAssertNil(try host.take(sent(effects)))
        let closed = device.closed(byHost: true, reason: nil)
        keep(closed)
        XCTAssertTrue(closed.contains { if case .pairAgain = $0 { return true }; return false })
        XCTAssertTrue(closed.contains { if case .keyRefused = $0 { return true }; return false })
        XCTAssertEqual(memory.hosts.count, 1)
    }

    func testPairingAgainReplacesTheMacsEarlierKey() throws {
        try pair()
        let first = try XCTUnwrap(memory.hosts.first)
        // Paired again with the earlier key passed over, as after a refusal.
        host.paired = []
        host.pairingCode = "ABCDEFGHJKLMNPQR"
        var device = LampAgentRemoteDeviceConnection(remembered: [], hostName: "Study Mac", clientName: "iPhone")
        keep(device.receive(try host.open()))
        keep(device.receive(try XCTUnwrap(host.take(sent(device.pair(code: "ABCDEFGHJKLMNPQR"))))))
        XCTAssertEqual(memory.hosts.count, 1)
        XCTAssertNotEqual(memory.hosts.first?.deviceKey, first.deviceKey)
    }

    // MARK: - The open chat

    private func snapshot() -> LampAgentRemoteChatSnapshot {
        LampAgentRemoteChatSnapshot(
            summary: LampAgentRemoteChatSummary(
                id: "chat", title: "Romans 5", kind: LampAgentRemoteChatSummary.reader,
                provider: "claude", providerName: "Claude", acceptsMessages: true
            ),
            messages: [LampAgentRemoteChatMessage(role: LampAgentRemoteChatMessage.user, text: "Why abound?", date: Date())]
        )
    }

    func testATurnStartingClearsTheDevicesRequestProblem() {
        var chat = AgentRemoteChat(snapshot())
        chat.requestProblem = "A reply is still being written."
        chat.apply(LampAgentRemoteChatEvent(
            chatID: "chat", kind: LampAgentRemoteChatEvent.turnStarted,
            message: LampAgentRemoteChatMessage(role: LampAgentRemoteChatMessage.user, text: "And grace?", date: Date())
        ))
        XCTAssertNil(chat.problem)
        XCTAssertTrue(chat.isRunning)
    }

    // MARK: - Requests the turn waits on

    private func request(_ id: String = "codex-0", canAllow: Bool = true, kind: String = LampAgentRemoteApproval.command) -> LampAgentRemoteApproval {
        LampAgentRemoteApproval(
            id: id, provider: "codex", kind: kind, title: "Codex asks to run a command",
            command: "git log --oneline -5", folder: "~/Writings", canAllow: canAllow
        )
    }

    private func waiting(_ approvals: [LampAgentRemoteApproval]) -> AgentRemoteChat {
        var snapshot = snapshot()
        snapshot.summary.isRunning = true
        snapshot.approvals = approvals
        return AgentRemoteChat(snapshot)
    }

    func testADenyOnlyRequestOffersNoAllow() {
        XCTAssertTrue(AgentRemoteApprovalAnswer.offersAllow(request()))
        XCTAssertFalse(AgentRemoteApprovalAnswer.offersAllow(request(canAllow: false)))
        // Another tool call is never allowed here, whatever it says.
        XCTAssertFalse(AgentRemoteApprovalAnswer.offersAllow(request(kind: LampAgentRemoteApproval.tool)))
        var empty = request()
        empty.command = nil
        XCTAssertFalse(AgentRemoteApprovalAnswer.offersAllow(empty))
        // An earlier Mac could allow a command without saying where it runs.
        var nowhere = request()
        nowhere.folder = nil
        XCTAssertFalse(AgentRemoteApprovalAnswer.offersAllow(nowhere))
    }

    /// A backslash before a trailing space is no line continuation: what
    /// the shell reads and the eye can't is marked, the command itself kept.
    func testACommandsTabsAndTrailingSpacesAreMarked() {
        XCTAssertEqual(String(AgentApprovalCard.showingWhitespace("rm -rf \\ ").characters), "rm·-rf·\\·")
        XCTAssertEqual(String(AgentApprovalCard.showingWhitespace("a\tb").characters), "a⇥\u{00A0}\u{00A0}\u{00A0}b")
        // Every space drawn: one and two can't read alike at a wrap.
        XCTAssertEqual(String(AgentApprovalCard.showingWhitespace("'a  b'").characters), "'a··b'")
    }

    /// Come back to a chat where another turn has begun: a notice about
    /// the last turn's answer isn't about the new turn's requests.
    func testANoticeGoesOnceAnotherTurnHasBegun() {
        var chat = waiting([request()])
        chat.approvalNotice = answer(request(), in: chat).unheard
        chat.approvalNoticeTurn = chat.lastQuestion
        chat.dropNoticeFromAnotherTurn()
        XCTAssertNotNil(chat.approvalNotice)
        var later = snapshot()
        later.messages.append(LampAgentRemoteChatMessage(role: LampAgentRemoteChatMessage.user, text: "Again?", date: Date()))
        chat.apply(later)
        chat.dropNoticeFromAnotherTurn()
        XCTAssertNil(chat.approvalNotice)
    }

    func testAnEmptyApprovalsEventTakesTheCardAway() {
        var chat = waiting([request()])
        XCTAssertEqual(chat.approvals.count, 1)
        chat.apply(LampAgentRemoteChatEvent(chatID: "chat", kind: LampAgentRemoteChatEvent.approvals, approvals: []))
        XCTAssertTrue(chat.approvals.isEmpty)
        XCTAssertTrue(chat.isRunning)
    }

    func testAMacOlderThanApprovalsShowsNoCard() {
        // Its snapshot has no list at all.
        var snapshot = snapshot()
        snapshot.summary.isRunning = true
        XCTAssertNil(snapshot.approvals)
        XCTAssertTrue(AgentRemoteChat(snapshot).approvals.isEmpty)
    }

    func testAnswerTakenOrGoneDropsTheCardQuietly() {
        var chat = waiting([request(), request("codex-1")])
        let denied = answer(request(), in: chat)
        XCTAssertEqual(denied.settle(answered: true, errorCode: nil, message: nil), .drop(notice: nil))
        // Gone: the card goes too, but saying which answer wasn't the one
        // taken, so a later one taken can't be read as it.
        let gone = denied.settle(answered: false, errorCode: LampAgentRemoteFailure.approvalGone, message: "Answered on the Mac.")
        XCTAssertEqual(gone, .drop(notice: denied.notTaken))
        XCTAssertTrue(denied.notTaken.contains("Deny of “git log --oneline -5”"))
        chat.drop(answered: answer(request(), in: chat))
        XCTAssertEqual(chat.approvals.map(\.id), ["codex-1"])
    }

    private func answer(_ approval: LampAgentRemoteApproval, in chat: AgentRemoteChat) -> AgentRemoteApprovalAnswer {
        AgentRemoteApprovalAnswer(
            requestID: UUID(), chatID: chat.id, digest: chat.digest(of: approval), turnID: chat.view.turnID,
            decision: LampAgentRemoteApprovalAnswer.deny, label: AgentRemoteApprovalAnswer.label(of: approval)
        )
    }

    /// Two spellings of an accent are equal to Swift, not to the Mac: an
    /// answer to one leaves the other, which the Mac still waits on.
    func testAnAnswerDropsOnlyTheRequestByteForByte() {
        var composed = request()
        composed.agentReason = "caf\u{E9}"
        var decomposed = request()
        decomposed.agentReason = "cafe\u{301}"
        XCTAssertEqual(composed, decomposed)
        var chat = waiting([decomposed])
        chat.drop(answered: answer(composed, in: chat))
        XCTAssertEqual(chat.approvals.count, 1)
    }

    /// What a card answers is the request in the turn it was drawn in: the
    /// same request in the next turn is another.
    func testTheSameRequestInAnotherTurnIsAnotherAnswer() {
        var chat = waiting([request()])
        let shown = chat.digest(of: request())
        chat.apply(LampAgentRemoteChatEvent(
            chatID: "chat", kind: LampAgentRemoteChatEvent.turnStarted,
            message: LampAgentRemoteChatMessage(role: LampAgentRemoteChatMessage.user, text: "Again?", date: Date())
        ))
        chat.apply(LampAgentRemoteChatEvent(chatID: "chat", kind: LampAgentRemoteChatEvent.approvals, approvals: [request()]))
        XCTAssertNotEqual(chat.digest(of: request()), shown)
    }

    /// Codex numbers requests afresh each turn: a reply to the last turn's
    /// `codex-0`, arriving once the next turn has asked the same again,
    /// leaves the new one's card.
    func testAReplyFromAnEarlierTurnLeavesTheSameRequestInTheNext() {
        var chat = waiting([request()])
        let earlier = answer(request(), in: chat)
        chat.apply(LampAgentRemoteChatEvent(chatID: "chat", kind: LampAgentRemoteChatEvent.turnEnded))
        chat.apply(LampAgentRemoteChatEvent(
            chatID: "chat", kind: LampAgentRemoteChatEvent.turnStarted,
            message: LampAgentRemoteChatMessage(role: LampAgentRemoteChatMessage.user, text: "Again?", date: Date())
        ))
        chat.apply(LampAgentRemoteChatEvent(chatID: "chat", kind: LampAgentRemoteChatEvent.approvals, approvals: [request()]))
                chat.drop(answered: earlier)
        XCTAssertEqual(chat.approvals, [request()])
    }

    func testNotAllowedKeepsTheCardSayingItsTheMacs() {
        XCTAssertEqual(
            answer(request(), in: waiting([request()])).settle(answered: false, errorCode: LampAgentRemoteFailure.notAllowed, message: nil),
            .keep(problem: AgentRemoteApprovalAnswer.onlyOnTheMac)
        )
    }

    /// Codex numbers requests afresh: a request the Mac changed under the
    /// same id isn't the one answered, and stays.
    func testDroppingAnAnswerKeepsARequestChangedUnderTheSameID() {
        var changed = request()
        changed.command = "git log --oneline -50"
        var chat = waiting([changed])
        chat.drop(answered: answer(request(), in: chat))
        XCTAssertEqual(chat.approvals, [changed])
    }

    func testTheAnswerNamesTheTurnAndTheRequestAsShown() {
        let chat = waiting([request()])
        let turn = chat.view.turnID
        XCTAssertEqual(turn, chat.messages.last?.id)
        let message = LampAgentRemoteMessage.answerApproval(
            request(), in: chat.id, turnID: turn, decision: LampAgentRemoteApprovalAnswer.allowOnce
        )
        XCTAssertEqual(message.approvalID, "codex-0")
        XCTAssertEqual(message.turnID, turn)
        XCTAssertEqual(
            LampAgentRemoteApprovalAnswer.decide(
                decision: message.decision, approvalID: message.approvalID, digest: message.approvalDigest,
                shownTurn: message.turnID, chatID: chat.id, currentTurn: turn, waiting: [request()]
            ),
            .allowOnce
        )
    }

    /// A setup failure says what to do, then the Mac's own words, which
    /// are a failed preparation's and may be the system's.
    /// A writing's chat says it's sending this device's edits only when
    /// there are some: a pass running when nothing was saved here may only
    /// be taking in the Mac's own edit.
    func testAWritingsChatSaysSendingOnlyForEditsMadeHere() {
        XCTAssertEqual(AgentRemoteWritingSync.held(savedHere: true, judged: false), AgentRemoteWritingSync.sending)
        XCTAssertEqual(AgentRemoteWritingSync.held(savedHere: true, judged: true), AgentRemoteWritingSync.sending)
        XCTAssertEqual(AgentRemoteWritingSync.held(savedHere: false, judged: false), AgentRemoteWritingSync.finishing)
        // Saved earlier and still unsent once a pass has saved its records,
        // or with none running.
        XCTAssertEqual(AgentRemoteWritingSync.held(savedHere: false, judged: true), AgentRemoteWritingSync.sending)
    }

    func testASetupFailureKeepsTheMacsWordsAsDetail() {
        let setUp = "The AI provider needs setting up on your Mac. Open Lamp Bible there to finish."
        XCTAssertEqual(AgentRemoteFailureText.text(code: LampAgentRemoteFailure.needsSetup, message: nil), setUp)
        XCTAssertEqual(AgentRemoteFailureText.text(code: LampAgentRemoteFailure.needsSetup, message: "  "), setUp)
        XCTAssertEqual(
            AgentRemoteFailureText.text(code: LampAgentRemoteFailure.needsSetup, message: "Lamp couldn\u{2019}t open this writing\u{2019}s folder."),
            setUp + " Your Mac said: \u{201C}Lamp couldn\u{2019}t open this writing\u{2019}s folder.\u{201D}"
        )
    }

    // MARK: - Which message arrived

    private func question(_ words: String = "Why?", on mac: String = "Study", in place: String = "chat") -> AgentRemoteQuestion {
        .init(mac: mac, place: place, startsChat: false, words: words, progress: .sent)
    }

    /// A question leaves only when the Mac names it, when it's taken back, or
    /// with its Mac. Others of the same words, in the same place, stay.
    func testEachWayAQuestionEnds() throws {
        let first = question(), same = question(), other = question("How?"), kitchens = question(on: "Kitchen")
        var questions = AgentRemoteQuestions()
        [first, same, other, kitchens].forEach { questions.ask($0) }
        XCTAssertEqual(questions.asked(on: "Study", in: ["chat"]).map(\.id), [first.id, same.id, other.id])
        XCTAssertEqual(questions.asked(on: "Study", in: ["Chat"]), [])

        XCTAssertFalse(questions.arrived([UUID()]))
        XCTAssertTrue(questions.arrived([same.id]))
        XCTAssertEqual(questions.all.map(\.id), [first.id, other.id, kitchens.id])

        XCTAssertNil(questions.take(first.id), "It is on its way")
        questions.keep(first.id, "Busy")
        XCTAssertEqual(questions.all.map(\.id), [first.id, other.id, kitchens.id])
        XCTAssertEqual(questions.take(first.id)?.words, "Why?")
        XCTAssertNil(questions.take(first.id))

        questions.forget(mac: "Study")
        XCTAssertEqual(questions.all.map(\.id), [kitchens.id])
    }

    func testAQuestionIsTriedOnceAtATime() throws {
        var questions = AgentRemoteQuestions()
        let id = question().id
        questions.ask(.init(id: id, mac: "Study", place: "chat", startsChat: false, words: "Why?", progress: .kept("Busy")))
        let attempt = try XCTUnwrap(questions.attempt(id))
        XCTAssertNil(questions.attempt(id))
        questions.sent(id)
        XCTAssertNil(questions.attempt(id))
        questions.keep(id, "Busy")
        XCTAssertNotEqual(try XCTUnwrap(questions.attempt(id)), attempt, "An earlier try would send it")
        XCTAssertEqual(questions.all.map(\.id), [id])
    }

    /// Only one that was sent may have arrived, which is said until it's
    /// known, whatever a later try comes to.
    func testWhatAConnectionEndingLeavesOfAQuestion() throws {
        let sent = question(), kept = question(), preparing = question()
        var questions = AgentRemoteQuestions()
        [sent, kept, preparing].forEach { questions.ask($0) }
        questions.keep(kept.id, "Busy")
        questions.keep(preparing.id, "Busy")
        _ = questions.attempt(preparing.id)
        questions.connectionEnded()
        XCTAssertEqual(questions.all.map(\.problem), [AgentRemoteQuestion.unanswered, "Busy", AgentRemoteQuestion.unsent])
        XCTAssertEqual(questions.all.map(\.mayHaveArrived), [true, false, false])
        _ = questions.attempt(sent.id)
        questions.keep(sent.id, "Busy")
        XCTAssertEqual(questions[sent.id]?.problem, "Busy " + AgentRemoteQuestion.unanswered)
    }

    /// Tried again after an older copy came, it still asks for the one it was
    /// asked about, with that one's digest.
    func testAQuestionNeverAsksForAnOlderWriting() {
        var questions = AgentRemoteQuestions()
        let id = question().id
        questions.ask(.init(id: id, mac: "Study", place: "chat", startsChat: false, words: "Why?", progress: .sent))
        for (revision, digest, expected) in [(3, "three", "3 three"), (2, "two", "3 three"), (3, "changed", "3 changed"), (4, "four", "4 four")] {
            questions.stamp(id, revision: revision, digest: digest)
            XCTAssertEqual("\(questions[id]?.writingRevision ?? 0) \(questions[id]?.writingDigest ?? "")", expected)
        }
    }

    func testAQuestionIsMovedWithoutTakingAnothersPlace() {
        var questions = AgentRemoteQuestions()
        let first = question("First", in: "new"), second = question("Second")
        questions.ask(first)
        questions.ask(second)
        questions.move(first.id, to: "chat")
        XCTAssertEqual(questions.asked(on: "Study", in: ["chat"]).map(\.words), ["First", "Second"])
        questions.move(second.id, to: "new", startsChat: true, writingID: "abc")
        XCTAssertEqual(questions[second.id]?.startsChat, true)
        XCTAssertEqual(questions[second.id]?.writingID, "abc")
    }

    func testTheProblemLineIsTheDevicesRequestOrElseTheLastTurns() {
        var chat = AgentRemoteChat(snapshot())
        chat.apply(LampAgentRemoteChatEvent(chatID: "chat", kind: LampAgentRemoteChatEvent.failed, text: "The provider stopped."))
        XCTAssertEqual(chat.problem, "The provider stopped.")
        chat.requestProblem = "Your Mac couldn’t do that."
        XCTAssertEqual(chat.problem, "Your Mac couldn’t do that.")
    }

    // MARK: - Words

    func testActivityReadsAsAShortLine() {
        XCTAssertEqual(AgentRemoteChat.describe(LampAgentRemoteActivity(kind: LampAgentRemoteActivity.thinking)), "Thinking…")
        XCTAssertEqual(
            AgentRemoteChat.describe(LampAgentRemoteActivity(kind: LampAgentRemoteActivity.tool, name: "read passage", summary: "Romans 5:20")),
            "Read passage: Romans 5:20"
        )
        XCTAssertEqual(AgentRemoteChat.describe(LampAgentRemoteActivity(kind: "later")), "Working…")
    }

    func testFailureCodesAndProblemsReadAsWhatToDo() {
        XCTAssertTrue(AgentRemoteFailureText.text(code: LampAgentRemoteFailure.busy, message: nil).contains("still being written"))
        XCTAssertEqual(AgentRemoteFailureText.text(code: "later", message: "Something new."), "Something new.")
        XCTAssertEqual(AgentRemoteProblemText.text(.refused), AgentRemoteProblemText.refused)
        XCTAssertEqual(AgentRemoteProblemText.text(.unreachable("No route.")), "No route.")
    }

    // MARK: - Turn notifications

    func testATurnRouteComesBackFromItsNotification() {
        for route in [AgentTurnRoute.readerChat("A1B2"), .writing("w-1")] {
            XCTAssertEqual(AgentTurnRoute(userInfo: route.userInfo), route)
        }
        XCTAssertNil(AgentTurnRoute(userInfo: ["lampTurnRouteKind": "later", "lampTurnRouteID": "x"]))
        XCTAssertNil(AgentTurnRoute(userInfo: ["lampTurnRouteKind": "writing", "lampTurnRouteID": ""]))
        // One notification per chat, the Mac's push of a turn in its place.
        XCTAssertEqual(AgentTurnNotifications.identifier(chatID: "writing:w1"), "lamp.agent-turn.writing:w1")
    }

    @MainActor
    func testANotificationSaysTheReplyAsPlainWords() {
        XCTAssertEqual(
            AgentTurnNotifications.excerpt(of: "## Grace\n\n**Grace** is [favour](https://x.org) shown.\n\n```\ncode\n```"),
            "Grace Grace is favour shown."
        )
        let long = String(repeating: "word ", count: 80)
        let cut = AgentTurnNotifications.excerpt(of: long)
        XCTAssertTrue(cut.hasSuffix("\u{2026}"))
        XCTAssertLessThanOrEqual(cut.count, 181)
        XCTAssertEqual(AgentTurnNotifications.body(for: .replied("Yes."), showsReply: false), "Replied.")
        XCTAssertEqual(AgentTurnNotifications.body(for: .replied(""), showsReply: true), "Replied.")
        XCTAssertEqual(AgentTurnNotifications.body(for: .failed("Usage limit."), showsReply: true), "Couldn\u{2019}t finish: Usage limit.")
        XCTAssertEqual(AgentTurnNotifications.body(for: .finished, showsReply: true), "Finished.")
    }

    @MainActor
    func testANotificationIsNamedForItsChat() {
        let reader = LampAgentRemoteChatSummary(
            id: "c1", title: "What does born again mean?", kind: LampAgentRemoteChatSummary.reader,
            provider: "claude", providerName: "Claude", acceptsMessages: true
        )
        XCTAssertEqual(
            AgentTurnNotifications.title(of: reader),
            .init(title: "Reader Chat", subtitle: "What does born again mean?")
        )
        XCTAssertEqual(AgentTurnNotifications.route(of: reader), .readerChat("c1"))
        let writing = LampAgentRemoteChatSummary(
            id: "writing:w1", title: "Assistant", subtitle: "Walking by Faith", kind: LampAgentRemoteChatSummary.writing,
            writingID: "w1", provider: "claude", providerName: "Claude", acceptsMessages: true
        )
        XCTAssertEqual(AgentTurnNotifications.title(of: writing), .init(title: "Walking by Faith"))
        XCTAssertEqual(AgentTurnNotifications.route(of: writing), .writing("w1"))
    }

    /// The reply told is the one after the turn's own question, never an
    /// earlier answer or the question itself.
    @MainActor
    func testTheReplyToldAnswersTheTurnsQuestion() {
        func message(_ role: String, _ text: String) -> LampAgentRemoteChatMessage {
            LampAgentRemoteChatMessage(id: UUID(), role: role, text: text, date: Date())
        }
        let earlier = message(LampAgentRemoteChatMessage.user, "First?")
        let earlierReply = message(LampAgentRemoteChatMessage.assistant, "First answer.")
        let asked = message(LampAgentRemoteChatMessage.user, "Second?")
        let reply = message(LampAgentRemoteChatMessage.assistant, "Second answer.")
        XCTAssertEqual(AgentRemoteClient.reply(to: asked.id, in: [earlier, earlierReply, asked, reply]), "Second answer.")
        XCTAssertNil(AgentRemoteClient.reply(to: asked.id, in: [earlier, earlierReply, asked]), "Stopped before answering")
        XCTAssertNil(AgentRemoteClient.reply(to: UUID(), in: [earlier, earlierReply]))
        XCTAssertNil(AgentRemoteClient.reply(to: nil, in: [earlier, earlierReply]))
        let later = message(LampAgentRemoteChatMessage.user, "Third?")
        XCTAssertNil(AgentRemoteClient.reply(to: asked.id, in: [asked, later, reply]), "Not a later question's answer")
    }

    // MARK: - iCloud push

    func testTheSubscriptionAsksForThisDevicesTurnsAndSaysThemAsWritten() throws {
        let wanted = AgentTurnPush.Wanted(deviceIDs: ["d2", "d1"], showsReply: true)
        let subscription = AgentTurnPush.subscription(for: wanted, id: "agent-turn-ended.X")
        XCTAssertEqual(subscription.recordType, AgentTurnPush.recordType)
        XCTAssertEqual(subscription.querySubscriptionOptions, [.firesOnRecordCreation, .firesOnRecordUpdate])
        // CloudKit's copy of a predicate can't be evaluated here: read as written.
        let format = subscription.predicate.predicateFormat
        XCTAssertTrue(format.hasPrefix("deviceID IN"), format)
        XCTAssertTrue(format.contains("\"d1\"") && format.contains("\"d2\""), format)
        let info = try XCTUnwrap(subscription.notificationInfo)
        XCTAssertEqual(info.titleLocalizationArgs, ["title"])
        XCTAssertEqual(info.subtitleLocalizationArgs, ["subtitle"])
        XCTAssertEqual(info.alertLocalizationArgs, ["body"])
        XCTAssertEqual(info.category, AgentTurnNotifications.categoryIdentifier)
        // A collapse id is sent as it is, never read from the record: one for
        // every chat would fold different chats' alerts together.
        XCTAssertNil(info.collapseIDKey)
        // CloudKit sends three fields at most.
        XCTAssertEqual(Set(info.desiredKeys ?? []), ["chatID", "turnID", "deviceID"])
        // Without the reply, only the words that hold none of it.
        let quiet = AgentTurnPush.subscription(for: .init(deviceIDs: ["d1"], showsReply: false), id: "agent-turn-ended.X")
        XCTAssertEqual(quiet.notificationInfo?.alertLocalizationArgs, ["summary"])
        // The same wish, however its Macs are ordered, is saved once.
        XCTAssertEqual(wanted.fingerprint, AgentTurnPush.Wanted(deviceIDs: ["d1", "d2"], showsReply: true).fingerprint)
        XCTAssertNotEqual(wanted.fingerprint, AgentTurnPush.Wanted(deviceIDs: ["d1", "d2"], showsReply: false).fingerprint)
    }

    func testAPushLeadsBackToItsChat() throws {
        func push(
            _ fields: [String: Any], subscription: String = "agent-turn-ended.X", record: String = "turn.d1.c1"
        ) -> [AnyHashable: Any] {
            [
                "aps": ["alert": ["title": "Reader Chat", "body": "Replied."]],
                "ck": [
                    "ce": 2, "cid": AgentTurnPush.containerIdentifier, "nid": UUID().uuidString,
                    "qry": [
                        "dbs": 2, "fo": 2, "rid": record, "sid": subscription,
                        "zid": "_defaultZone", "zoid": "_defaultOwner", "af": fields,
                    ],
                ],
            ]
        }
        let reader = try XCTUnwrap(AgentTurnPush.turn(fromPush: push(["chatID": "c1", "turnID": "T1", "deviceID": "d1"])))
        XCTAssertEqual(reader.route, .readerChat("c1"))
        XCTAssertEqual(reader.turnID, "T1")
        XCTAssertEqual(reader.deviceID, "d1")
        let writing = try XCTUnwrap(AgentTurnPush.turn(fromPush: push(["chatID": "writing:w1"])))
        XCTAssertEqual(writing.route, .writing("w1"))
        XCTAssertNil(writing.turnID)
        XCTAssertEqual(writing.deviceID, "d1", "Named by the record when the field is left out")
        XCTAssertNil(AgentTurnPush.turn(fromPush: push(["chatID": "c1"], subscription: "someone-else")))
        // Fields left out of the push: the record's name says the chat.
        let pruned = try XCTUnwrap(AgentTurnPush.turn(fromPush: push([:])))
        XCTAssertEqual(pruned.route, .readerChat("c1"))
        XCTAssertEqual(pruned.deviceID, "d1")
        XCTAssertEqual(AgentTurnPush.parts(ofRecordName: "turn.d1.writing:w.1")?.chatID, "writing:w.1")
        XCTAssertNil(AgentTurnPush.parts(ofRecordName: "turn..c1"))
        XCTAssertNil(AgentTurnPush.parts(ofRecordName: "other.d1.c1"))
        XCTAssertNil(AgentTurnPush.turn(fromPush: ["aps": ["alert": "Reading time"]]))
        XCTAssertFalse(reader.isWait)
    }

    /// A request waiting is pushed under `wait.`, never heard as the turn's
    /// end, which comes under `turn.` with the turn's own id.
    func testAWaitingRequestsPushIsNotTheTurnsEnd() throws {
        let fields: [String: Any] = ["chatID": "writing:w1", "turnID": "W1", "deviceID": "d1"]
        let push: [AnyHashable: Any] = [
            "aps": ["alert": ["title": "Sermon", "body": "Codex is waiting for your answer."]],
            "ck": [
                "ce": 2, "cid": AgentTurnPush.containerIdentifier, "nid": UUID().uuidString,
                "qry": [
                    "dbs": 2, "fo": 1, "rid": "wait.d1.writing:w1", "sid": "agent-turn-ended.X",
                    "zid": "_defaultZone", "zoid": "_defaultOwner", "af": fields,
                ],
            ],
        ]
        let wait = try XCTUnwrap(AgentTurnPush.turn(fromPush: push))
        XCTAssertTrue(wait.isWait)
        XCTAssertEqual(wait.route, .writing("w1"))
        XCTAssertEqual(wait.chatID, "writing:w1")
        let named = try XCTUnwrap(AgentTurnPush.parts(ofRecordName: "wait.d1.c.1"))
        XCTAssertEqual(named.deviceID, "d1")
        XCTAssertEqual(named.chatID, "c.1")
        XCTAssertTrue(named.isWait)
        XCTAssertEqual(AgentTurnPush.parts(ofRecordName: "turn.d1.c1")?.isWait, false)
        XCTAssertNil(AgentTurnPush.parts(ofRecordName: "wait..c1"))
        XCTAssertNil(AgentTurnPush.parts(ofRecordName: "waits.d1.c1"))
        XCTAssertEqual(wait.recordName, "wait.d1.writing:w1", "Looked up to see if it still waits")
        XCTAssertEqual(wait.turnID, "W1")
        XCTAssertFalse(AgentTurnPush.isOver(alert: "W1", current: "w1"), "The same wait")
        XCTAssertTrue(AgentTurnPush.isOver(alert: "W1", current: "W2"), "A later request's record")
        XCTAssertFalse(AgentTurnPush.isOver(alert: nil, current: "W2"))
        XCTAssertFalse(AgentTurnPush.isOver(alert: "W1", current: nil))
    }

    /// A turn's events are matched by the turn they name, and a later
    /// question shows an earlier turn is over.
    func testATurnIsKnownByItsOwnQuestion() {
        let first = UUID(), second = UUID()
        XCTAssertTrue(AgentRemoteClient.isSameTurn(first, first))
        XCTAssertFalse(AgentRemoteClient.isSameTurn(first, second))
        XCTAssertTrue(AgentRemoteClient.isSameTurn(first, nil), "An older Mac names no turn")
        XCTAssertTrue(AgentRemoteClient.isSameTurn(nil, second))
        let asked = LampAgentRemoteChatMessage(id: first, role: LampAgentRemoteChatMessage.user, text: "A?", date: Date())
        let answer = LampAgentRemoteChatMessage(role: LampAgentRemoteChatMessage.assistant, text: "A.", date: Date())
        let next = LampAgentRemoteChatMessage(id: second, role: LampAgentRemoteChatMessage.user, text: "B?", date: Date())
        XCTAssertFalse(AgentRemoteClient.isSuperseded(first, in: [asked, answer]))
        XCTAssertTrue(AgentRemoteClient.isSuperseded(first, in: [asked, answer, next]))
        XCTAssertFalse(AgentRemoteClient.isSuperseded(UUID(), in: [asked, answer, next]))
    }
}
