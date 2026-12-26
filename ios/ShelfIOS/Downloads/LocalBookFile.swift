import AVFoundation
import Combine
import CoreData
import Foundation

/// Names the downloaded copy of a book, and decides which book a file on disk belongs to.
///
/// Files are named by Drive file ID, because two books can share a file name ("Part 01.mp3").
/// Only the extension comes from Drive's name; AVFoundation needs one to open a local file.
enum LocalBookFile {

    /// "<drive file ID>.<extension>", safe to use as a single path component
    static func name(driveFileId: String, fileName: String) -> String {
        // Drive IDs only use these characters; anything else is escaped rather than trusted
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        let base = driveFileId.addingPercentEncoding(withAllowedCharacters: allowed) ?? "file"
        let ext = safeExtension(of: fileName)
        return ext.isEmpty ? base : "\(base).\(ext)"
    }

    static func url(driveFileId: String, fileName: String) -> URL {
        DownloadManager.audiobooksDirectory.appendingPathComponent(name(driveFileId: driveFileId, fileName: fileName))
    }

    /// The part after the last dot, or "" when it does not look like a file extension
    private static func safeExtension(of fileName: String) -> String {
        guard let dot = fileName.lastIndex(of: ".") else { return "" }
        let ext = fileName[fileName.index(after: dot)...].trimmingCharacters(in: .whitespaces).lowercased()
        let isPlain = ext.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) }
        return isPlain && ext.count <= 8 ? ext : ""
    }

    // MARK: - What is on this device

    /// Sends when files were added or removed
    static let changes = PassthroughSubject<Void, Never>()

    /// Names of the files on this device by Drive file ID. Read from disk once after each
    /// change, so that lists can ask about every book. Only used on the main thread.
    private nonisolated(unsafe) static var storedNames: [String: Set<String>]?

    /// Whether this book's download is on this device
    static func isOnDevice(_ book: Book) -> Bool {
        guard let driveId = book.driveFileId, !driveId.isEmpty else { return false }
        let stored = storedNames ?? readStoredNames()
        return stored[driveId]?.contains(name(driveFileId: driveId, fileName: book.filePath ?? "")) ?? false
    }

    /// Call after adding or removing files
    static func filesChanged() {
        storedNames = nil
        changes.send()
    }

    private static func readStoredNames() -> [String: Set<String>] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: DownloadManager.audiobooksDirectory.path)) ?? []
        let stored = Dictionary(grouping: names, by: driveFileId(inName:)).mapValues { Set($0) }
        storedNames = stored
        return stored
    }

    /// The Drive file ID in a file name made by `name`
    private static func driveFileId(inName name: String) -> String {
        let base = String(name.prefix { $0 != "." })
        return base.removingPercentEncoding ?? base
    }

    // MARK: - Deleting

    /// Deletes a book's downloaded file. A Drive file that is in two libraries is stored once,
    /// so it is then no longer downloaded in the other library either.
    static func delete(for book: Book) {
        guard let url = book.localFileURL else { return }
        // Also when the file is already gone, so the book does not keep its tick
        try? FileManager.default.removeItem(at: url)
        filesChanged()
    }

    /// The files of a library's books that no other library uses. An old-style name that a book
    /// elsewhere shares is left out too, because the file could be that book's.
    static func files(usedOnlyBy library: Library, in context: NSManagedObjectContext) -> [URL] {
        let request: NSFetchRequest<Book> = Book.fetchRequest()
        guard let allBooks = try? context.fetch(request) else { return [] }
        let books = allBooks.filter { $0.library == library }
        let others = allBooks.filter { $0.library != library }
        let namesInUse = Set(others.compactMap { $0.localFileURL?.lastPathComponent }).union(others.compactMap(\.filePath))
        return books.compactMap(\.localFileURL).filter { !namesInUse.contains($0.lastPathComponent) }
    }

    static func delete(_ files: [URL]) {
        for url in files { try? FileManager.default.removeItem(at: url) }
        filesChanged()
    }

    /// Deletes files that no book uses, such as the old copy of a file that was replaced in
    /// Drive. A file stays if it is named after the Drive ID of a book in any library, or has
    /// an old-style name that a book outside `books` shares, because it could be that book's.
    static func deleteUnusedFiles(clearing books: [Book], in context: NSManagedObjectContext) {
        let directory = DownloadManager.audiobooksDirectory
        let request: NSFetchRequest<Book> = Book.fetchRequest()
        guard let allBooks = try? context.fetch(request),
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        let cleared = Set(books.map(\.objectID))
        let usedNames = Set(allBooks.compactMap { $0.localFileURL?.lastPathComponent })
            .union(allBooks.filter { !cleared.contains($0.objectID) }.compactMap(\.filePath))
        for name in names where !usedNames.contains(name) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        filesChanged()
    }

    // MARK: - Files from versions that used the Drive file name

    /// Renames downloads stored under their Drive file name, so they keep working.
    ///
    /// When several books share the old name, the file goes to the one book whose size in
    /// Drive matches it. If that does not single out a book, or the file is clearly another
    /// recording than the only book with its name, nobody gets it: it stays on disk, because
    /// it is not known whose it is, and is not looked at again. When one of its books leaves
    /// Drive, the one that is left could otherwise be taken for the owner. The same goes for a
    /// file whose book has a newer download.
    ///
    /// Earlier versions set `isDownloaded`. A file stays as it is when none of its books is
    /// marked, because the user may have removed the download on another device. The marks sync
    /// between devices, the files do not, so nothing is changed in them here.
    static func adoptLegacyFiles(in context: NSManagedObjectContext) {
        let fileManager = FileManager.default
        for (url, sharers) in legacyFiles(in: context) where sharers.contains(where: \.isDownloaded) {
            let owners = owners(of: url, among: sharers)
            guard let owner = owners.first(where: \.isDownloaded) ?? owners.first,
                  let destination = owner.localFileURL, !fileManager.fileExists(atPath: destination.path) else {
                unclaimedNames.append(url.lastPathComponent)
                continue
            }
            do {
                try fileManager.moveItem(at: url, to: destination)
            } catch {
                print("[Shelf] Could not rename download: \(error.localizedDescription)")
            }
        }
        filesChanged()
    }

    /// Names of old files on this device that belong to no book, or to one with a newer download
    private static var unclaimedNames: [String] {
        get { UserDefaults.standard.stringArray(forKey: "unclaimedOldDownloads") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "unclaimedOldDownloads") }
    }

    /// Files whose name is the Drive file name of at least one book, with all those books
    private static func legacyFiles(in context: NSManagedObjectContext) -> [(url: URL, sharers: [Book])] {
        let directory = DownloadManager.audiobooksDirectory
        guard var names = try? FileManager.default.contentsOfDirectory(atPath: directory.path), !names.isEmpty else { return [] }

        // Most launches end here: every file already has its new name
        let downloaded: NSFetchRequest<Book> = Book.fetchRequest()
        downloaded.predicate = NSPredicate(format: "driveFileId IN %@", names.map(driveFileId(inName:)))
        let settledNames = Set(((try? context.fetch(downloaded)) ?? []).compactMap { $0.localFileURL?.lastPathComponent })
            .union(unclaimedNames)
        names.removeAll { settledNames.contains($0) }
        guard !names.isEmpty else { return [] }

        // The file system treats both Unicode spellings of an accent as one name; the store does not
        let spellings = names.flatMap { [$0, $0.precomposedStringWithCanonicalMapping, $0.decomposedStringWithCanonicalMapping] }
        let request: NSFetchRequest<Book> = Book.fetchRequest()
        request.predicate = NSPredicate(format: "filePath IN %@", spellings)
        let sharers = Dictionary(grouping: (try? context.fetch(request)) ?? []) { $0.filePath ?? "" }
        return names.compactMap { name in
            sharers[name].map { (directory.appendingPathComponent(name), $0) }
        }
    }

    /// The entries for the one Drive file that `url` must be a copy of, or none if that is
    /// not certain. A Drive file has several entries when it is in several libraries.
    private static func owners(of url: URL, among sharers: [Book]) -> [Book] {
        let driveFiles = Dictionary(grouping: sharers) { $0.driveFileId ?? $0.objectID.uriRepresentation().absoluteString }
        if driveFiles.count == 1 { return isAnotherRecording(url, than: sharers) ? [] : sharers }

        guard sharers.allSatisfy({ $0.fileSize > 0 }),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return [] }
        let matches = driveFiles.values.filter { entries in entries.contains { $0.fileSize == Int64(size) } }
        return matches.count == 1 ? matches[0] : []
    }

    /// Whether the file is too long or too short to be this book, for example because it came
    /// from a book of the same name that has since been removed. A different size alone proves
    /// nothing: the file in Drive may have been retagged after the download.
    private static func isAnotherRecording(_ url: URL, than entries: [Book]) -> Bool {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        guard !entries.contains(where: { $0.fileSize == size }),
              let expected = entries.first(where: { $0.duration > 0 })?.duration,
              let file = try? AVAudioFile(forReading: url) else { return false }
        let actual = Double(file.length) / file.fileFormat.sampleRate
        return abs(actual - expected) > expected * 0.05
    }
}
