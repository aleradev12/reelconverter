import Foundation
import XCTest
@testable import ReelConverter

final class AgentControlTests: XCTestCase {
    private var directory: URL!
    private var socketPath: String!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("reelconverter-agent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        socketPath = "/tmp/rc-\(UUID().uuidString.prefix(12)).sock"
    }

    override func tearDownWithError() throws {
        unlink(socketPath)
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    @MainActor
    func testStoreUpdateSettingsValidatesAndRollsBack() async {
        let store = ConverterStore()

        let okResult = await store.handleCommand("update_settings", params: [
            "codec": "h265",
            "bitrate": 2.5,
            "frameRate": "30",
            "resolution": "720",
            "speed": "1.5",
            "encodingPreset": "medium",
            "keepAudio": false,
            "resourceMode": "quiet"
        ])
        XCTAssertTrue(okResult.ok)
        XCTAssertEqual(store.codec, "H.265")
        XCTAssertEqual(store.bitrate, "2.5")
        XCTAssertEqual(store.customBitrate, "2.5")
        XCTAssertEqual(store.frameRate, "30")
        XCTAssertEqual(store.resolution, "720p")
        XCTAssertEqual(store.speed, "1.5")
        XCTAssertEqual(store.customSpeed, "1.5")
        XCTAssertEqual(store.encodingPreset, "medium")
        XCTAssertFalse(store.keepAudio)
        XCTAssertEqual(store.resourceMode, .quiet)

        let badResult = await store.handleCommand("update_settings", params: [
            "bitrate": "-5",
            "codec": "H.264",
            "resourceMode": "full"
        ])
        XCTAssertFalse(badResult.ok)
        XCTAssertEqual(store.codec, "H.265")
        XCTAssertEqual(store.bitrate, "2.5")
        XCTAssertEqual(store.resourceMode, .quiet)

        let badMode = await store.handleCommand("update_settings", params: [
            "resourceMode": "turbo"
        ])
        XCTAssertFalse(badMode.ok)
        XCTAssertEqual(store.resourceMode, .quiet)
    }

    @MainActor
    func testStoreManageQueueOperations() async throws {
        let store = ConverterStore()
        let first = directory.appendingPathComponent("a.mp4")
        let second = directory.appendingPathComponent("b.mp4")
        try Data("a".utf8).write(to: first)
        try Data("b".utf8).write(to: second)

        let addRes = await store.handleCommand("manage_queue", params: [
            "action": "add",
            "paths": [first.path, second.path]
        ])
        XCTAssertTrue(addRes.ok)
        XCTAssertEqual(store.videos.map(\.url.lastPathComponent), ["a.mp4", "b.mp4"])

        let removeRes = await store.handleCommand("manage_queue", params: [
            "action": "remove",
            "paths": [first.path]
        ])
        XCTAssertTrue(removeRes.ok)
        XCTAssertEqual(store.videos.map(\.url.lastPathComponent), ["b.mp4"])

        let replaceRes = await store.handleCommand("manage_queue", params: [
            "action": "replace",
            "paths": [first.path]
        ])
        XCTAssertTrue(replaceRes.ok)
        XCTAssertEqual(store.videos.map(\.url.lastPathComponent), ["a.mp4"])

        let clearRes = await store.handleCommand("manage_queue", params: ["action": "clear"])
        XCTAssertTrue(clearRes.ok)
        XCTAssertTrue(store.videos.isEmpty)

        let missingRes = await store.handleCommand("manage_queue", params: [
            "action": "add",
            "paths": [directory.appendingPathComponent("missing.mp4").path]
        ])
        XCTAssertFalse(missingRes.ok)
    }

    func testMCPServerOverUnixSocketEndToEnd() async throws {
        let store = await MainActor.run { ConverterStore() }
        let server = LocalControlServer(socketPath: socketPath)
        try server.start { method, params in
            await store.handleCommand(method, params: params)
        }
        defer { server.stop() }

        let initReply = ReelConverterMCPServer.processJSONRPC([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": ["protocolVersion": "2024-11-05"]
        ], socketPath: socketPath, autoLaunch: false)
        XCTAssertNotNil(initReply?["result"])

        let notifReply = ReelConverterMCPServer.processJSONRPC([
            "jsonrpc": "2.0",
            "method": "notifications/initialized"
        ], socketPath: socketPath, autoLaunch: false)
        XCTAssertNil(notifReply)

        let toolsReply = ReelConverterMCPServer.processJSONRPC([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/list"
        ], socketPath: socketPath, autoLaunch: false)
        let tools = ((toolsReply?["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        XCTAssertEqual(Set(tools.compactMap { $0["name"] as? String }), ReelConverterTools.names)

        let sample = directory.appendingPathComponent("sample.mp4")
        if let ffmpeg = ConverterStore.findFFmpeg() {
            let gen = Process()
            gen.executableURL = URL(fileURLWithPath: ffmpeg)
            gen.arguments = ["-v", "error", "-f", "lavfi", "-i", "testsrc=duration=1:size=160x120:rate=10", "-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono", "-t", "1", "-c:v", "libx264", "-c:a", "aac", sample.path]
            gen.standardOutput = FileHandle.nullDevice
            gen.standardError = FileHandle.nullDevice
            try gen.run()
            gen.waitUntilExit()
            XCTAssertEqual(gen.terminationStatus, 0)

            let updateCall = ReelConverterMCPServer.processJSONRPC([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "tools/call",
                "params": [
                    "name": "update_settings",
                    "arguments": ["bitrate": "1", "encodingPreset": "ultrafast", "speed": "2"]
                ]
            ], socketPath: socketPath, autoLaunch: false)
            XCTAssertEqual((updateCall?["result"] as? [String: Any])?["isError"] as? Bool, false)

            let convertCall = ReelConverterMCPServer.processJSONRPC([
                "jsonrpc": "2.0",
                "id": 4,
                "method": "tools/call",
                "params": [
                    "name": "start_conversion",
                    "arguments": ["paths": [sample.path], "wait": true]
                ]
            ], socketPath: socketPath, autoLaunch: false)
            let convertResult = convertCall?["result"] as? [String: Any]
            XCTAssertEqual(convertResult?["isError"] as? Bool, false)

            let outputPath = await MainActor.run { store.videos.first?.outputURL?.path }
            XCTAssertNotNil(outputPath)
            if let outputPath {
                XCTAssertTrue(FileManager.default.fileExists(atPath: outputPath))
            }
            let state = await MainActor.run { store.videos.first?.state }
            XCTAssertEqual(state, "Done")
        }
    }
}
