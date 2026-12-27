import Foundation
import Security
import XCTest
@testable import Lamp_Bible

/// The WebDAV password goes only to the server it was given for.
final class WebDAVPasswordServerTests: XCTestCase {
    private static let saved = WebDAVServer(url: "https://nas.invalid/lamp", username: "reader", password: "one")

    private func emptyKeychain() -> WebDAVKeychain {
        let keychain = WebDAVKeychain(service: "com.neus.Lamp-Bible.tests.\(UUID().uuidString)")
        addTeardownBlock { try keychain.save("", forServerAt: nil) }
        return keychain
    }

    // MARK: - Keychain

    func testAPasswordIsKeptWithItsServer() throws {
        let keychain = emptyKeychain()
        XCTAssertNil(keychain.read())
        try keychain.save("one", forServerAt: "https://NAS.invalid/lamp")
        XCTAssertEqual(keychain.read(), .init(password: "one", server: "https://nas.invalid:443"))
        try keychain.save("two", forServerAt: "http://nas.invalid:81/lamp")
        XCTAssertEqual(keychain.read(), .init(password: "two", server: "http://nas.invalid:81"))
        try keychain.save("", forServerAt: "http://nas.invalid:81/lamp")
        XCTAssertNil(keychain.read())
        // Nothing to remove is no failure.
        try keychain.save("", forServerAt: nil)
    }

    func testAPasswordIsReadOnlyForItsServer() {
        let kept = KeptWebDAVPassword(password: "one", server: "https://nas.invalid:443")
        for address in ["https://nas.invalid/lamp", "https://nas.invalid:443/other"] {
            XCTAssertEqual(kept.password(forSavedAddress: address), "one", address)
        }
        for address in ["https://other.invalid/lamp", "http://nas.invalid/lamp", "https://nas.invalid:5006/lamp", "nas.invalid", ""] {
            XCTAssertNil(kept.password(forSavedAddress: address), address)
        }
    }

    func testAPasswordSavedBesideAnAddressWithNoServerIsForNone() throws {
        let keychain = emptyKeychain()
        try keychain.save("one", forServerAt: "nas.invalid/lamp")
        let kept = try XCTUnwrap(keychain.read())
        XCTAssertNil(kept.password(forSavedAddress: "nas.invalid/lamp"))
        XCTAssertNil(kept.password(forSavedAddress: "https://nas.invalid/lamp"))
    }

