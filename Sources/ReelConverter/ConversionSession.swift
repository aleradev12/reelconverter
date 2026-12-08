import Darwin
import Foundation

/// Tracks active elapsed time while excluding intervals spent paused.
struct ActiveClock: Sendable {
    private(set) var startDate: Date?
    private(set) var pauseDate: Date?
    private(set) var pausedDuration: TimeInterval = 0

    mutating func start(at date: Date = Date()) {
        startDate = date
        pauseDate = nil
        pausedDuration = 0
    }

    mutating func pause(at date: Date = Date()) {
        guard startDate != nil, pauseDate == nil else { return }
        pauseDate = date
    }

    mutating func resume(at date: Date = Date()) {
        guard let pausedAt = pauseDate else { return }
        pausedDuration += max(0, date.timeIntervalSince(pausedAt))
        pauseDate = nil
    }

    func elapsed(at date: Date = Date()) -> TimeInterval {
        guard let startDate else { return 0 }
        let reference = pauseDate ?? date
        return max(0, reference.timeIntervalSince(startDate) - pausedDuration)
    }
}

enum ConversionTiming {
    static func format(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    static func parseOutTimeMicros(from line: Substring) -> Double? {
        if line.hasPrefix("out_time_us=") {
            return Double(line.dropFirst(12))
        }
        if line.hasPrefix("out_time_ms=") {
            return Double(line.dropFirst(12))
        }
        return nil
    }

    static func probeMetadata(for url: URL, ffprobe: String) -> (height: String?, frameRate: String?, duration: Double?) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffprobe)
        process.arguments = [
            "-v", "error",
            "-select_streams", "v:0",
            "-show_entries", "stream=width,height,avg_frame_rate,duration:format=duration",
            "-of", "default=noprint_wrappers=1",
            url.path
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard let text = String(data: data, encoding: .utf8) else { return (nil, nil, nil) }
            var fields: [String: String] = [:]
            var duration: Double?
            for line in text.split(separator: "\n") {
                let pair = line.split(separator: "=", maxSplits: 1).map(String.init)
                guard pair.count == 2 else { continue }
                fields[pair[0]] = pair[1]
                if pair[0] == "duration", let parsed = Double(pair[1]), parsed.isFinite, parsed > 0 {
                    duration = parsed
                }
            }
            let height = fields["height"].map { "\($0)p" }
            var frameRate: String?
            if let fps = fields["avg_frame_rate"] {
                let pair = fps.split(separator: "/").compactMap { Double($0) }
                if pair.count == 2, pair[1] != 0 {
                    frameRate = "\(Int((pair[0] / pair[1]).rounded())) fps"
                }
            }
            return (height, frameRate, duration)
        } catch {
            return (nil, nil, nil)
        }
    }

    static func itemProgress(outTimeMicros: Double, sourceDuration: Double?, speed: Double) -> Double {
        let outSeconds = max(0, outTimeMicros / 1_000_000)
        if let sourceDuration, sourceDuration > 0, speed > 0 {
            let expectedOutput = sourceDuration / speed
            guard expectedOutput > 0 else { return 0 }
            return min(0.99, max(0, outSeconds / expectedOutput))
        }
        // shortcut: without probed source duration, fall back to a bounded heuristic curve
        return min(0.92, max(0, 0.15 + outSeconds / 1000))
    }

    static func estimatedRemaining(elapsed: TimeInterval, progress: Double) -> TimeInterval? {
        guard elapsed.isFinite, progress.isFinite, elapsed >= 0.5, progress >= 0.01, progress < 1.0 else {
            return nil
        }
        return max(0, elapsed * (1.0 - progress) / progress)
    }

    static func overallProgress(
        completedOutputDuration: Double,
        activeOutputDuration: Double,
        activeProgress: Double,
        totalOutputDuration: Double,
        completedCount: Int,
        totalCount: Int
    ) -> Double? {
        let clampedActive = min(1, max(0, activeProgress))
        if totalOutputDuration > 0 {
            let done = completedOutputDuration + activeOutputDuration * clampedActive
            return min(0.999, max(0, done / totalOutputDuration))
        }
        if totalCount > 0 {
            let done = Double(completedCount) + clampedActive
            return min(0.999, max(0, done / Double(totalCount)))
        }
        return nil
    }
}

enum ResourceMode: String, CaseIterable, Sendable {
    case full
    case balanced
    case quiet

    static let taskpolicyPath = "/usr/sbin/taskpolicy"

    var title: String {
        switch self {
        case .full: "Full"
        case .balanced: "Balanced"
        case .quiet: "Quiet"
        }
    }

    var subtitle: String {
        switch self {
        case .full: "Default threads"
        case .balanced: "Fewer threads"
        case .quiet: "Background"
        }
    }

    var helpText: String {
        switch self {
        case .full: "Uses FFmpeg's default thread count at normal priority"
        case .balanced: "Uses fewer FFmpeg threads at utility priority"
        case .quiet: "Uses minimal FFmpeg threads and macOS background scheduling"
        }
    }

