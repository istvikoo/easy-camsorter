import CryptoKit
import Foundation

/// Файл, копію якого перевірено, — лише такі можна видаляти з картки.
public struct VerifiedCopy: Sendable {
    public let source: URL
    public let destination: URL
    public let size: Int64
    public let sourceModified: Date?
    /// SHA-256 оригіналу; перед видаленням картку читаємо ще раз і звіряємо з ним.
    public let digest: Data
}

public struct ImportProgress: Sendable {
    public var filesDone = 0
    public var filesTotal = 0
    public var bytesDone: Int64 = 0
    public var bytesTotal: Int64 = 0
    public var currentFile = ""

    public init() {}
}

public struct ImportReport: Sendable {
    public var copied: [FileKind: Int] = [:]
    /// Уже були в «Зображеннях» і збіглися за вмістом.
    public var alreadyThere = 0
    /// Не імпортувалися (невідомий формат або немає дати) і лишилися на картці. Без службових файлів камери.
    public var skipped: [URL] = []
    public var bytesCopied: Int64 = 0
    public var verified: [VerifiedCopy] = []
    public var failures: [SortReport.Failure] = []
    public var cancelled = false

    public var totalCopied: Int { copied.values.reduce(0, +) }

    public init() {}
}

public struct DeleteReport: Sendable {
    public var deleted = 0
    /// Скільки файлів уже перевірено (для смуги прогресу).
    public var checked = 0
    /// Файли, які залишено на картці, з причиною.
    public var kept: [SortReport.Failure] = []

    public init() {}
}

public enum ImportError: LocalizedError {
    case checksumMismatch
    case notEnoughSpace(needed: Int64, available: Int64)

    public var errorDescription: String? {
        switch self {
        case .checksumMismatch:
            return "Копія не збігається з оригіналом (помилка читання картки або запису на диск)"
        case .notEnoughSpace(let needed, let available):
            let f = ByteCountFormatter()
            return "Недостатньо місця на диску: потрібно \(f.string(fromByteCount: needed)), вільно \(f.string(fromByteCount: available))"
        }
    }
}

/// Копіює файли з картки за планом і перевіряє кожну копію.
///
/// Як захищаємо дані:
/// 1. Файл пишеться під тимчасовою прихованою назвою, тож недописана копія ніколи не виглядає справжньою.
/// 2. Під час копіювання рахуємо SHA-256 оригіналу; потім читаємо копію з диска (в обхід кешу) і звіряємо.
/// 3. Лише після збігу файл отримує справжню назву і потрапляє в список «можна видаляти».
public struct Importer: Sendable {
    public var chunkSize = 8 << 20

    public init() {}

    /// Скільки місця потрібно для нових файлів.
    public static func bytesNeeded(for plan: SortPlan) -> Int64 {
        plan.items.reduce(0) { sum, item in
            if case .move = item.action { return sum + item.size }
            return sum
        }
    }

    public static func availableSpace(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // Для несистемних томів (зовнішніх дисків) macOS повертає в «ImportantUsage» 0, тому беремо більше з двох.
        return [values?.volumeAvailableCapacityForImportantUsage, values?.volumeAvailableCapacity.map(Int64.init)]
            .compactMap { $0 }.max()
    }

