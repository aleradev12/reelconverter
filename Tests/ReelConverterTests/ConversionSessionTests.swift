import Foundation
import XCTest
@testable import ReelConverter

final class ConversionSessionTests: XCTestCase {
    func testActiveClockExcludesPausedIntervals() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var clock = ActiveClock()
        clock.start(at: t0)
        XCTAssertEqual(clock.elapsed(at: t0.addingTimeInterval(10)), 10, accuracy: 0.001)

        clock.pause(at: t0.addingTimeInterval(10))
        XCTAssertEqual(clock.elapsed(at: t0.addingTimeInterval(25)), 10, accuracy: 0.001)

        clock.resume(at: t0.addingTimeInterval(25))
        XCTAssertEqual(clock.elapsed(at: t0.addingTimeInterval(30)), 15, accuracy: 0.001)

        clock.pause(at: t0.addingTimeInterval(30))
        XCTAssertEqual(clock.elapsed(at: t0.addingTimeInterval(60)), 15, accuracy: 0.001)
    }

    func testDurationFormattingAndProgressEstimates() {
        XCTAssertEqual(ConversionTiming.format(0), "0:00")
        XCTAssertEqual(ConversionTiming.format(65), "1:05")
        XCTAssertEqual(ConversionTiming.format(3665), "1:01:05")

        XCTAssertEqual(
            ConversionTiming.itemProgress(outTimeMicros: 5_000_000, sourceDuration: 20, speed: 2),
            0.5,
            accuracy: 0.001
        )
        XCTAssertEqual(
            ConversionTiming.estimatedRemaining(elapsed: 10, progress: 0.25) ?? -1,
            30,
            accuracy: 0.01
        )
        XCTAssertNil(ConversionTiming.estimatedRemaining(elapsed: 0.2, progress: 0.5))
        XCTAssertNil(ConversionTiming.estimatedRemaining(elapsed: 10, progress: 0.005))
        XCTAssertNil(ConversionTiming.estimatedRemaining(elapsed: 10, progress: 1.0))

        XCTAssertEqual(
            ConversionTiming.overallProgress(
                completedOutputDuration: 10,
                activeOutputDuration: 60,
                activeProgress: 0.5,
                totalOutputDuration: 100,
                completedCount: 1,
                totalCount: 3
            ) ?? -1,
            0.4,
            accuracy: 0.001
        )
        XCTAssertEqual(
            ConversionTiming.overallProgress(
                completedOutputDuration: 0,
                activeOutputDuration: 0,
                activeProgress: 0.5,
                totalOutputDuration: 0,
                completedCount: 1,
                totalCount: 4
            ) ?? -1,
            0.375,
            accuracy: 0.001
        )
    }

    func testParseOutTimeMicrosSupportsUsAndMsKeys() {
        XCTAssertEqual(ConversionTiming.parseOutTimeMicros(from: "out_time_us=1250000"[...]), 1_250_000)
        XCTAssertEqual(ConversionTiming.parseOutTimeMicros(from: "out_time_ms=1250000"[...]), 1_250_000)
        XCTAssertNil(ConversionTiming.parseOutTimeMicros(from: "bitrate=1200kbits/s"[...]))
    }

    func testProcessControlPauseResumeAndCancelWhilePaused() throws {
        let control = ProcessControl()
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent(".reelconverter-test-\(UUID().uuidString).mp4")
        try Data("partial".utf8).write(to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["5"]

        try control.run(process, temporaryURL: temp)
        XCTAssertTrue(process.isRunning)

        XCTAssertTrue(control.pause())
        XCTAssertTrue(control.isPaused)
        XCTAssertTrue(process.isRunning)

        XCTAssertTrue(control.resume())
        XCTAssertFalse(control.isPaused)
        XCTAssertTrue(process.isRunning)

        XCTAssertTrue(control.pause())
        control.cancel()
        XCTAssertTrue(control.isCancelled)
        XCTAssertFalse(control.isPaused)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))

        let deadline = Date().addingTimeInterval(2.0)
        while process.isRunning && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertFalse(process.isRunning)
        control.detach(process)
    }

    func testResourceModeThreadLimitsAndLaunchWrapping() {
        XCTAssertNil(ResourceMode.full.threadLimit(totalCores: 10))
        XCTAssertEqual(ResourceMode.balanced.threadLimit(totalCores: 10), 5)
        XCTAssertEqual(ResourceMode.quiet.threadLimit(totalCores: 10), 2)
        XCTAssertEqual(ResourceMode.quiet.threadLimit(totalCores: 4), 1)

        XCTAssertEqual(ResourceMode.full.encoderThreadArguments(codec: "H.265", totalCores: 10), [])
        XCTAssertEqual(
            ResourceMode.balanced.encoderThreadArguments(codec: "H.264", totalCores: 10),
            ["-threads", "5"]
        )
        XCTAssertEqual(
            ResourceMode.quiet.encoderThreadArguments(codec: "H.265", totalCores: 10),
            ["-threads", "2", "-x265-params", "pools=2"]
        )

        let fullLaunch = ResourceMode.full.wrappedLaunch(executablePath: "/opt/homebrew/bin/ffmpeg", arguments: ["-version"], taskpolicyAvailable: true)
        XCTAssertEqual(fullLaunch.executableURL.path, "/opt/homebrew/bin/ffmpeg")
        XCTAssertEqual(fullLaunch.arguments, ["-version"])

        let balancedLaunch = ResourceMode.balanced.wrappedLaunch(executablePath: "/opt/homebrew/bin/ffmpeg", arguments: ["-version"], taskpolicyAvailable: true)
        XCTAssertEqual(balancedLaunch.executableURL.path, ResourceMode.taskpolicyPath)
        XCTAssertEqual(balancedLaunch.arguments, ["-c", "utility", "/opt/homebrew/bin/ffmpeg", "-version"])

        let quietLaunch = ResourceMode.quiet.wrappedLaunch(executablePath: "/opt/homebrew/bin/ffmpeg", arguments: ["-version"], taskpolicyAvailable: true)
        XCTAssertEqual(quietLaunch.executableURL.path, ResourceMode.taskpolicyPath)
        XCTAssertEqual(quietLaunch.arguments, ["-b", "/opt/homebrew/bin/ffmpeg", "-version"])
    }
}
