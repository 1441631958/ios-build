import UIKit
import AppShell

@main
class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        let win = UIWindow(frame: UIScreen.main.bounds)
        win.backgroundColor = UIColor(red: 251/255, green: 247/255, blue: 245/255, alpha: 1)
        win.rootViewController = AppShell.makeViewController()
        win.makeKeyAndVisible()
        window = win
        return true
    }
}
