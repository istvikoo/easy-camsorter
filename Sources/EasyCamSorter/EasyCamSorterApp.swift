import AppKit
import Sparkle
import SwiftUI

@main
struct EasyCamSorterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Easy CamSorter", id: "main") {
            ContentView()
                .environment(delegate.model)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 860, height: 640)
        .commands {
            CommandGroup(after: .appInfo) {
                CheckForUpdatesButton(updater: delegate.updater.updater, model: delegate.model)
            }
        }
    }
}

/// Пункт меню «Перевірити оновлення…» (неактивний, поки перевірка вже йде).
private struct CheckForUpdatesButton: View {
    let updater: SPUUpdater
    let model: SorterModel

    var body: some View {
        Button(model.t("Перевірити оновлення…", "Check for Updates…")) {
            updater.checkForUpdates()
        }
        .disabled(!model.canCheckForUpdates)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = SorterModel()
    /// Sparkle: раз на день перевіряє appcast.xml з GitHub Releases і пропонує оновитися.
    let updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    private var updateObservation: NSKeyValueObservation?

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.refreshCards()
        // Пункт «Перевірити оновлення…» неактивний, поки перевірка вже йде.
        updateObservation = updater.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [model] updater, _ in
            // Sparkle працює й сповіщає на головному потоці.
            MainActor.assumeIsolated { model.canCheckForUpdates = updater.canCheckForUpdates }
        }
        // Помічаємо, коли картку вставили чи витягли.
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [model] _ in
                MainActor.assumeIsolated { model.refreshCards() }
            }
        }
    }

    /// Папку перетягнули на іконку застосунку в Finder або Dock.
    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.first { model.choose(url) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Поки файли копіюються чи видаляються, робота триває й без вікна; повернути його можна з Dock.
        !model.isWorking
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.isWorking else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = model.t("Робота з файлами ще триває", "Files are still being processed")
        alert.informativeText = model.t("Якщо вийти, імпорт чи видалення зупиниться на поточному файлі, а сортування спершу завершиться. Уже скопійовані файли залишаться.",
                                        "If you quit, an import or deletion stops at the current file, and sorting finishes first. Files already copied are kept.")
        alert.addButton(withTitle: model.t("Продовжити роботу", "Keep Working"))
        alert.addButton(withTitle: model.t("Вийти", "Quit"))
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        Task {
            await model.finishBeforeQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
