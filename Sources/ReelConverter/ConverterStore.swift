import AppKit
import Foundation
import SwiftUI

struct VideoItem: Identifiable {
    let id = UUID()
    let url: URL
    var state = "Ready"
    var progress = 0.0
    var outputURL: URL?
    var isOriginalTrashed = false
    var sourceDuration: Double?
    var conversionElapsed: TimeInterval?
    var conversionRemaining: TimeInterval?
}

@MainActor
final class ConverterStore: ObservableObject {
    nonisolated static let codecs = ["H.264", "H.265"]
    nonisolated static let rates = ["Original", "10", "24", "25", "30", "60"]
    nonisolated static let bitrates = ["0.025", "0.1", "0.25", "0.5", "2", "5", "8", "12", "20"]
    nonisolated static let resolutions = ["Original", "2160p", "1440p", "1080p", "720p", "480p"]
    nonisolated static let encodingPresets = ["ultrafast", "faster", "fast", "medium", "slow", "veryslow"]
    nonisolated static let validEncodingPresets = ["ultrafast", "superfast", "veryfast", "faster", "fast", "medium", "slow", "slower", "veryslow"]
    nonisolated static let speeds = ["0.5", "1", "2", "16"]

    @Published var videos: [VideoItem] = []
    @Published var codec = "H.264"
    @Published var bitrate = "5"
    @Published var customBitrate = ""
    @Published var frameRate = "Original"
    @Published var resolution = "Original"
    @Published var speed = "1"
    @Published var encodingPreset = "faster"
    @Published var resourceMode: ResourceMode = .full
    @Published var customFrameRate = ""
    @Published var customResolution = ""
    @Published var customSpeed = ""
    @Published var keepAudio = true
    @Published var isConverting = false
    @Published var isPaused = false
    @Published var batchElapsed: TimeInterval = 0
    @Published var batchRemaining: TimeInterval?
    @Published var batchProgress = 0.0
    @Published var runTotalCount = 0
    @Published var runCompletedCount = 0
    @Published var lastBatchSummary: String?
    @Published var dependenciesAvailable = false
    @Published var homebrewPath: String?
    @Published var showDependencySheet = false
    @Published var isInstallingFFmpeg = false
    @Published var installationMessage = ""
    @Published var installationOutput = ""
    @Published var showError = false
    @Published var status = "Add videos to get started"
    @Published var sourceFrameRate = "—"
    @Published var sourceHeight = "—"
    @Published private var runVideoIDs: [UUID] = []

    let processControl = ProcessControl()
    private var batchClock = ActiveClock()
    private var itemClock = ActiveClock()
    private var activeConversionSpeed = 1.0
    private var activeVideoID: UUID?
    private var tickerTask: Task<Void, Never>?
    private var conversionTask: Task<Void, Never>?
    private var installerProcess: Process?
    private var controlServer: LocalControlServer?

