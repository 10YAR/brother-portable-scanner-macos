import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Vrai pendant un redémarrage demandé (changement de langue) : pas de question en quittant.
    private static var relaunching = false

    /// Redémarre l'app, par exemple pour appliquer une nouvelle langue.
    static func relaunch() {
        relaunching = true
        // Le moteur de scan doit être arrêté avant que la nouvelle instance n'ouvre le scanner.
        ScanModel.shared.shutdown()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !Self.relaunching, ScanModel.shared.hasUnsavedPages else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = L("Quitter sans enregistrer ?")
        alert.informativeText = L("Les pages scannées n'ont pas été enregistrées. Elles seront perdues.")
        alert.addButton(withTitle: L("Annuler"))
        alert.addButton(withTitle: L("Quitter"))
        alert.alertStyle = .warning
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Arrête le moteur de scan et supprime les images temporaires.
        ScanModel.shared.shutdown()
    }
}

@main
struct ScannerAppMain: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = ScanModel.shared

    var body: some Scene {
        Window("Brother Portable Scanner", id: "main") {
            ContentView()
                .environmentObject(model)
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
