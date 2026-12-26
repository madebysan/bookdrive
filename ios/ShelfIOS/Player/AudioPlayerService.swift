import Foundation
import AVFoundation
import MediaPlayer
import UIKit

/// Manages audio and video playback using AVPlayer with Now Playing and remote command integration.
/// Supports both local files and streaming from Google Drive with authenticated AVURLAsset.
@MainActor
class AudioPlayerService: ObservableObject {

    // MARK: - Published State

    @Published var isPlaying: Bool = false
    @Published var isLoading: Bool = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var playbackRate: Float = 1.0
    @Published var playbackError: String?

    // MARK: - Sleep Timer

    @Published var sleepTimerRemaining: TimeInterval = 0
    @Published var isSleepTimerActive: Bool = false

    /// Options for the sleep timer
    enum SleepTimerOption: String, CaseIterable, Identifiable {
        case fifteen = "15 min"
        case thirty = "30 min"
        case fortyFive = "45 min"
        case sixty = "1 hour"
        case endOfChapter = "End of Chapter"

        var id: String { rawValue }

        /// Minutes for timed options, nil for End of Chapter
        var minutes: Int? {
            switch self {
            case .fifteen: return 15
            case .thirty: return 30
            case .fortyFive: return 45
            case .sixty: return 60
            case .endOfChapter: return nil
            }
        }
    }

    private var sleepTimer: Timer?
    private var sleepTimerEndOfChapter: Bool = false
    private var volumeBeforeSleep: Float = 1.0

    // MARK: - Private

    private(set) var player: AVPlayer?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var currentBook: Book?
    private var saveTimer: Timer?

    /// The load that will make `currentBook` audible. Every newer load cancels it.
    private var loadTask: Task<Void, Never>?
    /// True once the player holds `currentBook`'s audio and has reached its starting place.
    /// Before that, `currentTime` says nothing about the book, so nothing is saved from it.
    private var hasReachedPlace = false
    /// False while sampling in Discover, which must leave the book's own progress alone
    private var savesProgress = true
    /// Where the user asked to go and the player has not arrived yet
    private var pendingSeek: Double?

    /// Set by PlayerViewModel; asked for each time a book has to stream
    var credentialProvider: (Book) async -> DriveCredential? = { _ in nil }

    /// How streams are opened and checked; tests replace it
    struct StreamSource {
        var makeAsset: (_ driveFileId: String, _ credential: DriveCredential) async -> AVURLAsset = {
            await MetadataExtractor.remoteAsset(driveFileId: $0, credential: $1)
        }
        var isRefused: (_ url: URL, _ driveFileId: String, _ credential: DriveCredential) async -> Bool = {
            await GoogleDriveService.isStreamRefused(url: $0, driveFileId: $1, credential: $2)
        }
        /// How long playback may wait for data before the stream is checked
        var stallDelay: Duration = .seconds(10)
    }
    private let streamSource: StreamSource

    // Available playback speeds
    static let speeds: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    // MARK: - Lifecycle

    init(streamSource: StreamSource = StreamSource()) {
        self.streamSource = streamSource
        // Restore saved playback speed
        let savedRate = UserDefaults.standard.float(forKey: "playbackRate")
        if savedRate > 0 {
            playbackRate = savedRate
        }
        setupAudioSession()
        setupRemoteCommands()
    }

    // MARK: - Audio Session (iOS-specific)

