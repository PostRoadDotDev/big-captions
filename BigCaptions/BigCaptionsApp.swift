import SwiftUI

@main
struct BigCaptionsApp: App {
    
    var body: some Scene {
        WindowGroup {
            CaptionsView()
                .preferredColorScheme(.dark)
                .onAppear {
                    // Keep screen awake while app is running
                    UIApplication.shared.isIdleTimerDisabled = true
                }
                .onDisappear {
                    // Re-enable idle timer when app closes
                    UIApplication.shared.isIdleTimerDisabled = false
                }
        }
    }
}

