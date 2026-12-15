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
            HomeView()
                .environmentObject(driveStore)
                .environmentObject(managedIndexStore)
        }
    }
}