    /// Configures the audio session for background playback
    private func setupAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } catch {
            print("Failed to set up audio session: \(error)")
        }
    }

    // MARK: - Playback Controls

    /// Where a book starts once it is loaded
    enum StartingPoint {
        case savedPlace
        case time(Double)
        /// Part of the book's duration, 0 to 1
        case fraction(Double)
    }

    /// Loads and plays a book, by default from its saved position.
    /// If the book is downloaded, plays from local storage; otherwise streams from Google Drive.
    /// Pass `savesProgress: false` to sample a book without touching its progress.
    func play(book: Book, from start: StartingPoint = .savedPlace, savesProgress: Bool = true) {
        // If this replaces what was playing, save that place first
        if currentBook?.objectID != book.objectID || !savesProgress {
            savePosition()
        }
        self.savesProgress = savesProgress
        recoveriesLeft = Self.maxRecoveries
        load(book, from: start)
    }

    /// Stops a load that a newer choice has overtaken. The caller is about to play something
    /// else, so this keeps showing the loading state.
    func cancelLoad() {
        loadTask?.cancel()
    }

    /// `onlyIfPlaying` leaves a reloaded stream paused if the user paused it in the meantime
    private func load(_ book: Book, from start: StartingPoint, isRecovery: Bool = false, onlyIfPlaying: Bool = false) {
        loadTask?.cancel()

        // Clear any previous error and show loading state
        playbackError = nil
        isLoading = true

        currentBook = book
        hasReachedPlace = false
        pendingSeek = nil
        saveTimer?.invalidate()
        removeTimeObserver()

        // Don't observe the player item yet — initial load failures are handled in
        // `performLoad`. Observation is set up AFTER successful load to catch
        // mid-playback failures (like token expiry during streaming).
        stopObservingPlayback()

        // Show the new book's place while it loads, not the previous book's
        if !isRecovery { duration = book.duration }
        currentTime = place(for: start, in: book)
        updateNowPlayingInfo()

        loadTask = Task {
            await performLoad(book, from: start, isRecovery: isRecovery, onlyIfPlaying: onlyIfPlaying)
        }
    }

    private func place(for start: StartingPoint, in book: Book) -> Double {
        switch start {
        case .savedPlace: return book.playbackPosition
        case .time(let seconds): return seconds
        case .fraction(let fraction): return duration > 0 ? duration * fraction : book.playbackPosition
        }
    }

    /// Loads the book's audio, moves to the starting place, then plays. A newer load cancels
    /// the task, so it has to be checked after every `await`, before touching player or book.
    private func performLoad(_ book: Book, from start: StartingPoint, isRecovery: Bool, onlyIfPlaying: Bool) async {
        let wasLocal = !book.willStream

        // Determine the playback source
        var item: AVPlayerItem
        if !book.willStream, let localURL = book.localFileURL {
            stream = nil
            item = AVPlayerItem(url: localURL)
        } else {
            let opened = await openStream(for: book)
            guard !Task.isCancelled else { return }
            guard let opened else {
                failLoad(isRecovery ? Self.refreshFailedMessage : Self.cannotPlayMessage)
                return
            }
            stream = opened
            item = AVPlayerItem(asset: opened.asset)
        }
        setPlayerItem(item)

        do {
            try await loadDuration(of: item)
        } catch {
            guard !Task.isCancelled else { return }
            // If this was a local file that failed, it may be corrupt (e.g. a JSON error
            // response saved by a broken download). Delete the corrupt file and fall back
            // to streaming.
            guard wasLocal, let localURL = book.localFileURL else {
                failLoad(Self.friendlyPlaybackError(error))
                return
            }
            try? FileManager.default.removeItem(at: localURL)
            LocalBookFile.filesChanged()

            let opened = await openStream(for: book)
            guard !Task.isCancelled else { return }
            guard let opened else {
                failLoad("Downloaded file was corrupt. Sign out and back in, then try again.")
                return
            }
            stream = opened
            item = AVPlayerItem(asset: opened.asset)
            setPlayerItem(item)
            do {
                try await loadDuration(of: item)
            } catch {
                guard !Task.isCancelled else { return }
                failLoad(Self.friendlyPlaybackError(error))
                return
            }
        }
        guard !Task.isCancelled else { return }

        await waitUntilReady(item)
        guard !Task.isCancelled else { return }

        // Go to the starting place, or to where the user has scrubbed in the meantime
        var arrived = false
        var attempts = 0
        var target = place(for: start, in: book)
        while item.status != .failed, attempts < 3, !arrived || pendingSeek != nil {
            if let requested = pendingSeek {
                target = requested
                pendingSeek = nil
            } else {
                attempts += 1
            }
            currentTime = target
            if target <= 0, player?.currentTime() == .zero {
                arrived = true
            } else {
                arrived = await player?.seek(to: CMTime(seconds: target, preferredTimescale: 600)) ?? false
            }
            guard !Task.isCancelled else { return }
        }
        guard item.status != .failed else {
            handleFailure(of: item, onlyIfPlaying: onlyIfPlaying)
            return
        }

        if let seconds = player?.currentTime().seconds, seconds.isFinite {
            currentTime = seconds
        }
        hasReachedPlace = arrived
        isLoading = false
        setupTimeObserver()
        observePlayback(of: item)

        // Start playback, unless it was paused while a stream was being recovered
        if !onlyIfPlaying || isPlaying {
            player?.play()
            if playbackRate != 1.0 {
                player?.rate = playbackRate
            }
            isPlaying = true
            startSaveTimer()
        }
        updateNowPlayingInfo()
        book.lastPlayedDate = Date()
        PersistenceController.shared.save()
    }

    /// Puts an item in the player without letting it start before its place is reached
    private func setPlayerItem(_ item: AVPlayerItem) {
        if let player {
            player.pause()
            player.replaceCurrentItem(with: item)
        } else {
            player = AVPlayer(playerItem: item)
        }
    }

    private func loadDuration(of item: AVPlayerItem) async throws {
        let seconds = CMTimeGetSeconds(try await item.asset.load(.duration))
        try Task.checkCancellation()
        if seconds.isFinite {
            duration = seconds
        }
    }

    /// Returns once the item can seek, has failed, or the load was cancelled
    private func waitUntilReady(_ item: AVPlayerItem) async {
        while item.status == .unknown, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Ends a load that did not work out. Whatever the player still holds is not this book
    /// or cannot be played, so it is let go.
    private func failLoad(_ message: String) {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        saveTimer?.invalidate()
        stopObservingPlayback()
        hasReachedPlace = false
        isLoading = false
        isPlaying = false
        playbackError = message
        updateNowPlayingInfo()
    }

    /// Toggles play/pause
    func togglePlayPause() {
        guard let player = player else { return }

        if isPlaying {
            player.pause()
            isPlaying = false
            savePosition()
        } else {
            // While loading, playback starts by itself once the book's place is reached
            if !isLoading { player.rate = playbackRate }
            recoveriesLeft = Self.maxRecoveries
            isPlaying = true
            startSaveTimer()
        }
        updateNowPlayingInfo()
    }

    /// Pauses playback and saves position
    func pause() {
        player?.pause()
        isPlaying = false
        savePosition()
        updateNowPlayingInfo()
    }

    /// Default skip interval — 10s for video, 30s for audio
    var skipInterval: Double { currentBookIsVideo ? 10 : 30 }

    /// Skips forward by the given number of seconds (defaults to skipInterval)
    func skipForward(_ seconds: Double? = nil) {
        let amount = seconds ?? skipInterval
        // The duration can be unknown while a book loads
        seek(to: duration > 0 ? min(currentTime + amount, duration) : currentTime + amount)
    }

    /// Skips backward by the given number of seconds (defaults to skipInterval)
    func skipBackward(_ seconds: Double? = nil) {
        let amount = seconds ?? skipInterval
        seek(to: max(currentTime - amount, 0))
    }

    /// Seeks to a specific time
    func seek(to seconds: Double) {
        guard let player = player else { return }
        pendingSeek = seconds
        if isLoading {
            // The player may still hold the previous book; the load goes here when it is ready
            currentTime = seconds
            return
        }
        let item = player.currentItem
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        player.seek(to: time) { [weak self] finished in
            Task { @MainActor in
                guard let self, item != nil, self.player?.currentItem === item,
                      !self.isLoading, self.pendingSeek == seconds else { return }
                self.pendingSeek = nil
                if finished, !self.hasReachedPlace {
                    self.currentTime = seconds
                    self.hasReachedPlace = true
                }
            }
        }
        updateNowPlayingInfo()
    }

    /// Sets the playback speed
    func setSpeed(_ speed: Float) {
        playbackRate = speed
        UserDefaults.standard.set(speed, forKey: "playbackRate")
        if isPlaying, !isLoading {
            player?.rate = speed
        }
        updateNowPlayingInfo()
    }

    /// Saves the position, stops, and lets go of the book, also on the lock screen
    func close() {
        stop()
        cancelSleepTimer()
        player?.replaceCurrentItem(with: nil)
        currentBook = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    /// Saves current position and stops playback
    func stop() {
        savePosition()
        loadTask?.cancel()
        isLoading = false
        hasReachedPlace = false
        player?.pause()
        isPlaying = false
        removeTimeObserver()
        stopObservingPlayback()
        saveTimer?.invalidate()
    }

    /// True if the currently loaded book is a video file
    var currentBookIsVideo: Bool { currentBook?.isVideo ?? false }

    /// The AVPlayer instance — used by VideoLayerView to render video frames
    var avPlayer: AVPlayer? { player }

    // MARK: - Sleep Timer Controls

    /// Sets a sleep timer for the given option
    func setSleepTimer(option: SleepTimerOption) {
        cancelSleepTimer()

        if option == .endOfChapter {
            sleepTimerEndOfChapter = true
            isSleepTimerActive = true
            sleepTimerRemaining = 0  // shows "End of Chapter" in UI
            return
        }

        guard let minutes = option.minutes else { return }
        sleepTimerRemaining = TimeInterval(minutes * 60)
        isSleepTimerActive = true
        volumeBeforeSleep = player?.volume ?? 1.0

        sleepTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.sleepTimerRemaining -= 1
                if self.sleepTimerRemaining <= 3 && self.sleepTimerRemaining > 0 {
                    // Fade volume during last 3 seconds
                    let fraction = Float(self.sleepTimerRemaining / 3.0)
                    self.player?.volume = self.volumeBeforeSleep * fraction
                }
                if self.sleepTimerRemaining <= 0 {
                    self.fireSleepTimer()
                }
            }
        }
    }

    /// Cancels the active sleep timer
    func cancelSleepTimer() {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepTimerEndOfChapter = false
        isSleepTimerActive = false
        sleepTimerRemaining = 0
        // Restore volume if it was faded
        player?.volume = volumeBeforeSleep
    }

    /// Called by PlayerViewModel when a chapter boundary is crossed while "End of Chapter" is active
    func checkEndOfChapterSleep(oldChapterIndex: Int, newChapterIndex: Int) {
        guard sleepTimerEndOfChapter, newChapterIndex != oldChapterIndex else { return }
        fireSleepTimer()
    }

    /// Fades volume and pauses
    private func fireSleepTimer() {
        sleepTimer?.invalidate()
        sleepTimer = nil

        // Fade out over a brief period then pause
        let savedVolume = volumeBeforeSleep
        player?.volume = 0
        pause()
        player?.volume = savedVolume

        isSleepTimerActive = false
        sleepTimerRemaining = 0
        sleepTimerEndOfChapter = false
    }

    // MARK: - Position Persistence

    /// Saves the current playback position to Core Data. Does nothing for a Discover sample,
    /// or while the current book's audio is not loaded and at its place.
    func savePosition() {
        guard let book = currentBook, hasReachedPlace, savesProgress else { return }
        book.playbackPosition = currentTime
        PersistenceController.shared.save()
    }

    /// Produces a user-friendly error message for playback failures.
    /// Detects permission issues (common with shared Drive folders) and gives
    /// actionable guidance instead of raw error text.
    private static func friendlyPlaybackError(_ error: Error) -> String {
        let desc = error.localizedDescription.lowercased()
        if desc.contains("403") || desc.contains("quota") {
            return "Download quota exceeded for this file. Try again in a few hours, or copy the file to your own Google Drive."
        }
        if desc.contains("permission") || desc.contains("access") {
            return "Google Drive denied access to this file. The folder owner may have restricted downloads."
        }
        return "Could not play: \(error.localizedDescription)"
    }

    // MARK: - Auto-Complete

    /// Checks if the book should be marked as completed (>= 95% listened)
    private func checkAutoComplete() {
        guard let book = currentBook, hasReachedPlace, savesProgress, duration > 0 else { return }
        let progress = currentTime / duration
        if progress >= 0.95 && !book.isCompleted {
            book.isCompleted = true
            PersistenceController.shared.save()
        }
    }

    // MARK: - Failures During Playback

    private struct Stream {
        let asset: AVURLAsset
        let driveFileId: String
        let credential: DriveCredential
    }

    /// The stream being played, nil for a local file
    private var stream: Stream?
    private var waitObservation: NSKeyValueObservation?
    private var endFailureObserver: NSObjectProtocol?
    private var stallTask: Task<Void, Never>?
    /// The item gave up before its end, which pauses the player
    private var hasEndedEarly = false
    /// Keeps the app running while a stream has no data. Without sound, iOS would suspend it
    /// in the background before the stream can be checked and reopened.
    private(set) var backgroundTask = UIBackgroundTaskIdentifier.invalid

    /// Reloads allowed before giving up. Without a limit, a stream that keeps being refused
    /// would reload forever. Restored when the user presses play, or once playback has moved on.
    private static let maxRecoveries = 3
    private var recoveriesLeft = maxRecoveries
    private var placeAtRecovery: Double?

    private static let cannotPlayMessage = "Cannot play this file. Try downloading it first."
    private static let refreshFailedMessage = "Could not refresh authentication. Please sign in again."

    /// Resolves the redirect first so AVURLAsset doesn't need auth headers
    /// (it strips them on cross-origin redirects)
    private func openStream(for book: Book) async -> Stream? {
        guard let fileId = book.driveFileId, let credential = await credentialProvider(book) else { return nil }
        let asset = await streamSource.makeAsset(fileId, credential)
        return Stream(asset: asset, driveFileId: fileId, credential: credential)
    }

    private func observePlayback(of item: AVPlayerItem) {
        stopObservingPlayback()
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player?.currentItem === item, !self.isLoading, item.status == .failed else { return }
                self.handleFailure(of: item, onlyIfPlaying: true)
            }
        }

        guard stream != nil else { return }
        // When Drive starts refusing a stream (its token or signed URL expired), the item
        // does not fail. The player just waits for data that never comes.
        waitObservation = player?.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.updateStallCheck() }
        }
        endFailureObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.player?.currentItem === item, !self.isLoading, self.isPlaying else { return }
                self.hasEndedEarly = true
                self.startStallCheck(after: .zero)
            }
        }
    }

    private func stopObservingPlayback() {
        statusObservation?.invalidate()
        waitObservation?.invalidate()
        waitObservation = nil
        if let endFailureObserver { NotificationCenter.default.removeObserver(endFailureObserver) }
        endFailureObserver = nil
        hasEndedEarly = false
        endStallCheck()
    }

    /// Runs the check only while the player wants to play and has no data. Pausing, an
    /// interruption, or data arriving ends it.
    private func updateStallCheck() {
        guard !isLoading else { return }
        if player?.timeControlStatus == .playing { hasEndedEarly = false }
        let isWaiting = player?.timeControlStatus == .waitingToPlayAtSpecifiedRate || hasEndedEarly
        guard isPlaying, isWaiting else {
            endStallCheck()
            return
        }
        if stallTask == nil { startStallCheck(after: streamSource.stallDelay) }
    }

    private func endStallCheck() {
        stallTask?.cancel()
        stallTask = nil
        endBackgroundTask()
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Stream recovery") { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// Asks the server whether it refuses the stream. A slow or missing connection is not a
    /// refusal: the player keeps waiting and the check repeats.
    private func startStallCheck(after delay: Duration) {
        guard let stream, let book = currentBook else { return }
        stallTask?.cancel()
        beginBackgroundTask()
        stallTask = Task {
            var delay = delay
            while true {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                // After `hasEndedEarly`, playback can turn out to have carried on
                if delay > .zero, player?.timeControlStatus == .playing {
                    updateStallCheck()
                    return
                }
                delay = streamSource.stallDelay

                let isRefused = await streamSource.isRefused(stream.asset.url, stream.driveFileId, stream.credential)
                guard !Task.isCancelled else { return }
                guard isPlaying else {
                    endStallCheck()
                    return
                }
                guard isRefused else { continue }

                guard recoveriesLeft > 0 else {
                    savePosition()
                    failLoad(Self.refreshFailedMessage)
                    return
                }
                let canReload = await credentialProvider(book) != nil
                guard !Task.isCancelled else { return }
                if canReload {
                    recover(onlyIfPlaying: true)
                    return
                }
                recoveriesLeft -= 1
            }
        }
    }

    private func handleFailure(of item: AVPlayerItem, onlyIfPlaying: Bool) {
        // If streaming failed, it might be a token expiry — retry
        if stream != nil, recoveriesLeft > 0 {
            recover(onlyIfPlaying: onlyIfPlaying)
        } else {
            savePosition()
            failLoad(item.error.map(Self.friendlyPlaybackError) ?? Self.cannotPlayMessage)
        }
    }

    /// Reloads the stream with a fresh token and carries on from the same place
    private func recover(onlyIfPlaying: Bool) {
        guard let book = currentBook else { return }
        recoveriesLeft -= 1
        savePosition()
        let place = pendingSeek ?? currentTime
        placeAtRecovery = place
        load(book, from: .time(place), isRecovery: true, onlyIfPlaying: onlyIfPlaying)
        beginBackgroundTask()
    }

    /// Playback that has moved on for a minute shows that the last recovery worked
    private func restoreRecoveries() {
        guard let place = placeAtRecovery, currentTime > place + 60 else { return }
        placeAtRecovery = nil
        recoveriesLeft = Self.maxRecoveries
    }

    // MARK: - Time Observation

    private func setupTimeObserver() {
        removeTimeObserver()

        let item = player?.currentItem
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player?.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self = self else { return }
            let seconds = CMTimeGetSeconds(time)
            if seconds.isFinite {
                Task { @MainActor in
                    // The player may have moved on to another book since this was sent
                    guard self.player?.currentItem === item, !self.isLoading else { return }
                    self.currentTime = seconds
                    self.checkAutoComplete()
                    self.restoreRecoveries()
                }
            }
        }
    }

    private func removeTimeObserver() {
        if let observer = timeObserver {
            player?.removeTimeObserver(observer)
            timeObserver = nil
        }
    }

    // MARK: - Periodic Save

    private func startSaveTimer() {
        saveTimer?.invalidate()
        // Every 10 seconds, because iOS can end the app at any time while it is in the background
        saveTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.savePosition()
            }
        }
    }

    // MARK: - Remote Commands & Now Playing

    /// Sets up lock screen / Control Center remote commands
    private func setupRemoteCommands() {
        let commandCenter = MPRemoteCommandCenter.shared()

        commandCenter.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                if !self.isPlaying { self.togglePlayPause() }
            }
            return .success
        }

        commandCenter.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                if self.isPlaying { self.togglePlayPause() }
            }
            return .success
        }

        commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.togglePlayPause()
            }
            return .success
        }

        commandCenter.skipForwardCommand.preferredIntervals = [NSNumber(value: skipInterval)]
        commandCenter.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.skipForward()
            }
            return .success
        }

        commandCenter.skipBackwardCommand.preferredIntervals = [NSNumber(value: skipInterval)]
        commandCenter.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.skipBackward()
            }
            return .success
        }

        commandCenter.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in
                self?.seek(to: posEvent.positionTime)
            }
            return .success
        }
    }

    /// Updates the lock screen / Control Center Now Playing info
    private func updateNowPlayingInfo() {
        var info = [String: Any]()
        info[MPMediaItemPropertyTitle] = currentBook?.displayTitle ?? "Audiobook"
        info[MPMediaItemPropertyArtist] = currentBook?.displayAuthor ?? ""
        info[MPMediaItemPropertyPlaybackDuration] = duration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? playbackRate : 0.0

        // Set cover art for lock screen — always provide artwork, fall back to placeholder
        let coverImage = currentBook?.coverImage ?? Book.placeholderCover
        let artwork = MPMediaItemArtwork(boundsSize: coverImage.size) { _ in coverImage }
        info[MPMediaItemPropertyArtwork] = artwork

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
