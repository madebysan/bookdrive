import Foundation
import SwiftUI
import Combine
import CoreData

/// Bridges the AudioPlayerService with the UI, manages chapter data.
/// Supports both local and streaming playback via Google Drive.
@MainActor
class PlayerViewModel: ObservableObject {

    // MARK: - Published State

    @Published var currentBook: Book?
    @Published var chapters: [ChapterInfo] = []
    @Published var currentChapterIndex: Int = 0
    @Published var showChapterList: Bool = false
    @Published var bookmarks: [Bookmark] = []
    @Published var showBookmarkList: Bool = false
    @Published var showAddBookmark: Bool = false
    @Published var showFullPlayer: Bool = false
    @Published var isDiscoverMode: Bool = false

    let audioService: AudioPlayerService
    private let driveService: GoogleDriveService
    /// Prepares the last chosen book; a newer choice cancels it
    private var openTask: Task<Void, Never>?
    /// Reference to the library for discover mode (set externally)
    weak var libraryVM: LibraryViewModel?

    init(audioService: AudioPlayerService, driveService: GoogleDriveService) {
        self.audioService = audioService
        self.driveService = driveService

        // Playback state (currentTime, isPlaying, ...) is observed directly from
        // AudioPlayerService by the views that need it. Forwarding it here used to
        // redraw the entire library twice a second while anything was playing.

        // Streams ask for a fresh token each time they are opened
        audioService.credentialProvider = { [driveService] book in
            await driveService.credential(for: book.library)
        }
    }

    // MARK: - Playback

    /// Opens a book for playback (loads chapters, starts playing).
    /// Works for both downloaded (local) and non-downloaded (streaming) books.
    func openBook(_ book: Book) {
        // Exit discover mode if opening a book normally
        isDiscoverMode = false
        open(book, from: .savedPlace)
    }

    /// Closes the player and forgets the book, for example on sign-out
    func close() {
        openTask?.cancel()
        audioService.close()
        showFullPlayer = false
        isDiscoverMode = false
        currentBook = nil
    }

    /// Shows the player for a book, loads its chapters and bookmarks, then plays it
    private func open(_ book: Book, from start: AudioPlayerService.StartingPoint) {
        let savesProgress = !isDiscoverMode
        currentBook = book
        showFullPlayer = true

        openTask?.cancel()
        audioService.cancelLoad()
        openTask = Task {
            let bookChapters = await loadChapters(for: book)
            guard !Task.isCancelled else { return }
            chapters = bookChapters
            loadBookmarks(for: book)
            audioService.play(book: book, from: start, savesProgress: savesProgress)
        }
    }

    /// Reads chapters from the local file if downloaded, or remotely
    private func loadChapters(for book: Book) async -> [ChapterInfo] {
        guard book.hasChapters else { return [] }
        if !book.willStream, let localURL = book.localFileURL {
            return await MetadataExtractor.extractChapters(from: localURL)
        }
        guard let driveId = book.driveFileId,
              let credential = await driveService.credential(for: book.library) else { return [] }
        return await MetadataExtractor.extractRemoteChapters(driveFileId: driveId, credential: credential)
    }

    /// Current chapter name based on playback position
    var currentChapterName: String? {
        guard !chapters.isEmpty else { return nil }
        let time = audioService.currentTime
        if let chapter = chapters.last(where: { $0.startTime <= time }) {
            return chapter.title
        }
        return chapters.first?.title
    }

    /// Updates the current chapter index based on playback position
    func updateCurrentChapter() {
        let time = audioService.currentTime
        if let index = chapters.lastIndex(where: { $0.startTime <= time }) {
            let oldIndex = currentChapterIndex
            currentChapterIndex = index
            // Notify sleep timer if chapter changed (for "End of Chapter" mode)
            if oldIndex != index {
                audioService.checkEndOfChapterSleep(oldChapterIndex: oldIndex, newChapterIndex: index)
            }
        }
    }

    // MARK: - Sleep Timer

    /// Sets the sleep timer
    func setSleepTimer(option: AudioPlayerService.SleepTimerOption) {
        audioService.setSleepTimer(option: option)
    }

    /// Cancels the sleep timer
    func cancelSleepTimer() {
        audioService.cancelSleepTimer()
    }

    /// Jumps to a specific chapter
    func goToChapter(_ chapter: ChapterInfo) {
        audioService.seek(to: chapter.startTime)
    }

    // MARK: - Discover Mode

    /// Starts discover mode: picks a random book, plays from a random position
    func discoverRandomBook() {
        guard let libraryVM = libraryVM else { return }
        let eligible = libraryVM.books.filter { !$0.isHidden }
        guard !eligible.isEmpty else { return }

        let randomBook = eligible.randomElement()!
        isDiscoverMode = true
        // Start at a random position between 10% and 80% of duration
        open(randomBook, from: .fraction(.random(in: 0.1...0.8)))
    }

    /// Exit discover mode
    func exitDiscoverMode() {
        isDiscoverMode = false
        openTask?.cancel()
        audioService.stop()
        showFullPlayer = false
        currentBook = nil
    }

    /// True if the current media is a video file
    var isVideoContent: Bool { currentBook?.isVideo ?? false }

    /// Speed display label
    var speedLabel: String {
        let rate = audioService.playbackRate
        if rate == Float(Int(rate)) {
            return "\(Int(rate))x"
        }
        return String(format: "%.2gx", rate)
    }

    // MARK: - Bookmarks

    /// Loads bookmarks for the given book from Core Data, sorted by timestamp
    func loadBookmarks(for book: Book) {
        guard let bookmarkSet = book.bookmarks as? Set<Bookmark> else {
            bookmarks = []
            return
        }
        bookmarks = bookmarkSet.sorted { $0.timestamp < $1.timestamp }
    }

    /// Adds a new bookmark at the current playback position
    func addBookmark(name: String, note: String?) {
        guard let book = currentBook else { return }
        let context = book.managedObjectContext ?? PersistenceController.shared.container.viewContext

        let bookmark = Bookmark(context: context)
        bookmark.id = UUID()
        bookmark.timestamp = audioService.currentTime
        bookmark.name = name
        bookmark.note = note
        bookmark.createdDate = Date()
        bookmark.book = book

        PersistenceController.shared.save()
        loadBookmarks(for: book)
    }

    /// Deletes a bookmark from Core Data
    func deleteBookmark(_ bookmark: Bookmark) {
        guard let book = currentBook else { return }
        let context = bookmark.managedObjectContext ?? PersistenceController.shared.container.viewContext
        context.delete(bookmark)
        PersistenceController.shared.save()
        loadBookmarks(for: book)
    }

    /// Seeks playback to a bookmark's timestamp
    func jumpToBookmark(_ bookmark: Bookmark) {
        audioService.seek(to: bookmark.timestamp)
    }
}

// Safe array indexing
extension Collection {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
