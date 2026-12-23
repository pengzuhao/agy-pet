import Foundation
import AppKit

let app = NSApplication.shared
let showInDock = (UserDefaults.standard.object(forKey: AppDelegate.showInDockDefaultsKey) as? Bool) ?? true
app.setActivationPolicy(showInDock ? .regular : .accessory)
let delegate = AppDelegate()
app.delegate = delegate
withExtendedLifetime(delegate) {
    app.run()
}
