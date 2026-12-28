import AVFoundation
import Foundation
import Testing
@testable import SorterCore

// Надійність імпорту: зовнішні диски, перевірка з диска, повторний імпорт, пропущені файли.

/// Яку частку файлу macOS тримає в пам'яті (0…1).
private func cachedShare(of url: URL) throws -> Double {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let size = Int(try #require(Importer.fileSize(url)))
    let map = try #require(mmap(nil, size, PROT_READ, MAP_SHARED, handle.fileDescriptor, 0))
    defer { munmap(map, size) }
    var pages = [CChar](repeating: 0, count: (size + Int(getpagesize()) - 1) / Int(getpagesize()))
    try #require(mincore(map, size, &pages) == 0)
    return Double(pages.filter { $0 & 1 != 0 }.count) / Double(pages.count)
}

@Test func copyIsVerifiedFromDiskNotFromMemory() throws {
    let t = try TempFolder()
    let source = t.url.appendingPathComponent("a.mp4")
    try Data(repeating: 7, count: 32 << 20).write(to: source)
    let copy = try Importer().copyVerified(from: source, to: t.url.appendingPathComponent("out/a.mp4"), onBytes: { _ in })
    // Якби копія лежала в кеші, перевірка читала б її звідти, а не з диска.
    #expect(try cachedShare(of: copy.destination) < 0.5)
}

/// Для несистемних томів macOS повертає 0 у volumeAvailableCapacityForImportantUsage.
@Test func externalVolumeHasSpaceAndIsVerifiedFromDisk() throws {
    let t = try TempFolder()
    let mount = t.url.appendingPathComponent("disk", isDirectory: true)
    try t.dir("disk")
    func hdiutil(_ args: String...) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }
    let image = t.url.appendingPathComponent("disk.sparseimage").path
    try #require(try hdiutil("create", "-quiet", "-size", "5g", "-type", "SPARSE", "-fs", "ExFAT", "-volname", "SorterTest", image) == 0)
    try #require(try hdiutil("attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, image) == 0)
    defer { _ = try? hdiutil("detach", "-quiet", "-force", mount.path) }
    #expect(try #require(Importer.availableSpace(at: mount)) > 4_000_000_000)

    let source = t.url.appendingPathComponent("a.mp4")
    try Data(repeating: 7, count: 32 << 20).write(to: source)
    let copy = try Importer().copyVerified(from: source, to: mount.appendingPathComponent("a.mp4"), onBytes: { _ in })
    #expect(try cachedShare(of: copy.destination) < 0.5)
}

@Test func leftoverPartialCopiesAreRemovedOnNextImport() async throws {
    let f = ImportFixture(days: ["a.jpg": may15])
    try f.card.file("a.jpg")
    try f.pictures.file("15 травня 2024/.easycamsorter-1234.part", "half")
    try f.pictures.file("15 травня 2024/.notes.part", "not ours")
    _ = try await f.importAll()
    #expect(f.pictures.allFiles() == ["15 травня 2024/.notes.part", "15 травня 2024/a.jpg"])
}

@Test func reimportComparesOnceAndReportsProgress() async throws {
    let f = ImportFixture(days: ["a.jpg": may15, "b.jpg": may15])
    try f.card.file("a.jpg", "one")
    try f.card.file("b.jpg", "two")
    _ = try await f.importAll()

    final class Steps: @unchecked Sendable { var last = (0, 0) }
    let steps = Steps()
    let plan = try await Planner(reader: FakeReader(days: f.days)).makePlan(
        root: f.card.url, naming: .dayMonthYear, importInto: f.pictures.url,
        comparing: { steps.last = ($0, $1) })
    #expect(steps.last == (2, 2))

    // Файли без змін вдруге не читаються: інакше заборона читання дала б помилку.
    let locked = f.pictures.url.appendingPathComponent("15 травня 2024/a.jpg")
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
    let report = Importer().run(plan)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path)
    #expect(report.alreadyThere == 2)
    #expect(Importer.deleteOriginals(report.verified).deleted == 2)
}