    private func keepAsAnEarlierVersionDid(_ password: String, in keychain: WebDAVKeychain) {
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychain.service,
            kSecAttrAccount as String: "webdav_password",
            kSecValueData as String: Data(password.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
    }

    /// An earlier version's item names no server, and stays in use.
    func testAnEarlierVersionsPasswordIsForTheSavedAddress() throws {
        let keychain = emptyKeychain()
        keepAsAnEarlierVersionDid("one", in: keychain)
        let kept = try XCTUnwrap(keychain.read())
        XCTAssertNil(kept.server)
        XCTAssertEqual(kept.password(forSavedAddress: "https://nas.invalid/lamp"), "one")
        // As after a reinstall, which leaves the Keychain and no address.
        XCTAssertNil(kept.password(forSavedAddress: ""))
        // Saved again, the same item names its server.
        try keychain.save("one", forServerAt: "https://nas.invalid/lamp")
        XCTAssertEqual(keychain.read()?.server, "https://nas.invalid:443")
    }

    func testAnAddressThatCantBeSavedLeavesThePasswordThatWasThere() throws {
        struct NotSaved: Error {}
        let old = "https://nas.invalid/lamp", new = "https://other.invalid/lamp"
        let keychain = emptyKeychain()
        func save(_ password: String, fails: Bool) throws {
            try keychain.save(password, forServerAt: new, insteadOf: old) {
                XCTAssertEqual(keychain.read()?.password, password)
                XCTAssertEqual(keychain.read()?.server, "https://other.invalid:443")
                if fails { throw NotSaved() }
            }
        }
        XCTAssertThrowsError(try save("two", fails: true)) { XCTAssertTrue($0 is NotSaved) }
        XCTAssertNil(keychain.read())
        keepAsAnEarlierVersionDid("one", in: keychain)
        XCTAssertThrowsError(try save("two", fails: true))
        XCTAssertEqual(keychain.read(), .init(password: "one", server: "https://nas.invalid:443"))
        // Its own server's, or, after a save that stopped, another's.
        for address in [old, "https://third.invalid"] {
            try keychain.save("one", forServerAt: address)
            let kept = try XCTUnwrap(keychain.read())
            XCTAssertThrowsError(try save("two", fails: true))
            XCTAssertEqual(keychain.read(), kept, address)
        }
        try save("two", fails: false)
        XCTAssertEqual(keychain.read(), .init(password: "two", server: "https://other.invalid:443"))
    }

    // MARK: - Forms

    @MainActor
    func testTheSavedPasswordIsShownOnlyForItsServer() {
        let draft = WebDAVDraft(Self.saved)
        XCTAssertEqual(draft.server, Self.saved)
        for (address, isIts) in [
            ("https://nas.invalid/other", true), ("https://nas.invali", false), ("https://other.invalid/lamp", false),
            ("http://nas.invalid/lamp", false), ("https://nas.invalid:5006/lamp", false), ("", false),
            (Self.saved.url, true),
        ] {
            draft.server.url = address
            XCTAssertEqual(draft.server.password, isIts ? "one" : "", address)
            XCTAssertEqual(draft.needsPassword, !isIts, address)
        }
        // With no name, there is nobody to ask a password of.
        draft.server.url = "https://other.invalid"
        draft.server.username = ""
        XCTAssertEqual(draft.server.password, "")
        XCTAssertFalse(draft.needsPassword)
    }

    @MainActor
    func testNothingIsAskedForWhereNoPasswordIsSaved() {
        let draft = WebDAVDraft(WebDAVServer(url: "https://nas.invalid", username: "reader"))
        draft.server.url = "https://other.invalid"
        XCTAssertFalse(draft.needsPassword)
        XCTAssertTrue(draft.isComplete())
    }

    @MainActor
    func testAnotherServerIsNotReachedUntilItsPasswordIsTyped() async {
        let draft = WebDAVDraft(Self.saved)
        var saved: [WebDAVServer] = []
        func test() async {
            await draft.test(saving: { saved.append($0) }, unreached: "No answer") { _ in true }
        }
        draft.server.url = "https://other.invalid/lamp"
        await test()
        XCTAssertEqual(saved, [])
        XCTAssertNil(draft.connected)
        XCTAssertEqual(draft.problem, "This address is on a different server, so Lamp hasn’t filled in your password. "
            + "Check the address, then enter the password for it.")
        XCTAssertFalse(draft.isComplete())

        draft.server.password = "two"
        XCTAssertNil(draft.problem)
        XCTAssertTrue(draft.isComplete())
        await test()
        let other = WebDAVServer(url: "https://other.invalid/lamp", username: "reader", password: "two")
        XCTAssertEqual(saved, [other])
        XCTAssertEqual(draft.connected, other)
        XCTAssertTrue(draft.isReached)

        // Used there, it's for that server, and the saved one is still for its own.
        draft.server.url = "https://third.invalid/lamp"
        XCTAssertEqual(draft.server.password, "")
        XCTAssertTrue(draft.needsPassword)
        draft.server.url = Self.saved.url
        XCTAssertEqual(draft.server, Self.saved)
        draft.server.url = other.url
        XCTAssertEqual(draft.server, other)
    }

    /// Typed before the address, it waits for the server it's first used at.
    @MainActor
    func testAPasswordTypedFirstIsForTheServerItIsUsedAt() async {
        let draft = WebDAVDraft(WebDAVServer())
        draft.server.password = "one"
        draft.server.username = "reader"
        for address in ["ht", "https://nas", "https://nas.invalid"] {
            draft.server.url = address
            XCTAssertEqual(draft.server.password, "one", address)
        }
        XCTAssertTrue(draft.isComplete())
        draft.refused(draft.server, KeychainError.saveFailed(-1))
        XCTAssertEqual(draft.server.password, "one")
        XCTAssertNotNil(draft.problem)
        draft.server.url = "https://other.invalid"
        XCTAssertEqual(draft.server.password, "")
        XCTAssertTrue(draft.needsPassword)
    }

    /// Typed since, it's the one meant, there as at any other.
    @MainActor
    func testAPasswordTypedWithNoAddressReplacesTheSavedOne() {
        let draft = WebDAVDraft(Self.saved)
        draft.server.url = ""
        draft.server.password = "two"
        draft.server.url = Self.saved.url
        XCTAssertTrue(draft.isComplete())
        XCTAssertEqual(draft.server.password, "two")
        draft.server.url = "https://other.invalid"
        XCTAssertTrue(draft.needsPassword)
        // Typed and emptied again, it's as if it hadn't been.
        draft.server.url = ""
        draft.server.password = "t"
        draft.server.password = ""
        draft.server.url = Self.saved.url
        XCTAssertEqual(draft.server.password, "two")
    }

    @MainActor
    func testAPasswordTypedAtAnAddressIsForItsServer() {
        let draft = WebDAVDraft(WebDAVServer(url: "https://nas.invalid", username: "reader"))
        draft.server.password = "one"
        draft.server.url = "https://nas.invalid/lamp"
        XCTAssertEqual(draft.server.password, "one")
        draft.server.url = "https://other.invalid/lamp"
        XCTAssertEqual(draft.server.password, "")
        XCTAssertTrue(draft.needsPassword)
    }

    @MainActor
    func testAPasswordIsForItsServerWhateverATestFound() async {
        let draft = WebDAVDraft(Self.saved), other = "https://other.invalid"
        draft.server.password = "onex"
        await draft.test(unreached: "No answer") { _ in false }
        draft.server.password = "one"
        draft.server.url = other
        XCTAssertEqual(draft.server.password, "")
        XCTAssertFalse(draft.isComplete())
        // One emptied there leaves the saved one as it was.
        draft.server.password = "two"
        await draft.test(unreached: "No answer") { _ in false }
        draft.server.password = ""
        XCTAssertFalse(draft.isComplete())
        draft.server.url = Self.saved.url
        XCTAssertEqual(draft.server.password, "one")
    }

    @MainActor
    func testAPasswordSpelledWithOtherBytesIsAnother() {
        var server = Self.saved
        server.password = "caf\u{E9}"
        let draft = WebDAVDraft(server)
        draft.server.password = "cafe\u{301}"
        XCTAssertEqual(Array(draft.server.password.utf8), Array("cafe\u{301}".utf8))
    }

    @MainActor
    func testAPasswordTypedBackIsStillForItsServer() {
        let draft = WebDAVDraft(Self.saved)
        for typed in ["onex", ""] {
            draft.server.password = typed
            draft.server.password = "one"
            draft.server.url = "https://other.invalid"
            XCTAssertEqual(draft.server.password, "", typed)
            XCTAssertTrue(draft.needsPassword, typed)
            // Typed and emptied here, it's needed still.
            draft.server.password = "t"
            XCTAssertFalse(draft.needsPassword, typed)
            draft.server.password = ""
            XCTAssertTrue(draft.needsPassword, typed)
            draft.server = Self.saved
        }
    }

    @MainActor
    func testAServerReachedWithoutANameStillNeedsItsPassword() async {
        let draft = WebDAVDraft(Self.saved)
        draft.server.url = "https://other.invalid"
        draft.server.username = ""
        await draft.test(unreached: "No answer") { _ in true }
        XCTAssertTrue(draft.isReached)
        draft.server.username = "reader"
        XCTAssertTrue(draft.needsPassword)
        XCTAssertFalse(draft.isComplete())

        // One typed first is that server's all the same.
        let first = WebDAVDraft(WebDAVServer())
        first.server.password = "one"
        first.server.url = "https://nas.invalid"
        await first.test(unreached: "No answer") { _ in false }
        first.server.url = "https://other.invalid"
        XCTAssertEqual(first.server.password, "")
    }

    /// Nothing is saved, so the server in use keeps its password.
    @MainActor
    func testAnAddressWithNoServerIsNotTested() async {
        let draft = WebDAVDraft(WebDAVServer(url: "nas.invalid/lamp", username: "reader", password: "one"))
        var saved: [WebDAVServer] = []
        await draft.test(saving: { saved.append($0) }, unreached: "No answer") { _ in true }
        XCTAssertEqual(saved, [])
        XCTAssertNil(draft.connected)
        XCTAssertEqual(draft.problem, "Enter an address that starts with https:// or http://.")
    }

    /// Emptied by hand, the password is removed when it's saved.
    @MainActor
    func testAnEmptiedPasswordIsNotFilledInAgain() async {
        let draft = WebDAVDraft(Self.saved)
        draft.server.password = ""
        XCTAssertEqual(draft.server.password, "")
        XCTAssertTrue(draft.isComplete())
        await draft.test(unreached: "No answer") { _ in true }
        XCTAssertEqual(draft.connected?.password, "")
        XCTAssertEqual(draft.server.password, "")
    }
}