    var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.2"
    }

    func registerExitGuard() {
        AppExitGuard.shared.isConverting = { [weak self] in self?.processControl.isActive ?? false }
        AppExitGuard.shared.cancelAll = { [weak self] in
            self?.processControl.cancel()
            self?.stopControlServer()
        }
    }

    func startControlServer() {
        guard controlServer == nil else { return }
        let server = LocalControlServer()
        do {
            try server.start { [weak self] method, params in
                guard let self else { return (false, nil, "ReelConverter is unavailable.") }
                return await self.handleCommand(method, params: params)
            }
            controlServer = server
        } catch {
            // Keep GUI usable even if another instance owns the control socket.
        }
    }

    func stopControlServer() {
        controlServer?.stop()
        controlServer = nil
    }

    func checkDependencies() {
        homebrewPath = Self.findHomebrew()
        dependenciesAvailable = Self.findFFmpeg() != nil && Self.findFFprobe() != nil
        if dependenciesAvailable {
            showDependencySheet = false
            installationMessage = "FFmpeg is ready."
        } else {
            showDependencySheet = true
        }
    }

    func installFFmpeg() {
        guard let homebrewPath else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: homebrewPath)
        // The user explicitly requested installation; a GUI process has no terminal to answer Homebrew's prompt.
        process.arguments = ["install", "--yes", "ffmpeg"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        installationOutput = ""
        installationMessage = "Installing FFmpeg with Homebrew…"
        isInstallingFFmpeg = true
        installerProcess = process

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            let text = String(decoding: data, as: UTF8.self)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.installationOutput = String((self.installationOutput + text).suffix(16_000))
            }
        }
        process.terminationHandler = { [weak self] finishedProcess in
            pipe.fileHandleForReading.readabilityHandler = nil
            let succeeded = finishedProcess.terminationStatus == 0
            let toolsAvailable = Self.findFFmpeg() != nil && Self.findFFprobe() != nil
            let exitMessage = "Homebrew could not install FFmpeg (exit code \(finishedProcess.terminationStatus))."
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.installerProcess = nil
                self.isInstallingFFmpeg = false
                self.dependenciesAvailable = toolsAvailable
                if succeeded && toolsAvailable {
                    self.messageOnReady()
                } else {
                    let log = self.installationOutput.lowercased()
                    if toolsAvailable {
                        self.installationMessage = "FFmpeg works despite the Homebrew error. Review the log if you need to fix Homebrew."
                    } else if !succeeded && log.contains("could not symlink") && log.contains("sdl2") {
                        self.installationMessage = "Homebrew found an SDL2 link conflict. If you do not need the old SDL2 links, run `brew unlink sdl2` in Terminal and retry. Otherwise, review the log before changing your setup."
                    } else {
                        self.installationMessage = succeeded
                            ? "Installation finished, but ffmpeg or ffprobe still cannot run. Check your Homebrew installation."
                            : exitMessage
                    }
                    self.showDependencySheet = true
                }
            }
        }
        do {
            try process.run()
        } catch {
            isInstallingFFmpeg = false
            installerProcess = nil
            installationMessage = "Could not start Homebrew: \(error.localizedDescription)"
        }
    }

    private func messageOnReady() {
        installationMessage = "FFmpeg is ready."
        showDependencySheet = false
    }

    var hasConvertibleVideos: Bool { videos.contains { !$0.isOriginalTrashed } }

    func addFiles(_ urls: [URL]) {
        var existing = Set(videos.filter { !$0.isOriginalTrashed }.map { $0.url.standardizedFileURL })
        let added = urls.filter { $0.isFileURL && existing.insert($0.standardizedFileURL).inserted }.map { VideoItem(url: $0) }
        guard !added.isEmpty else { return }
        videos.append(contentsOf: added)
        if !isConverting {
            lastBatchSummary = nil
            status = "Output files will be saved next to the originals"
        }
        probeAddedFiles(added)
    }

    func isWaitingForNextRun(_ item: VideoItem) -> Bool {
        isConverting && item.state == "Ready" && !item.isOriginalTrashed && !runVideoIDs.contains(item.id)
    }

    func enqueueForCurrentRun(_ id: UUID) {
        guard !processControl.isCancelled,
              let item = videos.first(where: { $0.id == id }), isWaitingForNextRun(item) else { return }
        runVideoIDs.append(id)
        refreshProgressMetrics()
    }

    private func probeAddedFiles(_ added: [VideoItem]) {
        guard let ffprobe = Self.findFFprobe() else { return }
        let targets = added.map { ($0.id, $0.url) }
        Task { @MainActor [weak self] in
            guard let self else { return }
            for (id, url) in targets {
                let meta = await Task.detached(priority: .utility) {
                    ConversionTiming.probeMetadata(for: url, ffprobe: ffprobe)
                }.value
                if let index = self.videos.firstIndex(where: { $0.id == id }) {
                    self.videos[index].sourceDuration = meta.duration
                }
                if let first = self.videos.first, first.id == id, !first.isOriginalTrashed {
                    if let height = meta.height { self.sourceHeight = height }
                    if let fps = meta.frameRate { self.sourceFrameRate = fps }
                }
            }
            if self.isConverting { self.refreshProgressMetrics() }
        }
    }

    func removeVideo(at index: Int) {
        guard !isConverting, videos.indices.contains(index) else { return }
        videos.remove(at: index)
        if videos.isEmpty {
            sourceHeight = "—"
            sourceFrameRate = "—"
            lastBatchSummary = nil
            status = "Add videos to get started"
        }
    }

    func trashFile(
        _ url: URL,
        for id: UUID,
        moveToTrash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    ) throws {
        guard !isConverting, let item = videos.first(where: { $0.id == id }), item.state == "Done",
              (!item.isOriginalTrashed && item.url == url) || item.outputURL == url else {
            throw ConversionError.message("This file is no longer available to move to the Trash.")
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true || values.isSymbolicLink == true else {
            throw ConversionError.message("The selected path is not a file.")
        }
        try moveToTrash(url)

        let trashed = url.standardizedFileURL
        for index in videos.indices {
            if videos[index].url.standardizedFileURL == trashed {
                videos[index].isOriginalTrashed = true
            }
            if videos[index].outputURL?.standardizedFileURL == trashed {
                videos[index].outputURL = nil
            }
        }
        if videos.first?.isOriginalTrashed == true {
            sourceHeight = "—"
            sourceFrameRate = "—"
        }
    }

    func clearQueue() {
        guard !isConverting else { return }
        videos.removeAll()
        sourceHeight = "—"
        sourceFrameRate = "—"
        lastBatchSummary = nil
        status = "Queue cleared"
    }

    @discardableResult
    func togglePause() -> Bool {
        guard isConverting else { return false }
        return isPaused ? resumeConversion() : pauseConversion()
    }

    @discardableResult
    func pauseConversion() -> Bool {
        guard isConverting, !isPaused, processControl.pause() else { return false }
        let now = Date()
        isPaused = true
        batchClock.pause(at: now)
        itemClock.pause(at: now)
        if let activeVideoID, let idx = videos.firstIndex(where: { $0.id == activeVideoID }) {
            videos[idx].state = "Paused"
        }
        status = "Paused"
        refreshProgressMetrics(now: now)
        return true
    }

    @discardableResult
    func resumeConversion() -> Bool {
        guard isConverting, isPaused, processControl.resume() else { return false }
        let now = Date()
        isPaused = false
        batchClock.resume(at: now)
        itemClock.resume(at: now)
        if let activeVideoID, let idx = videos.firstIndex(where: { $0.id == activeVideoID }) {
            videos[idx].state = "Converting…"
        }
        status = "Converting…"
        refreshProgressMetrics(now: now)
        return true
    }

    @discardableResult
    func cancelConversion() -> Bool {
        guard isConverting else { return false }
        processControl.cancel()
        isPaused = false
        status = "Cancelling…"
        return true
    }

    func refreshProgressMetrics(now: Date = Date()) {
        batchElapsed = batchClock.elapsed(at: now)
        if let activeVideoID, let idx = videos.firstIndex(where: { $0.id == activeVideoID }) {
            let itemElapsed = itemClock.elapsed(at: now)
            videos[idx].conversionElapsed = itemElapsed
            videos[idx].conversionRemaining = ConversionTiming.estimatedRemaining(elapsed: itemElapsed, progress: videos[idx].progress)
        }

        let runIDs = Set(runVideoIDs)
        let runItems = videos.filter { runIDs.contains($0.id) }
        runTotalCount = runItems.count
        let completedItems = runItems.filter { $0.state == "Done" }
        runCompletedCount = completedItems.count

        let speedValue = max(0.01, activeConversionSpeed)
        let allHaveDurations = !runItems.isEmpty && runItems.allSatisfy { ($0.sourceDuration ?? 0) > 0 }
        let totalOutputDuration = allHaveDurations
            ? runItems.reduce(0.0) { $0 + ($1.sourceDuration ?? 0) / speedValue }
            : 0
        let completedOutputDuration = allHaveDurations
            ? completedItems.reduce(0.0) { $0 + ($1.sourceDuration ?? 0) / speedValue }
            : 0
        let activeItem = activeVideoID.flatMap { id in runItems.first(where: { $0.id == id }) }
        let activeOutputDuration = allHaveDurations ? ((activeItem?.sourceDuration ?? 0) / speedValue) : 0
        let activeProgress = (activeItem?.state == "Converting…" || activeItem?.state == "Paused") ? (activeItem?.progress ?? 0) : 0

        if let overall = ConversionTiming.overallProgress(
            completedOutputDuration: completedOutputDuration,
            activeOutputDuration: activeOutputDuration,
            activeProgress: activeProgress,
            totalOutputDuration: totalOutputDuration,
            completedCount: runCompletedCount,
            totalCount: runTotalCount
        ) {
            batchProgress = overall
            batchRemaining = ConversionTiming.estimatedRemaining(elapsed: batchElapsed, progress: overall)
        } else {
            batchProgress = 0
            batchRemaining = nil
        }
    }

    func validateSettings() -> (mbps: Double, speed: Double)? {
        guard let mbps = Double(bitrate), mbps.isFinite, mbps > 0, mbps <= 10000 else {
            status = "Enter a valid bitrate in Mbps"
            return nil
        }
        if frameRate != "Original" {
            guard let fps = Double(frameRate), fps.isFinite, fps > 0, fps <= 240 else {
                status = "Frame rate must be between 0 and 240 fps"
                return nil
            }
        }
        if resolution != "Original" {
            let heightText = resolution.hasSuffix("p") ? String(resolution.dropLast()) : resolution
            guard let height = Int(heightText), height >= 16, height <= 8192 else {
                status = "Height must be between 16 and 8192 pixels"
                return nil
            }
        }
        guard let playback = Double(speed), playback.isFinite, playback >= 0.1, playback <= 100 else {
            status = "Playback speed must be between 0.1× and 100×"
            return nil
        }
        guard Self.validEncodingPresets.contains(encodingPreset) else {
            status = "Choose a valid FFmpeg encoding preset"
            return nil
        }
        return (mbps, playback)
    }

    @discardableResult
    func startConversion(presentAlerts: Bool = true) -> String? {
        guard !isConverting else { return "A conversion is already running." }
        guard !videos.isEmpty else { return "Queue is empty. Add videos before starting conversion." }
        guard hasConvertibleVideos else { return "Add original videos before starting conversion." }
        guard let ffmpeg = Self.findFFmpeg() else {
            status = "FFmpeg is missing or cannot run. Check with: ffmpeg -version"
            if presentAlerts { showError = true }
            return status
        }
        guard let validated = validateSettings() else {
            if presentAlerts { showError = true }
            return status
        }

        let available = videos.indices.filter { !videos[$0].isOriginalTrashed }
        let unfinished = available.filter { videos[$0].state != "Done" }
        let selected = unfinished.isEmpty ? available : unfinished
        runVideoIDs = selected.map { videos[$0].id }
        for index in selected {
            videos[index].state = "Ready"
            videos[index].progress = 0
            videos[index].outputURL = nil
            videos[index].conversionElapsed = nil
            videos[index].conversionRemaining = nil
        }

        processControl.reset()
        processControl.setActive(true)
        activeConversionSpeed = validated.speed
        activeVideoID = nil
        lastBatchSummary = nil
        isPaused = false
        isConverting = true
        batchClock.start()
        batchElapsed = 0
        batchRemaining = nil
        batchProgress = 0
        refreshProgressMetrics()

        tickerTask?.cancel()
        tickerTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.isConverting {
                if !self.isPaused { self.refreshProgressMetrics() }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }

        conversionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.tickerTask?.cancel()
                self.tickerTask = nil
                self.activeVideoID = nil
                self.isConverting = false
                self.isPaused = false
                self.processControl.setActive(false)
                self.conversionTask = nil
            }

            var next = 0
            while next < self.runVideoIDs.count {
                while self.processControl.isPaused && !self.processControl.isCancelled {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                if self.processControl.isCancelled { break }

                let itemID = self.runVideoIDs[next]
                next += 1
                guard let index = self.videos.firstIndex(where: { $0.id == itemID }) else { continue }
                self.activeVideoID = itemID

                if self.videos[index].sourceDuration == nil, let ffprobe = Self.findFFprobe() {
                    let url = self.videos[index].url
                    let meta = await Task.detached(priority: .utility) {
                        ConversionTiming.probeMetadata(for: url, ffprobe: ffprobe)
                    }.value
                    if let currentIndex = self.videos.firstIndex(where: { $0.id == itemID }) {
                        self.videos[currentIndex].sourceDuration = meta.duration
                    }
                }

                guard let currentIndex = self.videos.firstIndex(where: { $0.id == itemID }) else { continue }
                let sourceDuration = self.videos[currentIndex].sourceDuration
                let inputURL = self.videos[currentIndex].url
                self.videos[currentIndex].state = self.processControl.isPaused ? "Paused" : "Converting…"
                self.videos[currentIndex].progress = 0

                self.itemClock.start()
                if self.processControl.isPaused { self.itemClock.pause() }
                self.refreshProgressMetrics()

                do {
                    let output = try await self.convert(
                        inputURL,
                        ffmpeg: ffmpeg,
                        mbps: validated.mbps,
                        playbackSpeed: validated.speed,
                        sourceDuration: sourceDuration,
                        control: self.processControl
                    ) { [weak self] progress in
                        guard let self, self.activeVideoID == itemID,
                              let idx = self.videos.firstIndex(where: { $0.id == itemID }) else { return }
                        self.videos[idx].progress = progress
                        self.refreshProgressMetrics()
                    }
                    let finishedElapsed = self.itemClock.elapsed()
                    if let idx = self.videos.firstIndex(where: { $0.id == itemID }) {
                        self.videos[idx].outputURL = output
                        self.videos[idx].state = "Done"
                        self.videos[idx].progress = 1
                        self.videos[idx].conversionElapsed = finishedElapsed
                        self.videos[idx].conversionRemaining = nil
                    }
                } catch is CancellationError {
                    let cancelledElapsed = self.itemClock.elapsed()
                    if let idx = self.videos.firstIndex(where: { $0.id == itemID }) {
                        self.videos[idx].state = "Cancelled"
                        self.videos[idx].progress = 0
                        self.videos[idx].conversionElapsed = cancelledElapsed >= 0.5 ? cancelledElapsed : nil
                        self.videos[idx].conversionRemaining = nil
                    }
                    break
                } catch {
                    if let idx = self.videos.firstIndex(where: { $0.id == itemID }) {
                        self.videos[idx].state = "Error"
                        self.videos[idx].conversionRemaining = nil
                    }
                    self.status = error.localizedDescription
                    if presentAlerts { self.showError = true }
                }
                self.activeVideoID = nil
                self.refreshProgressMetrics()
            }

            let totalTime = self.batchClock.elapsed()
            if self.processControl.isCancelled {
                self.status = "Conversion cancelled"
                self.lastBatchSummary = "Cancelled · \(ConversionTiming.format(totalTime))"
            } else if self.runCompletedCount == self.runTotalCount {
                self.batchProgress = 1
                self.batchRemaining = nil
                self.status = "Done · output saved next to the source files"
                self.lastBatchSummary = "Last run · \(ConversionTiming.format(totalTime))"
            } else {
                self.lastBatchSummary = "Finished · \(ConversionTiming.format(totalTime))"
            }
        }
        return nil
    }

    func waitForConversion() async {
        await conversionTask?.value
    }

    private func convert(
        _ input: URL,
        ffmpeg: String,
        mbps: Double,
        playbackSpeed: Double,
        sourceDuration: Double?,
        control: ProcessControl,
        onProgress: @MainActor @escaping (Double) -> Void
    ) async throws -> URL {
        let codecTag = codec == "H.265" ? "h265" : "h264"
        let rateTag = frameRate == "Original" ? "source" : "\(frameRate)fps"
        let sizeTag = resolution == "Original" ? "source" : (resolution.hasSuffix("p") ? resolution : "\(resolution)p")
        let output = input.deletingLastPathComponent().appendingPathComponent("\(input.deletingPathExtension().lastPathComponent)_\(codecTag)_\(bitrate)Mbps_\(rateTag)_\(sizeTag)_\(speed)x_\(encodingPreset).mp4")
        // Encode beside the source, but never let FFmpeg overwrite an earlier conversion.
        let temporary = output.deletingLastPathComponent().appendingPathComponent(".reelconverter-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: temporary) }
        var args = ["-n"] + resourceMode.decoderThreadArguments() + ["-i", input.path, "-c:v", codec == "H.265" ? "libx265" : "libx264"] + resourceMode.encoderThreadArguments(codec: codec) + ["-preset", encodingPreset, "-b:v", "\(Int(mbps * 1000))k", "-maxrate", "\(Int(mbps * 1250))k", "-bufsize", "\(Int(mbps * 2000))k"]
        if codec == "H.265" { args += ["-tag:v", "hvc1"] }
        if frameRate != "Original" { args += ["-r", frameRate] }
        var filters: [String] = []
        if resolution != "Original" {
            let height = resolution.hasSuffix("p") ? String(resolution.dropLast()) : resolution
            filters.append("scale=-2:\(height)")
        }
        if speed != "1" { filters.append("setpts=PTS/\(speed)") }
        if !filters.isEmpty { args += ["-vf", filters.joined(separator: ",")] }
        if keepAudio { args += ["-filter:a", audioTempoFilter(playbackSpeed), "-c:a", "aac", "-b:a", "192k"] } else { args += ["-an"] }
        args += ["-movflags", "+faststart", "-progress", "pipe:1", "-nostats", temporary.path]
        let launch = resourceMode.wrappedLaunch(executablePath: ffmpeg, arguments: args)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process(); process.executableURL = launch.executableURL; process.arguments = launch.arguments
            let pipe = Pipe(); process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
            do {
                try control.run(process, temporaryURL: temporary)
                DispatchQueue.global(qos: .userInitiated).async {
                    let handle = pipe.fileHandleForReading
                    var lineBuffer = ""
                    while true {
                        guard let data = try? handle.read(upToCount: 4096), !data.isEmpty else { break }
                        lineBuffer += String(decoding: data, as: UTF8.self)
                        if let lastNewline = lineBuffer.lastIndex(of: "\n") {
                            let completed = lineBuffer[..<lastNewline]
                            lineBuffer = String(lineBuffer[lineBuffer.index(after: lastNewline)...])
                            if let micros = completed.split(separator: "\n").compactMap({ ConversionTiming.parseOutTimeMicros(from: $0) }).last {
                                let progress = ConversionTiming.itemProgress(outTimeMicros: micros, sourceDuration: sourceDuration, speed: playbackSpeed)
                                Task { @MainActor in onProgress(progress) }
                            }
                        }
                    }
                    process.waitUntilExit()
                    control.detach(process)
                    DispatchQueue.main.async {
                        if control.isCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else if process.terminationStatus == 0 {
                            continuation.resume()
                        } else {
                            continuation.resume(throwing: ConversionError.message("FFmpeg could not process \(input.lastPathComponent)"))
                        }
                    }
                }
            } catch {
                control.detach(process)
                continuation.resume(throwing: error)
            }
        }
        return try OutputFile.publish(temporary: temporary, output: output)
    }

    private func audioTempoFilter(_ speed: Double) -> String {
        var remaining = speed; var stages: [String] = []
        while remaining > 2 { stages.append("atempo=2"); remaining /= 2 }
        while remaining < 0.5 { stages.append("atempo=0.5"); remaining /= 0.5 }
        stages.append("atempo=\(remaining)"); return stages.joined(separator: ",")
    }

    func formattedSize(_ url: URL) -> String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    // MARK: - Agent / IPC Control API

    func setResourceMode(_ mode: ResourceMode) {
        resourceMode = mode
        if isConverting {
            processControl.applyResourceMode(mode)
        }
    }

    func statusDictionary() -> [String: Any] {
        [
            "version": appVersion,
            "isConverting": isConverting,
            "isPaused": isPaused,
            "status": status,
            "dependenciesAvailable": dependenciesAvailable,
            "settings": [
                "codec": codec,
                "bitrate": bitrate,
                "frameRate": frameRate,
                "resolution": resolution,
                "speed": speed,
                "encodingPreset": encodingPreset,
                "keepAudio": keepAudio,
                "resourceMode": resourceMode.rawValue
            ],
            "batch": [
                "completedCount": runCompletedCount,
                "totalCount": runTotalCount,
                "progress": batchProgress,
                "elapsedSeconds": batchElapsed,
                "remainingSeconds": batchRemaining as Any,
                "lastBatchSummary": lastBatchSummary as Any
            ],
            "videos": videos.map { item in
                [
                    "id": item.id.uuidString,
                    "path": item.url.path,
                    "fileName": item.url.lastPathComponent,
                    "state": item.state,
                    "originalTrashed": item.isOriginalTrashed,
                    "waitingForNextRun": isWaitingForNextRun(item),
                    "progress": item.progress,
                    "outputPath": item.outputURL?.path as Any,
                    "sourceDurationSeconds": item.sourceDuration as Any,
                    "elapsedSeconds": item.conversionElapsed as Any,
                    "remainingSeconds": item.conversionRemaining as Any
                ]
            }
        ]
    }

    func handleCommand(_ method: String, params: [String: Any]) async -> (ok: Bool, result: [String: Any]?, error: String?) {
        switch method {
        case "get_status":
            return (true, statusDictionary(), nil)

        case "update_settings":
            if let error = applySettings(params) {
                return (false, nil, error)
            }
            return (true, statusDictionary(), nil)

        case "manage_queue":
            if let error = applyQueueAction(params) {
                return (false, nil, error)
            }
            return (true, statusDictionary(), nil)

        case "start_conversion":
            if let paths = params["paths"] as? [String], !paths.isEmpty {
                if let error = addPathsFromAgent(paths) {
                    return (false, nil, error)
                }
            }
            if let error = startConversion(presentAlerts: false) {
                return (false, nil, error)
            }
            if (params["wait"] as? Bool) == true {
                await waitForConversion()
            }
            return (true, statusDictionary(), nil)

        case "control_conversion":
            guard let action = (params["action"] as? String)?.lowercased() else {
                return (false, nil, "Missing required parameter 'action' (pause, resume, or cancel).")
            }
            switch action {
            case "pause":
                guard pauseConversion() else {
                    return (false, nil, isConverting ? "Conversion is already paused." : "No active conversion to pause.")
                }
            case "resume":
                guard resumeConversion() else {
                    return (false, nil, isConverting ? "Conversion is not paused." : "No active conversion to resume.")
                }
            case "cancel":
                guard cancelConversion() else {
                    return (false, nil, "No active conversion to cancel.")
                }
                await waitForConversion()
            default:
                return (false, nil, "Unsupported action '\(action)'. Use pause, resume, or cancel.")
            }
            return (true, statusDictionary(), nil)

        default:
            return (false, nil, "Unknown command '\(method)'.")
        }
    }

    private func applySettings(_ params: [String: Any]) -> String? {
        let backup = (codec, bitrate, customBitrate, frameRate, customFrameRate, resolution, customResolution, speed, customSpeed, encodingPreset, keepAudio, resourceMode)

        if let rawCodec = params["codec"] as? String {
            switch rawCodec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "h.264", "h264", "264": codec = "H.264"
            case "h.265", "h265", "265", "hevc": codec = "H.265"
            default:
                restoreSettings(backup)
                return "Unsupported codec '\(rawCodec)'. Use H.264 or H.265."
            }
        }
        if let rawBitrate = stringParam(params["bitrate"]) {
            let trimmed = rawBitrate.trimmingCharacters(in: .whitespacesAndNewlines)
            bitrate = trimmed
            customBitrate = Self.bitrates.contains(trimmed) ? "" : trimmed
        }
        if let rawRate = stringParam(params["frameRate"]) {
            let trimmed = rawRate.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased() == "original" || trimmed.lowercased() == "source" {
                frameRate = "Original"
                customFrameRate = ""
            } else {
                frameRate = trimmed
                customFrameRate = Self.rates.contains(trimmed) ? "" : trimmed
            }
        }
        if let rawRes = stringParam(params["resolution"]) {
            let trimmed = rawRes.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased() == "original" || trimmed.lowercased() == "source" {
                resolution = "Original"
                customResolution = ""
            } else {
                let withSuffix = trimmed.hasSuffix("p") ? trimmed : "\(trimmed)p"
                if Self.resolutions.contains(withSuffix) {
                    resolution = withSuffix
                    customResolution = ""
                } else {
                    let digits = trimmed.hasSuffix("p") ? String(trimmed.dropLast()) : trimmed
                    resolution = digits
                    customResolution = digits
                }
            }
        }
        if let rawSpeed = stringParam(params["speed"]) {
            let trimmed = rawSpeed.trimmingCharacters(in: .whitespacesAndNewlines)
            speed = trimmed
            customSpeed = Self.speeds.contains(trimmed) ? "" : trimmed
        }
        if let rawPreset = params["encodingPreset"] as? String {
            encodingPreset = rawPreset.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        if let audio = params["keepAudio"] as? Bool {
            keepAudio = audio
        }
        if let rawResourceMode = params["resourceMode"] as? String {
            let normalized = rawResourceMode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let parsedMode = ResourceMode(rawValue: normalized) else {
                restoreSettings(backup)
                return "Unsupported resourceMode '\(rawResourceMode)'. Use full, balanced, or quiet."
            }
            resourceMode = parsedMode
        }

        if validateSettings() == nil {
            let message = status
            restoreSettings(backup)
            return message
        }
        if isConverting {
            processControl.applyResourceMode(resourceMode)
        }
        return nil
    }

    private func restoreSettings(_ backup: (String, String, String, String, String, String, String, String, String, String, Bool, ResourceMode)) {
        (codec, bitrate, customBitrate, frameRate, customFrameRate, resolution, customResolution, speed, customSpeed, encodingPreset, keepAudio, resourceMode) = backup
    }

    private func stringParam(_ value: Any?) -> String? {
        if let str = value as? String { return str }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
            return num.stringValue
        }
        return nil
    }

    private func applyQueueAction(_ params: [String: Any]) -> String? {
        guard let action = (params["action"] as? String)?.lowercased() else {
            return "Missing required parameter 'action' (add, remove, replace, or clear)."
        }
        switch action {
        case "clear":
            guard !isConverting else { return "Cannot clear queue while conversion is running." }
            clearQueue()
            return nil
        case "add":
            guard let paths = params["paths"] as? [String], !paths.isEmpty else {
                return "Parameter 'paths' must be a non-empty array of file paths."
            }
            return addPathsFromAgent(paths)
        case "replace":
            guard !isConverting else { return "Cannot replace queue while conversion is running." }
            guard let paths = params["paths"] as? [String] else {
                return "Parameter 'paths' must be an array of file paths."
            }
            clearQueue()
            if paths.isEmpty { return nil }
            return addPathsFromAgent(paths)
        case "remove":
            guard !isConverting else { return "Cannot remove items while conversion is running." }
            guard let paths = params["paths"] as? [String], !paths.isEmpty else {
                return "Parameter 'paths' must be a non-empty array of file paths."
            }
            let targets = Set(paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL })
            videos.removeAll { targets.contains($0.url.standardizedFileURL) }
            if videos.isEmpty {
                sourceHeight = "—"
                sourceFrameRate = "—"
                lastBatchSummary = nil
                status = "Add videos to get started"
            }
            return nil
        default:
            return "Unsupported action '\(action)'. Use add, remove, replace, or clear."
        }
    }

    private func addPathsFromAgent(_ paths: [String]) -> String? {
        var urls: [URL] = []
        for raw in paths {
            let expanded = (raw as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), !isDir.boolValue else {
                return "File not found or is a directory: \(raw)"
            }
            urls.append(URL(fileURLWithPath: expanded))
        }
        addFiles(urls)
        return nil
    }

    nonisolated static func findHomebrew() -> String? {
        executablePaths(named: "brew").first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    nonisolated static func findFFmpeg() -> String? {
        executablePaths(named: "ffmpeg").first(where: runsSuccessfully)
    }
    nonisolated static func findFFprobe() -> String? {
        executablePaths(named: "ffprobe").first(where: runsSuccessfully)
    }
    nonisolated private static func runsSuccessfully(_ path: String) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: path) else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["-version"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
            guard finished.wait(timeout: .now() + 3) == .success else {
                if process.isRunning { process.terminate() }
                return false
            }
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
    nonisolated private static func executablePaths(named name: String) -> [String] {
        let standard = ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", "/usr/bin/\(name)"]
        let fromPath = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map { String($0) + "/\(name)" }
        return standard + fromPath
    }
}
