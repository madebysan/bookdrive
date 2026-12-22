import XCTest
@testable import ShelfIOS

/// Request authorization and Drive item classification for the Drive source.
final class DriveAccessTests: XCTestCase {

    // MARK: Credentials

    func testBearerCredentialUsesAuthorizationHeader() {
        var request = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files")!)
        DriveCredential.bearer("tok").apply(to: &request)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        XCTAssertFalse(request.url!.absoluteString.contains("key="))
    }

    func testMediaURLAndAssetHeaders() {
        let credential = DriveCredential.bearer("tok")
        XCTAssertTrue(credential.mediaURL(for: "file1").absoluteString.hasSuffix("/files/file1?alt=media"))
        XCTAssertEqual(credential.assetHeaders, ["Authorization": "Bearer tok"])
    }

    // MARK: Listing

    @MainActor
    func testRecursiveListingKnowsTheWholePathOfEachFile() async throws {
        let drive = FakeDrive(auth: GoogleAuthService(client: FakeGoogle()))
        let results = try await drive.listMediaFilesRecursive(in: "library", credential: .bearer("t"))

        let found = Dictionary(uniqueKeysWithValues: results.map { ($0.file.id, $0) })
        XCTAssertEqual(found["library-file"]?.file.folderPath, [])
        XCTAssertNil(found["library-file"]?.subfolder)
        XCTAssertEqual(found["Dune-file"]?.file.folderPath, ["Dune"])
        XCTAssertEqual(found["Dune-CD1-file"]?.file.folderPath, ["Dune", "CD1"])
        XCTAssertEqual(found["Dune-CD1-file"]?.subfolder, "CD1")
        XCTAssertEqual(found["library-file"]?.file.parentId, "library")
        XCTAssertEqual(found["Dune-CD1-file"]?.file.parentId, "Dune-CD1")
    }

    // MARK: Drive items

    func testMediaDetectionByMimeTypeAndExtension() {
        XCTAssertTrue(DriveItem(id: "1", name: "a", mimeType: "audio/mpeg", size: 1, modifiedTime: nil).isMediaFile)
        XCTAssertTrue(DriveItem(id: "2", name: "book.m4b", mimeType: "application/octet-stream", size: 1, modifiedTime: nil).isMediaFile)
        XCTAssertFalse(DriveItem(id: "3", name: "notes.txt", mimeType: "text/plain", size: 1, modifiedTime: nil).isMediaFile)

        let folder = DriveItem(id: "4", name: "Folder", mimeType: "application/vnd.google-apps.folder", size: nil, modifiedTime: nil)
        XCTAssertTrue(folder.isFolder)
        XCTAssertFalse(folder.isMediaFile)
    }
}

/// library > Dune > CD1, with one file in each
private final class FakeDrive: GoogleDriveService {
    override func listFolders(in parentId: String, credential: DriveCredential) async throws -> [DriveItem] {
        let children = ["library": ("Dune", "Dune"), "Dune": ("Dune-CD1", "CD1")]
        return children[parentId].map { id, name in
            [DriveItem(id: id, name: name, mimeType: "application/vnd.google-apps.folder", size: nil, modifiedTime: nil)]
        } ?? []
    }

    override func listMediaFiles(in folderId: String, credential: DriveCredential) async throws -> [DriveItem] {
        [DriveItem(id: "\(folderId)-file", name: "01.mp3", mimeType: "audio/mpeg", size: 1, modifiedTime: nil)]
    }
}
