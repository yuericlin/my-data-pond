import SwiftUI

@main
struct MyDataPondApp: App {
    @StateObject private var driveStore: DriveStore
    @StateObject private var managedIndexStore: ManagedIndexStore

    init() {
        let driveStore = DriveStore()
        _driveStore = StateObject(wrappedValue: driveStore)
        _managedIndexStore = StateObject(
            wrappedValue: ManagedIndexStore(driveStore: driveStore))
    }

    var body: some Scene {
        WindowGroup {
            // REQ-UI-1: Managed Files is the root view; drive
            // connection, Photos, and the MyDataPond folder live
            // in its toolbar menu and banners.
            NavigationStack {
                ManagedFilesView()
            }
            .environmentObject(driveStore)
            .environmentObject(managedIndexStore)
        }
    }
}