    /// Перевіряє, що на диску вистачить місця (із запасом 1 ГБ).
    public static func checkSpace(for plan: SortPlan) throws {
        let needed = bytesNeeded(for: plan)
        guard needed > 0 else { return }
        var probe = plan.destinationRoot
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe.deleteLastPathComponent()
        }
        if let available = availableSpace(at: probe), needed + (1 << 30) > available {
            throw ImportError.notEnoughSpace(needed: needed, available: available)
        }
    }

    public func run(_ plan: SortPlan, progress: (ImportProgress) -> Void = { _ in }) -> ImportReport {
        var report = ImportReport()
        var state = ImportProgress()
        var failed = Set<URL>()
        let work = plan.executionOrder.filter {
            switch $0.action {
            case .move, .alreadyImported: return true
            default: return false
            }
        }
        report.skipped = plan.items.filter {
            ($0.action == .skipUnsupported || $0.action == .skipNoDate) && $0.kind != .junk
        }.map(\.source)
        state.filesTotal = work.count
        state.bytesTotal = work.reduce(0) { $0 + $1.size }
        progress(state)
        Self.removeLeftovers(of: work)

        for item in work {
            if Task.isCancelled { report.cancelled = true; break }
            state.currentFile = item.source.lastPathComponent
            progress(state)
            let onBytes: (Int) -> Void = { n in
                state.bytesDone += Int64(n)
                progress(state)
            }
            do {
                if let primary = item.companionOf, failed.contains(primary) {
                    throw SortReport.Failure.Reason.primaryFailed
                }
                switch item.action {
                case .move(let dest):
                    let copy = try copyVerified(from: item.source, to: dest, onBytes: onBytes)
                    report.copied[item.kind, default: 0] += 1
                    report.bytesCopied += copy.size
                    report.verified.append(copy)

                case .alreadyImported(let existing):
                    // Обидва файли щойно повністю звірено під час сканування — вдруге не читаємо, якщо вони не змінилися.
                    // Перед видаленням з картки їх однаково буде прочитано ще раз.
                    if let (copy, existingModified) = item.scanned,
                       Self.fileSize(item.source) == copy.size, Self.modificationDate(item.source) == copy.sourceModified,
                       Self.fileSize(existing) == copy.size, Self.modificationDate(existing) == existingModified {
                        state.bytesDone += copy.size
                        report.alreadyThere += 1
                        report.verified.append(copy)
                        break
                    }
                    let size = Self.fileSize(item.source) ?? 0
                    let sourceDigest = try Self.digest(of: item.source, onBytes: onBytes)
                    if try Self.digest(of: existing) == sourceDigest {
                        report.alreadyThere += 1
                        report.verified.append(VerifiedCopy(
                            source: item.source, destination: existing, size: size,
                            sourceModified: Self.modificationDate(item.source), digest: Data(sourceDigest)))
                    } else {
                        // Після сканування змінився файл. Не розриваємо пару новою назвою.
                        throw ImportError.checksumMismatch
                    }
                default:
                    break
                }
            } catch is CancellationError {
                report.cancelled = true
                break
            } catch {
                failed.insert(item.source)
                report.failures.append(.init(file: item.source, error: error))
            }
            state.filesDone += 1
            progress(state)
        }
        return report
    }

    /// Видаляє з картки лише перевірені файли. Перед кожним видаленням ще раз упевнюється,
    /// що копія має той самий SHA-256, а оригінал не змінився: ще раз читає його
    /// з картки (в обхід кешу) і звіряє контрольну суму. Так ловимо й збої читання картки,
    /// які під час копіювання дали б однаково хибні дані і в копію, і в її перевірку.
    public static func deleteOriginals(_ copies: [VerifiedCopy], progress: (DeleteReport, Int) -> Void = { _, _ in }) -> DeleteReport {
        let fm = FileManager.default
        var report = DeleteReport()
        for copy in copies {
            if Task.isCancelled { break }
            defer {
                report.checked += 1
                progress(report, copies.count)
            }
            guard fm.fileExists(atPath: copy.source.path) else { continue }   // уже немає
            guard copy.destination.resolvingSymlinksInPath() != copy.source.resolvingSymlinksInPath(),
                  fileSize(copy.destination) == copy.size else {
                report.kept.append(.init(file: copy.source, reason: .copyMissing))
                continue
            }
            guard fileSize(copy.source) == copy.size, modificationDate(copy.source) == copy.sourceModified else {
                report.kept.append(.init(file: copy.source, reason: .sourceChanged))
                continue
            }
            do {
                guard try Data(digest(of: copy.source)) == copy.digest else {
                    report.kept.append(.init(file: copy.source, reason: .checksumMismatch))
                    continue
                }
                guard try Data(digest(of: copy.destination)) == copy.digest else {
                    report.kept.append(.init(file: copy.source, reason: .copyMissing))
                    continue
                }
                guard fileSize(copy.source) == copy.size, modificationDate(copy.source) == copy.sourceModified else {
                    report.kept.append(.init(file: copy.source, reason: .sourceChanged))
                    continue
                }
                guard unlink(copy.source.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                report.deleted += 1
            } catch is CancellationError {
                break
            } catch {
                report.kept.append(.init(file: copy.source, error: error))
            }
        }
        return report
    }

    // MARK: - Копіювання

    private static let tempPrefix = ".easycamsorter-", tempSuffix = ".part"

    /// Прибирає недописані копії, що лишилися після аварійного завершення попереднього імпорту.
    private static func removeLeftovers(of work: [PlannedItem]) {
        let fm = FileManager.default
        let dirs = Set(work.compactMap { item -> URL? in
            switch item.action {
            case .move(let url), .alreadyImported(let url): return url.deletingLastPathComponent()
            default: return nil
            }
        })
        for dir in dirs {
            for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            where name.hasPrefix(tempPrefix) && name.hasSuffix(tempSuffix) {
                try? fm.removeItem(at: dir.appendingPathComponent(name))
            }
        }
    }

    func copyVerified(from source: URL, to dest: URL, onBytes: (Int) -> Void) throws -> VerifiedCopy {
        let fm = FileManager.default
        let dir = dest.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let attrs = try fm.attributesOfItem(atPath: source.path)
        let modified = attrs[.modificationDate] as? Date
        let created = attrs[.creationDate] as? Date

        // Чи вистачить місця саме на цей файл (із запасом 100 МБ) — щоб не заповнити диск до краю.
        let sourceSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        if let available = Self.availableSpace(at: dir), sourceSize + (100 << 20) > available {
            throw ImportError.notEnoughSpace(needed: sourceSize, available: available)
        }

        // Коротка назва: довга назва файлу + UUID могла б перевищити ліміт у 255 байтів.
        let temp = dir.appendingPathComponent("\(Self.tempPrefix)\(UUID().uuidString)\(Self.tempSuffix)")
        guard fm.createFile(atPath: temp.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temp.path])
        }
        var finished = false
        defer { if !finished { try? fm.removeItem(at: temp) } }

        // Не кешуємо картку в пам'яті, щоб перевірка перед видаленням читала саму картку.
        let input = try Self.uncachedReader(source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: temp)
        // Записане теж не кешуємо: інакше перевірка нижче прочитала б його з пам'яті, а не з диска.
        _ = fcntl(output.fileDescriptor, F_NOCACHE, 1)
        var hasher = SHA256()
        var size: Int64 = 0
        do {
            while true {
                if Task.isCancelled { throw CancellationError() }
                guard let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty else { break }
                hasher.update(data: chunk)
                try output.write(contentsOf: chunk)
                size += Int64(chunk.count)
                onBytes(chunk.count)
            }
            try output.synchronize()   // дочекатися реального запису на диск
            try output.close()
        } catch {
            try? output.close()
            throw error
        }

        let sourceDigest = hasher.finalize()
        guard size == sourceSize, try Self.digest(of: temp) == sourceDigest else {
            throw ImportError.checksumMismatch
        }

        // Дати як в оригіналу — від них залежить сортування файлів без EXIF.
        var newAttrs: [FileAttributeKey: Any] = [:]
        if let modified { newAttrs[.modificationDate] = modified }
        if let created { newAttrs[.creationDate] = created }
        try fm.setAttributes(newAttrs, ofItemAtPath: temp.path)

        try Task.checkCancellation()
        try fm.moveItem(at: temp, to: dest)
        finished = true
        return VerifiedCopy(source: source, destination: dest, size: size, sourceModified: modified,
                            digest: Data(sourceDigest))
    }

    static func uncachedReader(_ url: URL) throws -> FileHandle {
        let handle = try FileHandle(forReadingFrom: url)
        _ = fcntl(handle.fileDescriptor, F_NOCACHE, 1)
        return handle
    }

    static func digest(of url: URL, onBytes: (Int) -> Void = { _ in }) throws -> SHA256.Digest {
        // Читаємо з диска, а не з пам'яті, щоб перевірити саме записане.
        let handle = try uncachedReader(url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            if Task.isCancelled { throw CancellationError() }
            guard let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
            onBytes(chunk.count)
        }
        return hasher.finalize()
    }

    static func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    static func modificationDate(_ url: URL) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }
}
