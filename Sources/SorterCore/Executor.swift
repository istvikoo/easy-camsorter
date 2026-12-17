import Foundation

public struct SortReport: Sendable {
    public struct Failure: Sendable, Identifiable {
        public let id = UUID()
        public let file: URL
        public let reason: Reason

        /// Причина — кодом, а текст підбирає інтерфейс потрібною мовою.
        public enum Reason: Error, Equatable {
            case primaryFailed
            case checksumMismatch   // копія не збіглася з оригіналом
            case copyMissing        // копії немає або вона змінилася
            case sourceChanged      // файл на картці змінився після імпорту
            case notEnoughSpace     // на диску не вистачило місця для цього файлу
            case system(String)     // помилка macOS (уже перекладена системою)
        }

        public init(file: URL, reason: Reason) {
            self.file = file
            self.reason = reason
        }

        init(file: URL, error: Error) {
            self.file = file
            if let failure = error as? Reason {
                reason = failure
            } else if case ImportError.checksumMismatch = error {
                reason = .checksumMismatch
            } else if case ImportError.notEnoughSpace = error {
                reason = .notEnoughSpace
            } else {
                reason = .system(error.localizedDescription)
            }
        }
    }

    public var moved: [FileKind: Int] = [:]
    public var trashed = 0
    public var alreadySorted = 0
    public var skipped = 0
    public var removedFolders = 0
    public var failures: [Failure] = []

    public var totalMoved: Int { moved.values.reduce(0, +) }
}

/// Виконує план: переміщує файли, службові кладе в кошик, прибирає порожні папки.
public struct Executor: Sendable {
    /// Як прибирати службові файли. За замовчуванням — у системний кошик.
    public var trash: @Sendable (URL) throws -> Void

    public init(trash: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) {
        self.trash = trash
    }

    public func run(_ plan: SortPlan, progress: (_ done: Int, _ total: Int) -> Void = { _, _ in }) -> SortReport {
        let fm = FileManager.default
        var report = SortReport()
        var touchedDirs = Set<URL>()
        var failed = Set<URL>()
        let work = plan.executionOrder.filter {
            if case .move = $0.action { return true }
            return $0.action == .trash
        }

        for item in plan.items {
            switch item.action {
            case .alreadySorted: report.alreadySorted += 1
            case .skipNoDate, .skipUnsupported: report.skipped += 1
            default: break
            }
        }

        for (n, item) in work.enumerated() {
            do {
                if let primary = item.companionOf, failed.contains(primary) {
                    throw SortReport.Failure.Reason.primaryFailed
                }
                switch item.action {
                case .move(let dest):
                    try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: item.source, to: dest)
                    report.moved[item.kind, default: 0] += 1
                case .trash:
                    try trash(item.source)
                    report.trashed += 1
                default:
                    break
                }
                touchedDirs.insert(item.source.deletingLastPathComponent().standardizedFileURL)
            } catch {
                failed.insert(item.source)
                report.failures.append(.init(file: item.source, error: error))
            }
            progress(n + 1, work.count)
        }

        report.removedFolders = Self.removeEmptyFolders(startingAt: touchedDirs, root: plan.root)
        return report
    }

    /// Видаляє папки, які спорожніли після переміщення (і їхніх порожніх батьків).
    /// Папки, з яких нічого не забирали, не чіпаємо. Саму вибрану папку не видаляємо.
    static func removeEmptyFolders(startingAt dirs: Set<URL>, root: URL) -> Int {
        let fm = FileManager.default
        let rootPath = root.standardizedFileURL.path
        var removed = 0
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        var candidates = Set<String>()
        for dir in dirs {
            var path = dir.standardizedFileURL.path
            while path != rootPath, path.hasPrefix(prefix), candidates.insert(path).inserted {
                path = (path as NSString).deletingLastPathComponent
            }
        }
        // Батьківський шлях завжди є префіксом дочірнього.
        for path in candidates.sorted(by: >) {
            if (try? fm.contentsOfDirectory(atPath: path)) == [".DS_Store"] {
                _ = unlink(path + "/.DS_Store")
            }
            if rmdir(path) == 0 { removed += 1 }
        }
        return removed
    }
}
