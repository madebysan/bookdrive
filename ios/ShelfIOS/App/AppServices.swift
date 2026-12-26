import Combine
import Foundation

/// The services the library screens and the background tasks share. A background task
/// can launch Bookdrive with no screen open, so these cannot live in a view: the task
/// and the UI that appears later must use the same instances.
@MainActor
final class AppServices {
    static let shared = AppServices()

    let auth: GoogleAuthService
    let appVM: AppViewModel
    let drive: GoogleDriveService
    let downloads: DownloadManager
    let library: LibraryViewModel
    private var accountObserver: AnyCancellable?

    private init() {
        auth = GoogleAuthService()
        appVM = AppViewModel()
        drive = GoogleDriveService(auth: auth)
        downloads = DownloadManager(driveService: drive)
        library = LibraryViewModel(driveService: drive, downloadManager: downloads)
        accountObserver = auth.$accountID.sink { [appVM] in appVM.currentAccountID = $0 }
        BackgroundSync.shared.observe(library)
    }
}
