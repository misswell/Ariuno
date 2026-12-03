import XCTest
@testable import Ariuno

final class CredentialStoreTests: XCTestCase {
    private var service = ""
    private var store: CredentialStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        service = "com.misswell.Ariuno.tests.credentials.\(UUID().uuidString)"
        store = CredentialStore(service: service)
        try store.clearAll()
    }

    override func tearDownWithError() throws {
        try? store.clearAll()
        store = nil
        try super.tearDownWithError()
    }

    func testSaveReadOverwriteAndDelete() throws {
        try store.save(host: " Example.COM ", username: "user1", password: "pass-one")
        let first = try XCTUnwrap(store.credential(for: "example.com"))
        XCTAssertEqual(first.host, "example.com")
        XCTAssertEqual(first.username, "user1")
        XCTAssertEqual(first.password, "pass-one")

        try store.save(host: "example.com", username: "user2", password: "pass-two")
        let second = try XCTUnwrap(store.credential(for: "example.com"))
        XCTAssertEqual(second.username, "user2")
        XCTAssertEqual(second.password, "pass-two")
        XCTAssertEqual(store.summaries().count, 1)

        try store.delete(host: "EXAMPLE.COM")
        XCTAssertNil(store.credential(for: "example.com"))
        XCTAssertTrue(store.summaries().isEmpty)
    }

    func testSummariesOnlyExposeHostAndUsername() throws {
        try store.save(host: "example.com", username: "user", password: "pass-three")
        let summary = try XCTUnwrap(store.summaries().first)
        XCTAssertEqual(summary.host, "example.com")
        XCTAssertEqual(summary.username, "user")
        // SavedCredentialSummary has no password field at all.
    }

    func testClearAllRemovesEveryHost() throws {
        try store.save(host: "a.example", username: "a", password: "a-pass")
        try store.save(host: "b.example", username: "b", password: "b-pass")
        XCTAssertEqual(store.summaries().count, 2)
        try store.clearAll()
        XCTAssertTrue(store.summaries().isEmpty)
    }

    func testEmptyValuesAreRejected() throws {
        XCTAssertThrowsError(try store.save(host: " ", username: "user", password: "pass-three"))
        XCTAssertThrowsError(try store.save(host: "example.com", username: " ", password: "pass"))
        XCTAssertThrowsError(try store.save(host: "example.com", username: "user", password: ""))
    }

    func testOnlyHTTPAndHTTPSHostsAreAccepted() throws {
        XCTAssertEqual(
            BrowserSession.credentialHost(for: URL(string: "https://Example.COM/login")!),
            "example.com"
        )
        XCTAssertNil(
            BrowserSession.credentialHost(for: URL(string: "http://example.com/login")!),
            "plain HTTP outside loopback must not be eligible for saved credentials"
        )
        XCTAssertEqual(
            BrowserSession.credentialHost(for: URL(string: "http://127.0.0.1:8080/login")!),
            "127.0.0.1"
        )
        XCTAssertEqual(
            BrowserSession.credentialHost(for: URL(string: "http://localhost:8080/login")!),
            "localhost"
        )
    }
}