@Test func copyChangedAfterScanIsCaughtOnReimport() async throws {
    let f = ImportFixture(days: ["a.jpg": may15])
    try f.card.file("a.jpg", "abc")
    _ = try await f.importAll()
    let plan = try await f.plan()
    try f.pictures.file("15 травня 2024/a.jpg", "bad")   // той самий розмір, інша дата зміни
    let report = Importer().run(plan)
    #expect(report.verified.isEmpty)
    #expect(report.failures.map(\.reason) == [.checksumMismatch])
}

@Test func importReportListsFilesLeftOnCard() async throws {
    let f = ImportFixture(days: ["a.jpg": may15])
    try f.card.file("a.jpg")
    try f.card.file("notes.txt")
    try f.card.file("nodate.jpg")
    try f.card.file("M0100.CTG")          // службовий — не згадуємо
    let report = try await f.importAll()
    #expect(Set(report.skipped.map(\.lastPathComponent)) == ["notes.txt", "nodate.jpg"])
}

@Test func cancelledDeletionKeepsOriginals() async throws {
    let f = ImportFixture(days: ["a.jpg": may15, "b.jpg": may15])
    try f.card.file("a.jpg")
    try f.card.file("b.jpg")
    let report = try await f.importAll()
    let result = await Task {
        Importer.deleteOriginals(report.verified) { _, _ in withUnsafeCurrentTask { $0?.cancel() } }
    }.value
    #expect(result.deleted == 1)
    #expect(result.kept.isEmpty)
    #expect(f.card.allFiles().count == 1)
}

// MARK: - Нові формати

@Test func addedFormats() {
    for (ext, kind) in [("TIF", FileKind.photo), ("tiff", .photo), ("GPR", .raw), ("MXF", .video),
                        ("CRM", .video), ("insv", .video), ("WAV", .audio)] {
        #expect(FileKind.of(extension: ext) == kind)
    }
}

@Test func lonelyWavIsImportedToAudioFolder() async throws {
    let f = ImportFixture(days: ["ZOOM0001.WAV": jan2])
    try f.card.file("ZOOM0001.WAV")
    _ = try await f.importAll()
    #expect(f.pictures.allFiles() == ["2 січня 2025/audio/ZOOM0001.WAV"])
}

@Test func wavFollowsItsPhotoButLonelyOneStaysWhenOrganizing() async throws {
    let t = try TempFolder()
    try t.file("15 травня 2024/raw/DSC1.ARW", "old")
    try t.file("DCIM/DSC1.ARW", "new")
    try t.file("DCIM/DSC1.WAV", "memo")
    try t.file("ZOOM0001.WAV", "sound")
    let days = ["DSC1.ARW": may15, "ZOOM0001.WAV": jan2]
    _ = try await sort(t, days)
    #expect(t.allFiles() == [
        "15 травня 2024/raw/DSC1.ARW",
        "15 травня 2024/raw/DSC1_1.ARW",
        "15 травня 2024/raw/DSC1_1.WAV",
        "ZOOM0001.WAV",
    ])
    let (plan, _) = try await sort(t, days.merging(["DSC1_1.ARW": may15]) { a, _ in a })
    #expect(!plan.summary.hasWork)
}

/// .lrv та .insv — це MP4, але за розширенням AVFoundation їх не відкриває.
@Test(arguments: ["mp4", "LRV", "insv"])
func systemReaderReadsMp4UnderOtherExtensions(ext: String) async throws {
    let t = try TempFolder()
    let mp4 = t.url.appendingPathComponent("source.mp4")
    let writer = try AVAssetWriter(outputURL: mp4, fileType: .mp4)
    let date = AVMutableMetadataItem()
    date.identifier = .commonIdentifierCreationDate
    date.value = "2024-05-15T12:00:00+0300" as NSString
    writer.metadata = [date]
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
    writer.add(input)
    try #require(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
    try #require(adaptor.append(try #require(buffer), withPresentationTime: .zero))
    input.markAsFinished()
    await writer.finishWriting()
    try #require(writer.status == .completed)

    let file = t.url.appendingPathComponent("clip.\(ext)")
    try FileManager.default.copyItem(at: mp4, to: file)
    let capture = await SystemDateReader().captureDay(of: file, kind: FileKind.of(file))
    #expect(capture?.source == .video)
}