    func threadLimit(totalCores: Int = ProcessInfo.processInfo.activeProcessorCount) -> Int? {
        switch self {
        case .full: nil
        case .balanced: max(2, totalCores / 2)
        case .quiet: max(1, min(2, max(1, totalCores / 4)))
        }
    }

    func decoderThreadArguments(totalCores: Int = ProcessInfo.processInfo.activeProcessorCount) -> [String] {
        guard let threads = threadLimit(totalCores: totalCores) else { return [] }
        return ["-threads", "\(threads)"]
    }

    func encoderThreadArguments(codec: String, totalCores: Int = ProcessInfo.processInfo.activeProcessorCount) -> [String] {
        guard let threads = threadLimit(totalCores: totalCores) else { return [] }
        var args = ["-threads", "\(threads)"]
        if codec == "H.265" {
            args += ["-x265-params", "pools=\(threads)"]
        }
        return args
    }

    func wrappedLaunch(
        executablePath: String,
        arguments: [String],
        taskpolicyAvailable: Bool = FileManager.default.isExecutableFile(atPath: taskpolicyPath)
    ) -> (executableURL: URL, arguments: [String]) {
        guard taskpolicyAvailable else {
            return (URL(fileURLWithPath: executablePath), arguments)
        }
        switch self {
        case .full:
            return (URL(fileURLWithPath: executablePath), arguments)
        case .balanced:
            return (URL(fileURLWithPath: Self.taskpolicyPath), ["-c", "utility", executablePath] + arguments)
        case .quiet:
            return (URL(fileURLWithPath: Self.taskpolicyPath), ["-b", executablePath] + arguments)
        }
    }
}

/// Coordinates pause, resume, and cancellation for the currently running FFmpeg process.
final class ProcessControl: @unchecked Sendable {
    private let lock = NSLock()
    private var active = false
    private var paused = false
    private var cancelled = false
    private var currentProcess: Process?
    private var activeTemporaryURL: URL?

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    func setActive(_ value: Bool) {
        lock.lock()
        active = value
        lock.unlock()
    }

    var isPaused: Bool {
        lock.lock()
        defer { lock.unlock() }
        return paused
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func reset() {
        lock.lock()
        paused = false
        cancelled = false
        currentProcess = nil
        activeTemporaryURL = nil
        lock.unlock()
    }

    func run(_ process: Process, temporaryURL: URL? = nil) throws {
        lock.lock()
        if cancelled {
            lock.unlock()
            throw CancellationError()
        }
        do {
            try process.run()
        } catch {
            lock.unlock()
            throw error
        }
        currentProcess = process
        activeTemporaryURL = temporaryURL
        let shouldStop = paused
        lock.unlock()

        if shouldStop, process.isRunning, process.processIdentifier > 0 {
            kill(process.processIdentifier, SIGSTOP)
        }
    }

    func detach(_ process: Process) {
        lock.lock()
        if currentProcess === process {
            currentProcess = nil
            activeTemporaryURL = nil
        }
        lock.unlock()
    }

    @discardableResult
    func pause() -> Bool {
        lock.lock()
        guard !cancelled, !paused else {
            lock.unlock()
            return false
        }
        paused = true
        let process = currentProcess
        lock.unlock()

        if let process, process.isRunning, process.processIdentifier > 0 {
            kill(process.processIdentifier, SIGSTOP)
        }
        return true
    }

    @discardableResult
    func resume() -> Bool {
        lock.lock()
        guard !cancelled, paused else {
            lock.unlock()
            return false
        }
        paused = false
        let process = currentProcess
        lock.unlock()

        if let process, process.isRunning, process.processIdentifier > 0 {
            kill(process.processIdentifier, SIGCONT)
        }
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let wasPaused = paused
        paused = false
        let process = currentProcess
        let temporaryURL = activeTemporaryURL
        lock.unlock()

        if let process, process.isRunning {
            let pid = process.processIdentifier
            if wasPaused, pid > 0 {
                kill(pid, SIGCONT)
            }
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.6) {
                if process.isRunning, pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
        }
        if let temporaryURL {
            try? FileManager.default.removeItem(at: temporaryURL)
        }
    }

    func applyResourceMode(_ mode: ResourceMode) {
        lock.lock()
        let process = currentProcess
        lock.unlock()

        guard let process, process.isRunning else { return }
        let pid = process.processIdentifier
        guard pid > 0, FileManager.default.isExecutableFile(atPath: ResourceMode.taskpolicyPath) else { return }

        let policyFlag = mode == .quiet ? "-b" : "-B"
        DispatchQueue.global(qos: .utility).async {
            let policy = Process()
            policy.executableURL = URL(fileURLWithPath: ResourceMode.taskpolicyPath)
            policy.arguments = [policyFlag, "-p", "\(pid)"]
            policy.standardOutput = FileHandle.nullDevice
            policy.standardError = FileHandle.nullDevice
            guard (try? policy.run()) != nil else { return }
            policy.waitUntilExit()
        }
    }
}
