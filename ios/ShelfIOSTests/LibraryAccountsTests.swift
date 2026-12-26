import XCTest
import CoreData
@testable import ShelfIOS

/// Which libraries a signed-in Google account sees, and what stays apart between accounts.
@MainActor
final class LibraryAccountsTests: XCTestCase {

    private var context: NSManagedObjectContext!
    private var accounts: LibraryAccounts!
    private var app: AppViewModel!
    private let suite = "LibraryAccountsTests"
    private let archive = RemovedBookArchive(
        url: FileManager.default.temporaryDirectory.appendingPathComponent("LibraryAccountsTests-RemovedBooks.json")
    )

    override func setUp() async throws {
        clearActiveLibrary()
        UserDefaults().removePersistentDomain(forName: suite)
        context = TestStore.makeContext()
        accounts = LibraryAccounts(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        app = AppViewModel(context: context, accounts: accounts, removedBooks: archive)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: archive.url)
        clearActiveLibrary()
        UserDefaults().removePersistentDomain(forName: suite)
    }

    private func clearActiveLibrary() {
        UserDefaults.standard.removeObject(forKey: "activeLibraryId")
        NSUbiquitousKeyValueStore.default.removeObject(forKey: "activeLibraryId")
    }

    private func signIn(_ account: String) {
        app.currentAccountID = account
        app.updateState(isSignedIn: true)
    }

    private func signOut() {
        app.handleSignOut()
        app.currentAccountID = nil
        app.updateState(isSignedIn: false)
    }

    func testAnotherAccountDoesNotSeeTheLibrary() {
        signIn("anna")
        app.addLibrary(folderId: "folder-1", folderName: "Anna's books")
        signOut()

        signIn("ben")
        XCTAssertEqual(app.state, .needsFolder)
        XCTAssertTrue(app.allLibraries.isEmpty)
        signOut()

        signIn("anna")
        XCTAssertEqual(app.state, .ready)
        XCTAssertEqual(app.activeLibrary?.name, "Anna's books")
    }

    func testLibrariesFromEarlierVersionsGoToTheAccountThatSignsOut() {
        let old = TestStore.makeLibrary(in: context)
        signIn("anna")
        XCTAssertEqual(app.activeLibrary, old, "still there after the update")
        signOut()

        signIn("ben")
        XCTAssertEqual(app.state, .needsFolder)
    }

    func testChoosingASharedFolderGivesBothAccountsTheLibrary() throws {
        signIn("anna")
        app.addLibrary(folderId: "shared", folderName: "Shared")
        let library = try XCTUnwrap(app.activeLibrary)
        signOut()

        signIn("ben")
        app.addLibrary(folderId: "shared", folderName: "Shared")
        XCTAssertEqual(app.activeLibrary, library)
        XCTAssertEqual(accounts.accounts(for: library.id), ["anna", "ben"])
    }

    func testTheTopLevelOfDriveIsALibraryOfItsOwnForEachAccount() {
        signIn("anna")
        app.addLibrary(folderId: "root", folderName: "Google Drive")
        let annas = app.activeLibrary
        signOut()

        signIn("ben")
        app.addLibrary(folderId: "root", folderName: "Google Drive")
        XCTAssertNotNil(app.activeLibrary)
        XCTAssertNotEqual(app.activeLibrary, annas)
    }

    func testAnotherDeviceCannotOpenTheLibraryOnASignedOutPhone() throws {
        signIn("anna")
        app.addLibrary(folderId: "folder-1", folderName: "Books")
        let id = try XCTUnwrap(app.activeLibraryId?.uuidString)
        signOut()

        app.openLibrary(chosenOnAnotherDevice: id)
        XCTAssertEqual(app.state, .signedOut)

        // Nor when the library has no account yet
        accounts.forget(UUID(uuidString: id))
        app.refreshLibraries()
        app.openLibrary(chosenOnAnotherDevice: id)
        XCTAssertEqual(app.state, .signedOut)
    }

