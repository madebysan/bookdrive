import XCTest
@testable import ShelfIOS

/// Which screen a stored Google sign-in leads to, with and without a connection.
@MainActor
final class GoogleAuthTests: XCTestCase {

    private let offline = NSError(domain: "org.openid.appauth.general", code: -5)
    private let rejected = NSError(domain: "org.openid.appauth.oauth_token", code: -10)

    func testOfflineLaunchWithASavedSignInStaysSignedIn() async {
        let client = FakeGoogle(hasSavedSignIn: true, restoreError: offline)
        let auth = GoogleAuthService(client: client)
        await auth.restorePreviousSignIn()

        XCTAssertTrue(auth.isSignedIn)
        let token = await auth.refreshTokenIfNeeded()
        XCTAssertNil(token)
        XCTAssertTrue(auth.isSignedIn)
    }

    func testDriveAccessReturnsOnceOnline() async {
        let client = FakeGoogle(hasSavedSignIn: true, restoreError: offline)
        let auth = GoogleAuthService(client: client)
        await auth.restorePreviousSignIn()

        client.restoreError = nil
        let token = await auth.refreshTokenIfNeeded()
        XCTAssertEqual(token, "token")
        XCTAssertEqual(auth.userEmail, "reader@example.com")
    }

    func testRejectedOrMissingSignInShowsTheSignInScreen() async {
        let revoked = GoogleAuthService(client: FakeGoogle(hasSavedSignIn: true, restoreError: rejected))
        await revoked.restorePreviousSignIn()
        XCTAssertFalse(revoked.isSignedIn)

        let missing = GoogleAuthService(client: FakeGoogle(hasSavedSignIn: false, restoreError: NSError(domain: "com.google.GIDSignIn", code: -4)))
        await missing.restorePreviousSignIn()
        XCTAssertFalse(missing.isSignedIn)
    }

    func testRejectionFoundOutLaterEndsTheSession() async {
        let client = FakeGoogle(hasSavedSignIn: true, restoreError: offline)
        let auth = GoogleAuthService(client: client)
        await auth.restorePreviousSignIn()
        client.restoreError = rejected

        _ = await auth.refreshTokenIfNeeded()
        XCTAssertFalse(auth.isSignedIn)
    }

    func testSlowRestoreLetsTheUserInWithoutStartingASecondOne() async {
        let client = FakeGoogle(hasSavedSignIn: true, restoreError: rejected)
        client.isHeld = true
        let auth = GoogleAuthService(client: client)
        await waitUntil("restore runs") { client.restoreCount == 1 }
        XCTAssertFalse(auth.isSignedIn)

        auth.acceptSavedSignInWhileRestoring()
        XCTAssertTrue(auth.isSignedIn)

        async let token = auth.refreshTokenIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))
        client.isHeld = false
        let result = await token
        XCTAssertNil(result)
        XCTAssertEqual(client.restoreCount, 1)
        XCTAssertFalse(auth.isSignedIn, "Google rejected the sign-in after all")
    }

    func testBackgroundRestoreJoinsTheLaunchRestore() async {
        let client = FakeGoogle(hasSavedSignIn: true, restoreError: nil)
        client.isHeld = true
        let auth = GoogleAuthService(client: client)
        await waitUntil("restore runs") { client.restoreCount == 1 }

        async let restored = auth.restoreSession()
        try? await Task.sleep(for: .milliseconds(100))
        client.isHeld = false
        let result = await restored
        XCTAssertTrue(result)
        XCTAssertEqual(client.restoreCount, 1)

        let offlineAuth = GoogleAuthService(client: FakeGoogle(hasSavedSignIn: true, restoreError: offline))
        let offlineResult = await offlineAuth.restoreSession()
        XCTAssertFalse(offlineResult)
        XCTAssertTrue(offlineAuth.isSignedIn)
    }

    func testSignOutWinsOverARestoreThatFinishesLater() async {
        let client = FakeGoogle(hasSavedSignIn: true, restoreError: nil)
        client.isHeld = true
        let auth = GoogleAuthService(client: client)
        await waitUntil("restore runs") { client.restoreCount == 1 }
        auth.acceptSavedSignInWhileRestoring()

        auth.signOut()
        client.isHeld = false
        await waitUntil("the late sign-in is undone") { client.signOutCount == 2 }

        XCTAssertFalse(auth.isSignedIn)
        XCTAssertFalse(client.hasSavedSignIn)
        let token = await auth.refreshTokenIfNeeded()
        XCTAssertNil(token)
        XCTAssertEqual(client.restoreCount, 1)
    }
}

@MainActor
final class FakeGoogle: GoogleSignInClient {
    var hasSavedSignIn: Bool
    var hasCurrentUser = false
    var restoreError: Error?
    /// While true, a restore does not finish
    var isHeld = false
    private(set) var restoreCount = 0
    private(set) var signOutCount = 0

    init(hasSavedSignIn: Bool = false, restoreError: Error? = NSError(domain: "com.google.GIDSignIn", code: -4)) {
        self.hasSavedSignIn = hasSavedSignIn
        self.restoreError = restoreError
    }

    func restoreSavedSignIn() async throws -> GoogleAccount {
        restoreCount += 1
        while isHeld { try? await Task.sleep(for: .milliseconds(20)) }
        if let restoreError { throw restoreError }
        hasSavedSignIn = true
        hasCurrentUser = true
        return GoogleAccount(name: "Reader", email: "reader@example.com", grantedScopes: nil)
    }

    func freshAccessToken() async throws -> String { "token" }

    func signOut() {
        signOutCount += 1
        hasSavedSignIn = false
        hasCurrentUser = false
    }
}
