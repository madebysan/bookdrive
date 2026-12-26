import BackgroundTasks
import Combine
import UIKit

/// Keeps the library reading its files from Drive when Bookdrive is not on screen.
///
/// iOS decides how much background time an app gets, so this has two parts:
/// - Continued reading (iOS 26+): when a long reading pass starts while the app is open,
///   Bookdrive asks iOS to let it finish after the user leaves. iOS shows the progress in
///   a system Live Activity, where the user can stop it, and may still end it early when
///   the phone is busy or the battery is low.
/// - Overnight catch-up: going to the background schedules a processing task that iOS
///   runs while the phone is charging and online, usually overnight. It lists Drive for
///   new books and reads any files still unread. iOS picks the time and may skip a night.
@MainActor
final class BackgroundSync {
    static let shared = BackgroundSync()

    /// Must match `BGTaskSchedulerPermittedIdentifiers` in Info.plist
    static let catchUpIdentifier = "com.madebysan.ShelfIOS.librarySync"
    private static let continuedPrefix = "com.madebysan.ShelfIOS.reading"

    /// Passes shorter than this finish before iOS would suspend the app anyway
    private static let continuedMinimum = 10

    private var cancellables = Set<AnyCancellable>()
    private weak var library: LibraryViewModel?

    /// The running continued-processing task (a `BGContinuedProcessingTask`)
    private var continuedTask: BGTask?
    /// A continued task was submitted for the current reading pass
    private var continuedRequested = false

    private init() {}

    // MARK: - Registration

    /// Registers the overnight task. Called once from launch, before it finishes.
    func registerTasks() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.catchUpIdentifier, using: nil) { task in
            Task { @MainActor in await BackgroundSync.shared.runCatchUp(task) }
        }
    }

    /// Follows the library's reading pass to start, update and end continued reading
    func observe(_ library: LibraryViewModel) {
        guard self.library == nil else { return }
        self.library = library

        library.$isFetchingMetadata
            .removeDuplicates()
            .sink { [weak self] fetching in
                guard let self else { return }
                if fetching { self.beginContinuedReading() } else { self.endContinuedReading() }
            }
            .store(in: &cancellables)

        library.$metadataProgress
            .sink { [weak self] done in self?.updateContinuedReading(done: done) }
            .store(in: &cancellables)
    }

    // MARK: - Overnight catch-up

    /// Asks iOS for a run while charging and online, at least an hour from now.
    /// Called when the app goes to the background with a library open.
    func scheduleCatchUp() {
        let request = BGProcessingTaskRequest(identifier: Self.catchUpIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = true
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            print("[Shelf] Could not schedule overnight sync: \(error)")
        }
    }

    private func runCatchUp(_ task: BGTask) async {
        scheduleCatchUp()  // and again the next night

        let services = AppServices.shared
        var finished = false
        let work = Task { @MainActor in
            guard await services.auth.restoreSession(),
                  let library = services.appVM.activeLibrary else { return }
            print("[Shelf] Overnight sync started")
            await services.library.syncLibrary(library)  // lists Drive, then starts reading
            await services.library.waitForEnrichment()
        }
        task.expirationHandler = {
            Task { @MainActor in
                work.cancel()
                // Leave an open app alone; in the background the reading would freeze anyway
                if UIApplication.shared.applicationState != .active {
                    services.library.cancelEnrichment()
                }
                if !finished {
                    finished = true
                    task.setTaskCompleted(success: false)
                }
            }
        }
        await work.value
        if !finished {
            finished = true
            print("[Shelf] Overnight sync finished")
            task.setTaskCompleted(success: true)
        }
    }

    // MARK: - Continued reading (iOS 26+)

    private func beginContinuedReading() {
        guard #available(iOS 26.0, *) else { return }
        guard let library, !continuedRequested,
              library.metadataTotal >= Self.continuedMinimum,
              UIApplication.shared.applicationState == .active else { return }

        // Each request needs its own identifier under the wildcard in Info.plist
        let identifier = "\(Self.continuedPrefix).\(UUID().uuidString)"
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            Task { @MainActor in BackgroundSync.shared.continuedTaskStarted(task) }
        }
        guard registered else { return }

        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier,
            title: title(for: library),
            subtitle: subtitle(done: library.metadataProgress, total: library.metadataTotal)
        )
        request.strategy = .fail  // the app is open and reading anyway; no need to queue
        do {
            try BGTaskScheduler.shared.submit(request)
            continuedRequested = true
        } catch {
            print("[Shelf] Continued reading not available: \(error)")
        }
    }

    @available(iOS 26.0, *)
    private func continuedTaskStarted(_ task: BGTask) {
        guard let task = task as? BGContinuedProcessingTask else { return }
        // The pass may have ended between the request and the start
        guard continuedRequested, let library else {
            task.setTaskCompleted(success: true)
            return
        }
        continuedTask = task
        task.expirationHandler = {
            // iOS ended it, or the user tapped stop. Reading pauses with the app and
            // picks up the remaining files the next time the library syncs.
            Task { @MainActor in BackgroundSync.shared.finishContinuedTask(success: false) }
        }
        task.progress.totalUnitCount = Int64(library.metadataTotal)
        updateContinuedReading(done: library.metadataProgress)
    }

    private func updateContinuedReading(done: Int) {
        guard #available(iOS 26.0, *),
              let task = continuedTask as? BGContinuedProcessingTask,
              let library else { return }
        let total = library.metadataTotal
        // A short retry pass can count past the first pass's total
        task.progress.completedUnitCount = Int64(min(done, total))
        task.updateTitle(title(for: library), subtitle: subtitle(done: done, total: total))
    }

    private func endContinuedReading() {
        if #available(iOS 26.0, *), let task = continuedTask as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = task.progress.totalUnitCount
        }
        finishContinuedTask(success: true)
    }

    private func finishContinuedTask(success: Bool) {
        continuedRequested = false
        continuedTask?.setTaskCompleted(success: success)
        continuedTask = nil
    }

    private func title(for library: LibraryViewModel) -> String {
        "Reading \(library.currentLibrary?.displayName ?? "Library")"
    }

    private func subtitle(done: Int, total: Int) -> String {
        "\(min(done, total)) of \(total) files"
    }
}