    func testRemovingALibraryDeletesOnlyItsOwnDownloads() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previous = DownloadManager.storageDirectory
        DownloadManager.storageDirectory = folder
        defer {
            DownloadManager.storageDirectory = previous
            try? FileManager.default.removeItem(at: folder)
        }
        signIn("anna")
        let removed = TestStore.makeLibrary(in: context, folderId: "folder-1")
        let kept = TestStore.makeLibrary(in: context, folderId: "folder-2")
        let own = TestStore.makeBook(in: context, library: removed, driveFileId: "own")
        let shared = TestStore.makeBook(in: context, library: removed, driveFileId: "shared")
        TestStore.makeBook(in: context, library: kept, driveFileId: "shared")
        let ownFile = try XCTUnwrap(own.localFileURL), sharedFile = try XCTUnwrap(shared.localFileURL)
        try Data([1]).write(to: ownFile)
        try Data([1]).write(to: sharedFile)

        app.removeLibrary(removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ownFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sharedFile.path))
    }

    func testRemovingALibraryForgetsTheHistoryOfItsRemovedBooks() throws {
        signIn("anna")
        for folderId in ["folder-1", "folder-2"] {
            let library = TestStore.makeLibrary(in: context, name: folderId, folderId: folderId)
            let book = TestStore.makeBook(
                in: context, library: library, driveFileId: "file-\(folderId)", playbackPosition: 60, lastPlayedDate: Date()
            )
            try archive.update(removed: [book], listed: [], folderId: folderId)
        }
        XCTAssertEqual(try archive.load().entries.count, 2)
        app.refreshLibraries()

        app.removeLibrary(try XCTUnwrap(app.allLibraries.first { $0.folderPath == "folder-1" }))
        XCTAssertEqual(try archive.load().entries.map(\.folderId), ["folder-2"])
    }

    func testListingOfAnotherDriveIsRecognised() {
        func listing(_ ids: String...) -> [(file: DriveItem, subfolder: String?)] {
            ids.map { (DriveItem(id: $0, name: "\($0).mp3", mimeType: "audio/mpeg", size: nil, modifiedTime: nil), nil) }
        }
        let root = TestStore.makeLibrary(in: context, folderId: "root")
        XCTAssertFalse(LibrarySync.isFromAnotherDrive(listing("a"), library: root, context: context), "a new library")
        TestStore.makeBook(in: context, library: root, driveFileId: "a")

        XCTAssertFalse(LibrarySync.isFromAnotherDrive(listing("a", "b"), library: root, context: context))
        XCTAssertTrue(LibrarySync.isFromAnotherDrive(listing("x"), library: root, context: context))
        XCTAssertTrue(LibrarySync.isFromAnotherDrive([], library: root, context: context))

        let folder = TestStore.makeLibrary(in: context, folderId: "folder-1")
        TestStore.makeBook(in: context, library: folder, driveFileId: "a")
        XCTAssertFalse(LibrarySync.isFromAnotherDrive(listing("x"), library: folder, context: context))
    }

    func testSigningInWithoutDriveAccessStaysOnTheSignInScreen() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let auth = GoogleAuthService(client: FakeGoogle(), defaults: defaults)
        auth.finishSignIn(GoogleAccount(id: "anna", name: nil, email: nil, grantedScopes: ["email"]))
        XCTAssertFalse(auth.isSignedIn)
        XCTAssertNotNil(auth.error)
        XCTAssertNil(auth.accountID)

        auth.finishSignIn(GoogleAccount(
            id: "anna", name: nil, email: nil, grantedScopes: ["https://www.googleapis.com/auth/drive.readonly"]
        ))
        XCTAssertTrue(auth.isSignedIn)
        XCTAssertNil(auth.error)

        // Known again at the next launch, also offline; forgotten after signing out
        XCTAssertEqual(GoogleAuthService(client: FakeGoogle(), defaults: defaults).accountID, "anna")
        auth.signOut()
        XCTAssertNil(GoogleAuthService(client: FakeGoogle(), defaults: defaults).accountID)
    }
}
