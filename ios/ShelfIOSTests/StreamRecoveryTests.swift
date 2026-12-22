import XCTest
import AVFoundation
import CoreData
@testable import ShelfIOS

/// A stream whose token expires while it plays. Uses a real AVPlayer and a server on this machine.
@MainActor
final class StreamRecoveryTests: XCTestCase {

    private var context: NSManagedObjectContext!
    private var server: LocalMediaServer!
    private var audio: AudioPlayerService!
    private var openedStreams = 0
    private var checks = 0
    private var hasCredential = true

    override func setUp() async throws {
        context = TestStore.makeContext()
        server = try LocalMediaServer(content: TestAudio.silence(seconds: 1_200))
        try await server.start()
        openedStreams = 0
        checks = 0
        hasCredential = true

        var source = AudioPlayerService.StreamSource()
        source.stallDelay = .seconds(1)
        source.makeAsset = { [unowned self] _, credential in
            await MainActor.run { self.openedStreams += 1 }
            guard case .bearer(let token) = credential else { fatalError("unexpected credential") }
            return AVURLAsset(url: self.server.url(token: Int(token)!))
        }
        let isRefused = source.isRefused
        source.isRefused = { [unowned self] url, driveFileId, credential in
            await MainActor.run { self.checks += 1 }
            return await isRefused(url, driveFileId, credential)
        }
        audio = AudioPlayerService(streamSource: source)
        audio.setSpeed(1.0)
        audio.credentialProvider = { [unowned self] _ in
            self.hasCredential ? .bearer(String(self.server.currentToken)) : nil
        }
    }

    override func tearDown() async throws {
        audio.stop()
        server.stop()
    }

    private func play(from position: Double) async -> Book {
        let book = TestStore.makeBook(in: context, driveFileId: "stream", fileName: "stream.wav", title: "Stream", playbackPosition: position)
        audio.play(book: book)
        await waitUntil("stream plays") {
            self.audio.isPlaying && self.audio.avPlayer?.timeControlStatus == .playing && self.audio.currentTime > position
        }
        return book
    }

    private var isAudible: Bool { audio.avPlayer?.timeControlStatus == .playing }

    func testExpiredTokenIsReplacedAndPlaybackContinuesFromTheSamePlace() async throws {
        let book = await play(from: 100)

        for (count, target) in [(2, 600.0), (3, 1_000.0)] {
            server.expireToken()
            audio.seek(to: target)
            await waitUntil("playback continues near \(target)", timeout: 20) {
                self.openedStreams == count && self.isAudible && self.audio.isPlaying && !self.audio.isLoading
                    && self.audio.currentTime > target
            }
            XCTAssertLessThan(audio.currentTime, target + 15)
        }

        XCTAssertNil(audio.playbackError)
        XCTAssertEqual(openedStreams, 3)
        audio.pause()
        XCTAssertEqual(book.playbackPosition, 1_000, accuracy: 15)
    }

    func testRunningOutOfDataAfterExpiryRecoversWithoutAnyInput() async throws {
        _ = await play(from: 100)
        server.expireToken()
        audio.setSpeed(2.0)

        await waitUntil("a new stream is opened", timeout: 90) { self.openedStreams == 2 }
        await waitUntil("playback continues", timeout: 20) { self.isAudible && !self.audio.isLoading }

        XCTAssertNil(audio.playbackError)
        await waitUntil("background time is given back") { self.audio.backgroundTask == .invalid }
        XCTAssertEqual(audio.avPlayer?.rate, 2.0)
        XCTAssertGreaterThan(audio.currentTime, 101)
    }

    func testSlowConnectionIsNotTakenForAnExpiredToken() async throws {
        _ = await play(from: 100)
        server.setSilent(true)
        audio.setSpeed(2.0)
        await waitUntil("the buffer runs dry", timeout: 90) { self.audio.avPlayer?.timeControlStatus == .waitingToPlayAtSpecifiedRate }
        let checksBefore = checks
        try await Task.sleep(for: .seconds(4))

        XCTAssertEqual(openedStreams, 1)
        XCTAssertTrue(audio.isPlaying)
        XCTAssertNil(audio.playbackError)
        XCTAssertGreaterThan(checks, checksBefore + 1, "it keeps looking")
        XCTAssertNotEqual(audio.backgroundTask, .invalid, "iOS must not suspend the app before the stream is back")

        server.setSilent(false)
        await waitUntil("the same stream carries on", timeout: 20) { self.isAudible }
        XCTAssertEqual(openedStreams, 1)
        await waitUntil("background time is given back") { self.audio.backgroundTask == .invalid }
    }

    func testChecksStopWhenPlaybackCarriesOnAfterAnEarlyEnd() async throws {
        _ = await play(from: 100)
        let checksBefore = checks
        NotificationCenter.default.post(name: .AVPlayerItemFailedToPlayToEndTime, object: audio.avPlayer?.currentItem)
        await waitUntil("the stream is checked") { self.checks == checksBefore + 1 }
        try await Task.sleep(for: .seconds(4))

        XCTAssertTrue(isAudible)
        XCTAssertEqual(checks, checksBefore + 1)
        XCTAssertEqual(openedStreams, 1)
        XCTAssertEqual(audio.backgroundTask, .invalid)
    }

    func testPausedPlayerIsLeftAloneUntilPlayIsPressed() async throws {
        let book = await play(from: 100)
        audio.togglePlayPause()
        server.expireToken()
        audio.seek(to: 600)
        try await Task.sleep(for: .seconds(4))
        XCTAssertEqual(openedStreams, 1)
        XCTAssertFalse(audio.isPlaying)

        audio.togglePlayPause()
        await waitUntil("playback continues", timeout: 20) { self.isAudible && !self.audio.isLoading && self.openedStreams == 2 }
        XCTAssertEqual(audio.currentTime, 600, accuracy: 15)
        XCTAssertNil(audio.playbackError)
        XCTAssertGreaterThanOrEqual(book.playbackPosition, 100)
    }

    func testGivesUpAfterAFewTriesAndKeepsThePlace() async throws {
        let book = await play(from: 100)
        server.expireToken()
        hasCredential = false
        audio.seek(to: 600)

        await waitUntil("it gives up", timeout: 20) { self.audio.playbackError != nil }
        XCTAssertFalse(audio.isPlaying)
        XCTAssertEqual(audio.backgroundTask, .invalid)
        XCTAssertEqual(openedStreams, 1)
        XCTAssertGreaterThanOrEqual(book.playbackPosition, 100)

        let refusals = server.refusalCount
        try await Task.sleep(for: .seconds(3))
        XCTAssertEqual(server.refusalCount, refusals, "nothing keeps asking after giving up")
    }

    // MARK: Telling a refusal from a bad connection

    func testOnlyARefusalCountsAsRefused() async throws {
        let good = server.url(token: 1)
        let valid = await GoogleDriveService.isStreamRefused(url: good, driveFileId: "x", credential: .bearer("t"))
        XCTAssertFalse(valid)

        server.expireToken()
        let expired = await GoogleDriveService.isStreamRefused(url: good, driveFileId: "x", credential: .bearer("t"))
        XCTAssertTrue(expired)

        server.stop()
        try await Task.sleep(for: .milliseconds(300))
        let unreachable = await GoogleDriveService.isStreamRefused(url: good, driveFileId: "x", credential: .bearer("t"))
        XCTAssertFalse(unreachable)
    }
}
