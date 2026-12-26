import Foundation
import GoogleSignIn

/// The signed-in Google user, as far as the app needs to know
struct GoogleAccount {
    /// Google's ID for the account, which stays the same when the email address changes
    var id: String?
    let name: String?
    let email: String?
    /// nil when the SDK does not know them, which can happen after a restore
    let grantedScopes: [String]?
}

/// The parts of the Google Sign-In SDK that run without showing anything on screen.
/// A protocol, so tests can stand in for Google.
@MainActor
protocol GoogleSignInClient {
    /// Whether a sign-in is stored on this device, even if it could not be restored yet
    var hasSavedSignIn: Bool { get }
    /// Whether a user is loaded and can be asked for a token
    var hasCurrentUser: Bool { get }
    /// Loads the stored sign-in; may refresh its token over the network.
    /// Must not be called again before it returns: the SDK then forgets the first call.
    func restoreSavedSignIn() async throws -> GoogleAccount
    /// The current user's access token, refreshed first when it is about to expire
    func freshAccessToken() async throws -> String
    func signOut()
}

struct GoogleSignInSDKClient: GoogleSignInClient {
    var hasSavedSignIn: Bool { GIDSignIn.sharedInstance.hasPreviousSignIn() }

    var hasCurrentUser: Bool { GIDSignIn.sharedInstance.currentUser != nil }

    func restoreSavedSignIn() async throws -> GoogleAccount {
        let user = try await GIDSignIn.sharedInstance.restorePreviousSignIn()
        return GoogleAccount(user)
    }

    func freshAccessToken() async throws -> String {
        guard let user = GIDSignIn.sharedInstance.currentUser else { throw DriveError.notAuthenticated }
        do {
            return try await user.refreshTokensIfNeeded().accessToken.tokenString
        } catch {
            // The SDK refreshes a minute early; until then the old token still works
            if let expiration = user.accessToken.expirationDate, expiration > Date() {
                return user.accessToken.tokenString
            }
            throw error
        }
    }

    func signOut() {
        GIDSignIn.sharedInstance.signOut()
    }
}

extension GoogleAccount {
    init(_ user: GIDGoogleUser) {
        self.init(id: user.userID, name: user.profile?.name, email: user.profile?.email, grantedScopes: user.grantedScopes)
    }
}
