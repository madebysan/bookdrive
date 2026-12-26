import Foundation
import GoogleSignIn

/// Wraps Google Sign-In SDK — handles authentication and token management.
/// The access token includes the Drive read-only scope for listing and downloading files.
@MainActor
class GoogleAuthService: ObservableObject {

    @Published var isSignedIn: Bool = false
    @Published var userName: String?
    @Published var userEmail: String?
    @Published var error: String?
    /// Google's ID for the signed-in account. Stored, so it is also known when the app opens
    /// without a connection; cleared on sign-out.
    @Published private(set) var accountID: String?

    /// The current valid access token (refreshed automatically by the SDK)
    var accessToken: String? {
        GIDSignIn.sharedInstance.currentUser?.accessToken.tokenString
    }

    // Drive read-only scope — lets us list folders and download files
    private let driveScope = "https://www.googleapis.com/auth/drive.readonly"

    private let client: GoogleSignInClient

    /// The restore in progress, so concurrent callers wait for it instead of starting another
    private var restoreTask: Task<Void, Never>?
    /// Counts sign-outs, so a restore that was already running cannot sign the user back in
    private var signOutCount = 0

    private let defaults: UserDefaults
    private let accountIDKey = "googleAccountID"

    init(client: GoogleSignInClient? = nil, defaults: UserDefaults = .standard) {
        self.client = client ?? GoogleSignInSDKClient()
        self.defaults = defaults
        accountID = defaults.string(forKey: accountIDKey)
        // Check if the user is already signed in from a previous session
        startRestore()
    }

    /// Attempts to restore a previous sign-in session (persisted by the SDK).
    ///
    /// Without a connection the SDK cannot refresh the token and reports an error, but the
    /// sign-in itself is still stored. That counts as signed in, so downloads stay reachable;
    /// `refreshTokenIfNeeded` tries again later.
    func restorePreviousSignIn() async {
        await startRestore().value
    }

    @discardableResult
    private func startRestore() -> Task<Void, Never> {
        if let restoreTask { return restoreTask }

        let signOutsBefore = signOutCount
        let task = Task {
            let result: Result<GoogleAccount, Error>
            do {
                result = .success(try await client.restoreSavedSignIn())
            } catch {
                result = .failure(error)
            }
            restoreTask = nil

            guard signOutCount == signOutsBefore else {
                // Finishing the restore stored the sign-in again
                if case .success = result { client.signOut() }
                return
            }
            switch result {
            case .success(let account):
                updateUser(account)
                // Ensure we still have the Drive scope
                // Note: grantedScopes can be nil during session restore even when
                // the user is properly authenticated — only sign out if scopes are
                // explicitly present but missing the Drive scope.
                if let scopes = account.grantedScopes, !scopes.contains(driveScope) {
                    isSignedIn = false
                }
            case .failure(let error):
                isSignedIn = client.hasSavedSignIn && !Self.isRejection(error)
            }
        }
        restoreTask = task
        return task
    }

    /// Lets the user in with the stored sign-in while a slow connection still delays the
    /// restore. If Google then rejects the sign-in, `isSignedIn` turns false again.
    func acceptSavedSignInWhileRestoring() {
        guard restoreTask != nil, !isSignedIn, client.hasSavedSignIn else { return }
        isSignedIn = true
    }

    /// Whether the error means the stored sign-in is no longer good, as opposed to Google
    /// being unreachable or answering with something unusable.
    private static func isRejection(_ error: Error) -> Bool {
        // The first is AppAuth's domain for a refused grant, such as access removed by the user
        ["org.openid.appauth.oauth_token", kGIDSignInErrorDomain].contains((error as NSError).domain)
    }

    /// Restores the saved sign-in and waits for it, joining the launch-time restore if that
    /// is still running. True only when Drive can be reached, so background tasks can stop early.
    func restoreSession() async -> Bool {
        if !client.hasCurrentUser { await restorePreviousSignIn() }
        return client.hasCurrentUser && isSignedIn
    }

    /// Initiates the Google Sign-In flow
    func signIn() {
        if let restoreTask {
            // The SDK handles one request at a time
            Task {
                await restoreTask.value
                signIn()
            }
            return
        }
        guard let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let rootVC = windowScene.windows.first?.rootViewController else {
            error = "Cannot find root view controller"
            return
        }

        // Request Drive read-only scope during sign-in
        let config = GIDConfiguration(clientID: Bundle.main.object(forInfoDictionaryKey: "GIDClientID") as? String ?? "")
        GIDSignIn.sharedInstance.configuration = config

        GIDSignIn.sharedInstance.signIn(withPresenting: rootVC, hint: nil, additionalScopes: [driveScope]) { [weak self] result, error in
            Task { @MainActor in
                guard let self = self else { return }
                if let error = error {
                    self.error = error.localizedDescription
                    return
                }
                if let user = result?.user {
                    self.finishSignIn(GoogleAccount(user))
                }
            }
        }
    }

    /// Google lets people sign in without allowing access to Drive. The app has nothing to show
    /// then, so this stays on the sign-in screen and says what is missing.
    func finishSignIn(_ account: GoogleAccount) {
        if let scopes = account.grantedScopes, !scopes.contains(driveScope) {
            client.signOut()
            error = "Bookdrive needs access to Google Drive to find your books. Sign in again and allow it."
            return
        }
        updateUser(account)
    }

    /// Signs out and clears state
    func signOut() {
        signOutCount += 1
        client.signOut()
        isSignedIn = false
        userName = nil
        userEmail = nil
        setAccountID(nil)
    }

    /// Returns a usable access token, refreshing it if it expires soon. Also finishes a
    /// restore that failed for lack of a connection, so Drive works again once online.
    func refreshTokenIfNeeded() async -> String? {
        if !client.hasCurrentUser {
            guard isSignedIn || restoreTask != nil else { return nil }
            await restorePreviousSignIn()
            guard client.hasCurrentUser else { return nil }
        }
        return try? await client.freshAccessToken()
    }

    /// Handles the OAuth redirect URL from Google
    func handleURL(_ url: URL) -> Bool {
        return GIDSignIn.sharedInstance.handle(url)
    }

    // MARK: - Private

    private func setAccountID(_ id: String?) {
        accountID = id
        defaults.set(id, forKey: accountIDKey)
    }

    private func updateUser(_ account: GoogleAccount) {
        // Before `isSignedIn`, which opens a library of this account
        setAccountID(account.id)
        isSignedIn = true
        userName = account.name
        userEmail = account.email
        error = nil
    }
}
