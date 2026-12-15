import SwiftUI

@main
struct MyDataPondApp: App {
    @StateObject private var driveStore = DriveStore()

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(driveStore)
        }
    }
}
