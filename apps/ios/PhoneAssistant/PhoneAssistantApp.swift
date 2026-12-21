import SwiftUI

@main
struct PhoneAssistantApp: App {
    @UIApplicationDelegateAdaptor(TravelAppDelegate.self) private var travelDelegate
    @StateObject private var footprints = FootprintHub.shared
    @StateObject private var model = AssistantModel()
    @Environment(\.scenePhase) private var scenePhase
    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(model).environmentObject(footprints)
                .task {
                    if scenePhase == .active { footprints.resume() }
                    Task.detached(priority: .utility) { TripImages.purgeOldImports() }
                    await model.restore()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                    footprints.drain()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { footprints.resume(); Task { await model.resume() } }
                    else if phase == .background { footprints.suspend(); model.pause() }
                }
        }
    }
}
