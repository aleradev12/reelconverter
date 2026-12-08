import Foundation
import XCTest
@testable import ReelConverter

final class QueueAndTrashTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("reelconverter-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    @MainActor
    func testNewFilesWaitUnlessAddedToTheCurrentRun() async throws {
        guard let ffmpeg = ConverterStore.findFFmpeg() else { throw XCTSkip("FFmpeg is needed for this test") }
        let first = directory.appendingPathComponent("first.mp4")
        let later = directory.appendingPathComponent("later.mp4")
        let queued = directory.appendingPathComponent("queued.mp4")
        let generate = Process()
        generate.executableURL = URL(fileURLWithPath: ffmpeg)
        generate.arguments = ["-v", "error", "-f", "lavfi", "-i", "color=size=160x120:rate=10:duration=1", "-c:v", "libx264", first.path]
        try generate.run()
        generate.waitUntilExit()
        XCTAssertEqual(generate.terminationStatus, 0)
        try FileManager.default.copyItem(at: first, to: later)
        try FileManager.default.copyItem(at: first, to: queued)

        let store = ConverterStore()
        store.keepAudio = false
        store.addFiles([first])
        XCTAssertNil(store.startConversion(presentAlerts: false))
        XCTAssertTrue(store.pauseConversion())
        store.addFiles([later, queued, queued])
        XCTAssertEqual(store.videos.map(\.url), [first, later, queued])
        XCTAssertTrue(store.isWaitingForNextRun(store.videos[1]))
        XCTAssertTrue(store.isWaitingForNextRun(store.videos[2]))
        XCTAssertEqual(store.runTotalCount, 1)

        let queuedID = store.videos[2].id
        store.enqueueForCurrentRun(queuedID)
        store.enqueueForCurrentRun(queuedID)
        XCTAssertFalse(store.isWaitingForNextRun(store.videos[2]))
        XCTAssertEqual(store.runTotalCount, 2)
        XCTAssertTrue(store.resumeConversion())
        await store.waitForConversion()

        XCTAssertEqual(store.videos.map(\.state), ["Done", "Ready", "Done"])
        XCTAssertNil(store.videos[1].outputURL)
        XCTAssertEqual(store.runCompletedCount, 2)
        XCTAssertEqual(store.batchProgress, 1)
        let firstOutput = try XCTUnwrap(store.videos[0].outputURL)

        XCTAssertNil(store.startConversion(presentAlerts: false))
        XCTAssertEqual(store.runTotalCount, 1)
        await store.waitForConversion()
        XCTAssertEqual(store.videos.map(\.state), ["Done", "Done", "Done"])
        XCTAssertEqual(store.videos[0].outputURL, firstOutput)
    }

    @MainActor
    func testTrashOnlyMovesTheSelectedFinishedFile() throws {
        let files = FileManager.default
        let original = directory.appendingPathComponent("original.mp4")
        let output = directory.appendingPathComponent("converted.mp4")
        let trash = directory.appendingPathComponent("trash")
        try files.createDirectory(at: trash, withIntermediateDirectories: false)
        let moveToTrash = { (url: URL) in
            try files.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
        }
        for url in [original, output] { try Data("test video".utf8).write(to: url) }

        let store = ConverterStore()
        let item = VideoItem(url: original)
        store.videos = [item]
        XCTAssertThrowsError(try store.trashFile(original, for: item.id, moveToTrash: moveToTrash))
        XCTAssertTrue(files.fileExists(atPath: original.path))

        store.videos[0].state = "Done"
        store.videos[0].outputURL = output
        store.isConverting = true
        XCTAssertThrowsError(try store.trashFile(output, for: item.id, moveToTrash: moveToTrash))
        store.isConverting = false
        XCTAssertTrue(files.fileExists(atPath: output.path))

        try store.trashFile(original, for: item.id, moveToTrash: moveToTrash)
        XCTAssertFalse(files.fileExists(atPath: original.path))
        XCTAssertTrue(files.fileExists(atPath: trash.appendingPathComponent(original.lastPathComponent).path))
        XCTAssertTrue(store.videos[0].isOriginalTrashed)
        XCTAssertFalse(store.hasConvertibleVideos)
        XCTAssertTrue(files.fileExists(atPath: output.path))
        XCTAssertEqual(store.videos[0].outputURL, output)

        try store.trashFile(output, for: item.id, moveToTrash: moveToTrash)
        XCTAssertFalse(files.fileExists(atPath: output.path))
        XCTAssertTrue(files.fileExists(atPath: trash.appendingPathComponent(output.lastPathComponent).path))
        XCTAssertNil(store.videos[0].outputURL)
        XCTAssertEqual(store.videos[0].state, "Done")
    }

    @MainActor
    func testTrashFailureKeepsTheFileReference() throws {
        let original = directory.appendingPathComponent("original.mp4")
        let output = directory.appendingPathComponent("converted.mp4", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let item = VideoItem(url: original, state: "Done", outputURL: output)
        let store = ConverterStore()
        store.videos = [item]

        XCTAssertThrowsError(try store.trashFile(output, for: item.id))
        XCTAssertEqual(store.videos[0].outputURL, output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
    }
}
