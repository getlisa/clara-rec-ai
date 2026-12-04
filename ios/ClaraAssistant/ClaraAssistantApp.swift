import MWDATCore
import SwiftUI

@main
struct ClaraAssistantApp: App {
    init() {
        do {
            try Wearables.configure()
        } catch {
            assertionFailure("Failed to configure Wearables SDK: \(error)")
        }
        #if MOCK_GLASSES
        MockGlassesRig.shared.start()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .onOpenURL { url in
                    // The Meta AI app returns here after the glasses registration flow — or
                    // opens the app to start one itself, which plain `handleUrl(_:)` throws on.
                    Task {
                        do {
                            let handled = try await Wearables.shared.handleUrl(url) { request in
                                Diag.log("glasses", "registration started from the Meta AI app — continuing it")
                                Task {
                                    do {
                                        try await request.continueRegistration()
                                    } catch {
                                        Diag.log("glasses", "registration from the Meta AI app failed: \(error)")
                                    }
                                }
                            }
                            Diag.log("glasses", "Meta AI callback \(handled ? "handled" : "not for the glasses SDK")")
                        } catch {
                            Diag.log("glasses", "Meta AI callback failed: \(error)")
                        }
                    }
                }
        }
    }
}
