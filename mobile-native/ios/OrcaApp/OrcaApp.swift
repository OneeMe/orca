import OrcaUI
import SwiftUI
import UIKit

@main
struct OrcaApp: App {
    @UIApplicationDelegateAdaptor(OrcaNotificationDelegate.self) private var notifications
    var body: some Scene {
        WindowGroup { OrcaRootView() }
    }
}
