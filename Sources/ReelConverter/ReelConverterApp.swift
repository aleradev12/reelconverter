import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
enum ReelConverterEntry {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--mcp") {
            ReelConverterMCPServer.run()
            return
        }
        if args.contains("--cli") {
            Darwin.exit(ReelConverterCLI.run(args: args))
        }
        ReelConverterApp.main()
    }
}

struct ReelConverterApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var appDelegate
    @StateObject private var store = ConverterStore()

    var body: some Scene {
        Window("ReelConverter", id: "main") {
            ConverterView(store: store, enableControlServer: true)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 750, height: 595)
    }
}

@MainActor
final class AppExitGuard {
    static let shared = AppExitGuard()
    var isConverting: () -> Bool = { false }
    var cancelAll: () -> Void = {}

    func confirmExit(actionLabel: String) -> Bool {
        guard isConverting() else { return true }
        let alert = NSAlert()
        alert.messageText = "Conversion in progress"
        alert.informativeText = "Closing ReelConverter will cancel the active conversion and remove incomplete output files."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel Conversion & \(actionLabel)")
        alert.addButton(withTitle: "Keep Converting")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        cancelAll()
        return true
    }
}

@MainActor
final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        AppExitGuard.shared.confirmExit(actionLabel: "Quit") ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppExitGuard.shared.cancelAll()
    }
}

struct ConverterView: View {
    @StateObject private var store: ConverterStore
    private let enableControlServer: Bool
    @AppStorage("reelconverter.theme") private var themePreference = "system"
    @StateObject private var systemAppearance = SystemAppearance()
    @State private var isHovering = false
    @State private var isDropHover = false
    @State private var isDeveloperHover = false
    @State private var isConvertHover = false
    @State private var isPauseHover = false
    @State private var isCancelHover = false
    @State private var uiScale: CGFloat = 1

    @MainActor
    init(store: ConverterStore? = nil, enableControlServer: Bool = false) {
        _store = StateObject(wrappedValue: store ?? ConverterStore())
        self.enableControlServer = enableControlServer
    }

    private func scaled(_ value: CGFloat) -> CGFloat { value * uiScale }

    var body: some View {
        GeometryReader { proxy in
            let scale = min(proxy.size.width / 820, proxy.size.height / 650)
            VStack(spacing: 0) {
                header
                settingsPanel.padding(.horizontal, scaled(24)).padding(.top, scaled(8))
                queuePanel.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, scaled(24)).padding(.top, scaled(10))
                footer.frame(height: scaled(66))
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
            .background {
                pageBackground
                    .contentShape(Rectangle())
                    .onTapGesture { NSApp.keyWindow?.makeFirstResponder(nil) }
            }
            .onAppear { uiScale = scale }
            .onChange(of: proxy.size) { size in
                uiScale = min(size.width / 820, size.height / 650)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(primaryText)
        .environment(\.colorScheme, resolvedScheme)
        .preferredColorScheme(resolvedScheme)
        .background(WindowAspectRatio())
        .onDrop(of: [UTType.fileURL], isTargeted: $isHovering, perform: receiveDrop)
        .onAppear {
            NSApp.keyWindow?.makeFirstResponder(nil)
            store.registerExitGuard()
            if enableControlServer {
                store.startControlServer()
            }
            let arguments = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("--") }
            store.addFiles(arguments.map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) })
        }
        .onOpenURL { store.addFiles([$0]) }
        .task { store.checkDependencies() }
        .sheet(isPresented: $store.showDependencySheet) { dependencySheet }
        .alert("Cannot convert", isPresented: $store.showError) { Button("OK", role: .cancel) {} } message: { Text(store.status) }
    }

    private var resolvedScheme: ColorScheme {
        systemAppearance.resolvedScheme(preference: themePreference)
    }
    private var isDark: Bool { resolvedScheme == .dark }
    private var versionLabel: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            .map { "v\($0)" } ?? "Development"
    }
    private var versionDetails: String {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "local"
        return "ReelConverter \(versionLabel) · build \(build)"
    }
    private func ink(_ opacity: Double) -> Color { isDark ? Color.white.opacity(opacity) : Color.black.opacity(opacity) }
    private var pageBackground: Color { isDark ? Color(red: 0.075, green: 0.082, blue: 0.095) : Color(red: 0.94, green: 0.95, blue: 0.97) }
    private var primaryText: Color { isDark ? Color.white.opacity(0.92) : Color(red: 0.12, green: 0.14, blue: 0.17) }
    private var secondaryText: Color { isDark ? Color.white.opacity(0.62) : Color(red: 0.28, green: 0.31, blue: 0.36) }
    private var tertiaryText: Color { isDark ? Color.white.opacity(0.43) : Color(red: 0.40, green: 0.43, blue: 0.48) }
    private var faintSurface: Color { isDark ? Color.white.opacity(0.025) : Color.black.opacity(0.035) }
    private var buttonSurface: Color { isDark ? Color.white.opacity(0.055) : Color.black.opacity(0.055) }
    private var selectedSurface: Color { isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.11) }
    private var borderColor: Color { isDark ? Color.white.opacity(0.15) : Color.black.opacity(0.14) }

    private func appearanceButton(_ symbol: String, value: String, help: String) -> some View {
        Button {
            NSApp.keyWindow?.makeFirstResponder(nil)
            themePreference = value
        } label: {
            Image(systemName: symbol)
                .font(.system(size: scaled(11), weight: .medium))
                .frame(width: scaled(26), height: scaled(26))
                .contentShape(RoundedRectangle(cornerRadius: scaled(5)))
                .background(themePreference == value ? selectedSurface : buttonSurface)
                .clipShape(RoundedRectangle(cornerRadius: scaled(5)))
        }
        .buttonStyle(.plain)
        .modifier(SettingHover())
        .help(help)
        .accessibilityLabel(help)
        .accessibilityValue(themePreference == value ? "Selected" : "")
    }

    private var header: some View {
        HStack(spacing: scaled(10)) {
            Image(systemName: "film.fill").font(.system(size: scaled(16))).foregroundStyle(Color(red: 0.95, green: 0.49, blue: 0.35))
            Text("REELCONVERTER").font(.system(size: scaled(13), weight: .bold, design: .rounded)).tracking(1.4)
            Text(versionLabel)
                .font(.system(size: scaled(10), weight: .medium)).monospacedDigit()
                .foregroundStyle(secondaryText)
                .help(versionDetails)
                .accessibilityLabel(versionDetails)
            Spacer(minLength: 8)
            Text("DEVELOPER ·").font(.system(size: scaled(9), weight: .medium)).tracking(0.5).foregroundStyle(tertiaryText)
            Link("ALERADEV12", destination: URL(string: "https://github.com/aleradev12")!)
                .font(.system(size: scaled(9), weight: .medium)).tracking(0.5)
                .foregroundStyle(isDeveloperHover ? Color(red: 0.95, green: 0.49, blue: 0.35) : secondaryText)
                .onHover { isDeveloperHover = $0 }
                .help("Open GitHub profile")
            HStack(spacing: scaled(3)) {
                appearanceButton("circle.lefthalf.filled", value: "system", help: "System appearance")
                appearanceButton("sun.max.fill", value: "light", help: "Light appearance")
                appearanceButton("moon.fill", value: "dark", help: "Dark appearance")
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Appearance")
        }
        .padding(.horizontal, scaled(24)).frame(height: scaled(42))
        .background(faintSurface).overlay(alignment: .bottom) { Rectangle().fill(borderColor.opacity(0.45)).frame(height: scaled(1)) }
    }

    private var settingsPanel: some View {
        VStack(alignment: .leading, spacing: scaled(6)) {
            HStack(alignment: .top, spacing: scaled(12)) {
                settingGroup("Video codec", icon: "film", values: ConverterStore.codecs, selection: $store.codec, columns: 2, buttonWidth: 48, buttonHeight: 56)
                    .frame(width: scaled(120))
                bitrateGroup.frame(width: scaled(310))
                settingGroup("Frame rate", icon: "speedometer", values: ConverterStore.rates, selection: $store.frameRate, custom: $store.customFrameRate, columns: 4, buttonWidth: 48) { value in
                    value == "Original" ? (store.videos.count == 1 ? store.sourceFrameRate.replacingOccurrences(of: " fps", with: "") : "Source") : value
                }.frame(width: scaled(225))
                audioGroup
            }
            HStack(alignment: .top, spacing: scaled(12)) {
                settingGroup("Height · px", icon: "rectangle.expand.vertical", values: ConverterStore.resolutions, selection: $store.resolution, custom: $store.customResolution, columns: 4, buttonWidth: 58) {
                    $0 == "Original" ? sourceLabel(store.sourceHeight).replacingOccurrences(of: "p", with: "") : String($0.dropLast())
                }
                    .frame(width: scaled(275))
                settingGroup("Playback speed · ×", icon: "clock.arrow.circlepath", values: ConverterStore.speeds, selection: $store.speed, custom: $store.customSpeed, columns: 3, buttonWidth: 48)
                    .frame(width: scaled(190))
                settingGroup("Encoding preset", icon: "gauge.high", values: ConverterStore.encodingPresets, selection: $store.encodingPreset, columns: 3, buttonWidth: 72) { value in
                    value == "ultrafast" ? "Ultra fast" : value == "veryslow" ? "Very slow" : value.capitalized
                }
            }
            resourceGroup
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var resourceGroup: some View {
        HStack(spacing: scaled(6)) {
            ForEach(ResourceMode.allCases, id: \.self) { mode in
                Button {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    store.setResourceMode(mode)
                } label: {
                    HStack(spacing: scaled(5)) {
                        Text(mode.title)
                            .font(.system(size: scaled(13), weight: .semibold))
                        Text("· \(mode.subtitle)")
                            .font(.system(size: scaled(11), weight: .regular))
                            .foregroundStyle(secondaryText)
                    }
                    .lineLimit(1).minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity).frame(height: scaled(26))
                    .contentShape(Rectangle())
                    .background(store.resourceMode == mode ? selectedSurface : buttonSurface)
                    .clipShape(RoundedRectangle(cornerRadius: scaled(5)))
                }
                .buttonStyle(.plain)
                .modifier(SettingHover())
                .help(mode.helpText)
                .accessibilityLabel("Machine resources: \(mode.title)")
                .accessibilityValue(store.resourceMode == mode ? "Selected" : "")
            }
        }
        .configFrame("Machine resources", icon: "cpu", height: 52, scale: uiScale)
    }

    private var audioGroup: some View {
        Button { NSApp.keyWindow?.makeFirstResponder(nil); store.keepAudio.toggle() } label: {
            HStack(spacing: scaled(5)) {
                Image(systemName: store.keepAudio ? "checkmark.circle.fill" : "circle")
                Text(store.keepAudio ? "On" : "Off")
            }
            .font(.system(size: scaled(12), weight: .medium))
            .frame(maxWidth: .infinity).frame(height: scaled(56))
            .background(store.keepAudio ? selectedSurface : buttonSurface)
            .clipShape(RoundedRectangle(cornerRadius: scaled(5)))
        }
        .buttonStyle(.plain).modifier(SettingHover())
        .accessibilityLabel("Keep audio").accessibilityValue(store.keepAudio ? "On" : "Off")
        .help("Keep audio in the converted video")
        .configFrame("Audio", icon: "speaker.wave.2", height: 82, scale: uiScale)
    }

    private func sourceLabel(_ value: String) -> String { store.videos.count == 1 ? value : "Source" }

    private func settingGroup(_ name: String, icon: String, values: [String], selection: Binding<String>, custom: Binding<String>? = nil, columns: Int, buttonWidth: CGFloat, buttonHeight: CGFloat = 26, title: @escaping (String) -> String = { $0 }) -> some View {
        FlowButtons(scale: uiScale, columns: columns, hasCustom: custom != nil) {
            ForEach(values, id: \.self) { value in
                Button { NSApp.keyWindow?.makeFirstResponder(nil); selection.wrappedValue = value } label: {
                    Text(title(value)).font(.system(size: scaled(14.4), weight: .medium))
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .frame(minWidth: scaled(buttonWidth), maxWidth: .infinity).frame(height: scaled(buttonHeight))
                        .background(selection.wrappedValue == value ? selectedSurface : buttonSurface)
                        .clipShape(RoundedRectangle(cornerRadius: scaled(5)))
                }.buttonStyle(.plain).modifier(SettingHover()).help("\(name): \(value)")
            }
            if let custom {
                StableInput(text: custom, scale: uiScale) {
                    if !custom.wrappedValue.isEmpty { selection.wrappedValue = custom.wrappedValue }
                }
                .frame(minWidth: scaled(74), maxWidth: .infinity).frame(height: scaled(26))
                .padding(.horizontal, scaled(6)).background(buttonSurface)
                .clipShape(RoundedRectangle(cornerRadius: scaled(5)))
                .onChange(of: custom.wrappedValue) { value in if !value.isEmpty { selection.wrappedValue = value } }
                .help("Custom \(name.lowercased()) value")
            }
        }
        .configFrame(name, icon: icon, height: 82, scale: uiScale)
    }

    private var bitrateGroup: some View {
        FlowButtons(scale: uiScale, columns: 6, hasCustom: true, spacing: 3) {
            ForEach(ConverterStore.bitrates, id: \.self) { value in
                Button { NSApp.keyWindow?.makeFirstResponder(nil); store.bitrate = value } label: {
                    Text(value).font(.system(size: scaled(14.4), weight: .medium))
                        .minimumScaleFactor(0.85).lineLimit(1)
                        .frame(minWidth: scaled(42), maxWidth: .infinity).frame(height: scaled(26))
                        .background(store.bitrate == value ? selectedSurface : buttonSurface)
                        .clipShape(RoundedRectangle(cornerRadius: scaled(5)))
                }.buttonStyle(.plain).modifier(SettingHover())
            }
            StableInput(text: $store.customBitrate, scale: uiScale) {
                if !store.customBitrate.isEmpty { store.bitrate = store.customBitrate }
            }
            .frame(minWidth: scaled(74), maxWidth: .infinity).frame(height: scaled(26))
            .padding(.horizontal, scaled(6)).background(buttonSurface)
            .clipShape(RoundedRectangle(cornerRadius: scaled(5)))
            .onChange(of: store.customBitrate) { value in if !value.isEmpty { store.bitrate = value } }
            .help("Custom bitrate in Mbps")
        }
        .configFrame("Bitrate · Mbps", icon: "waveform.path", height: 82, scale: uiScale)
    }

    private var queuePanel: some View {
        VStack(alignment: .leading, spacing: scaled(10)) {
            HStack {
                Text("Files").font(.system(size: scaled(20), weight: .semibold))
                Text("\(store.videos.count)").font(.system(size: scaled(12))).foregroundStyle(ink(0.4))
                Spacer()
                Button { store.clearQueue() } label: {
                    Text("Clear queue")
                        .font(.system(size: scaled(11))).foregroundStyle(ink(0.6))
                        .padding(scaled(6))
                        .contentShape(RoundedRectangle(cornerRadius: scaled(6)))
                }
                .buttonStyle(.plain)
                .modifier(SettingHover())
                .disabled(store.videos.isEmpty || store.isConverting)
                Button { pickFiles() } label: {
                    Image(systemName: "plus").font(.system(size: scaled(12), weight: .semibold))
                        .frame(width: scaled(30), height: scaled(30))
                        .contentShape(RoundedRectangle(cornerRadius: scaled(6)))
                        .background(ink(0.07))
                        .clipShape(RoundedRectangle(cornerRadius: scaled(6)))
                }.buttonStyle(.plain).modifier(SettingHover()).help("Add videos")
            }
            if store.videos.isEmpty { dropZone.frame(maxHeight: .infinity) }
            else {
                ScrollView { fileList.padding(.bottom, scaled(8)) }
                    .scrollIndicators(.hidden)
                    .frame(maxHeight: .infinity)
                    .overlay(alignment: .bottom) { LinearGradient(colors: [Color.clear, pageBackground.opacity(0.92)], startPoint: .top, endPoint: .bottom).frame(height: scaled(16)).allowsHitTesting(false) }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var dropZone: some View {
        Button(action: pickFiles) {
            VStack(spacing: scaled(12)) {
                Image(systemName: "arrow.down.to.line.compact").font(.system(size: scaled(22), weight: .light)).foregroundStyle(Color(red: 0.95, green: 0.49, blue: 0.35))
                Text("Drop videos anywhere in this window").font(.system(size: scaled(16), weight: .medium))
                Text("or click to choose files  ·  MP4, MOV, MKV, AVI, M4V").font(.system(size: scaled(12))).foregroundStyle(ink(0.48))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle()).background(isHovering || isDropHover ? ink(0.07) : faintSurface)
            .clipShape(RoundedRectangle(cornerRadius: scaled(10))).overlay(RoundedRectangle(cornerRadius: scaled(10)).strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 5])).foregroundStyle(isHovering || isDropHover ? Color.orange : borderColor))
        }.buttonStyle(.plain).frame(maxWidth: .infinity, maxHeight: .infinity).onHover { isDropHover = $0 }
    }

    private var fileList: some View {
        VStack(spacing: scaled(0)) {
            ForEach(Array(store.videos.enumerated()), id: \.element.id) { index, item in
                HStack(spacing: scaled(12)) {
                    Image(systemName: "play.rectangle").font(.system(size: scaled(18))).foregroundStyle(Color(red: 0.95, green: 0.49, blue: 0.35))
                    VStack(alignment: .leading, spacing: scaled(5)) {
                        HStack(spacing: scaled(6)) {
                            Text(item.url.lastPathComponent).font(.system(size: scaled(13), weight: .medium)).lineLimit(1).truncationMode(.middle)
                            if !item.isOriginalTrashed {
                                fileActionButton("folder", title: "Reveal original in Finder") { revealInFinder(item.url) }
                                if item.state == "Done", !store.isConverting {
                                    fileActionButton("trash", title: "Move original to Trash") {
                                        confirmTrash(item.url, for: item.id, kind: "original video")
                                    }
                                }
                            }
                        }
                        Text(originalMetadataLine(for: item))
                            .font(.system(size: scaled(11))).monospacedDigit().foregroundStyle(secondaryText)
                        if let output = item.outputURL {
                            HStack(spacing: scaled(6)) {
                                Text(output.lastPathComponent).font(.system(size: scaled(12), weight: .medium)).lineLimit(1).truncationMode(.middle)
                                fileActionButton("folder.badge.plus", title: "Reveal converted video in Finder") { revealInFinder(output) }
                                if !store.isConverting {
                                    fileActionButton("trash", title: "Move converted video to Trash") {
                                        confirmTrash(output, for: item.id, kind: "converted video")
                                    }
                                }
                            }
                            Text(convertedMetadataLine(for: item, output: output))
                                .font(.system(size: scaled(11))).monospacedDigit().foregroundStyle(secondaryText)
                        } else if item.state == "Converting…" || item.state == "Paused" {
                            ProgressView(value: item.progress).tint(Color(red: 0.95, green: 0.49, blue: 0.35)).frame(maxWidth: scaled(220))
                            Text(activeItemTimingLine(for: item))
                                .font(.system(size: scaled(11))).monospacedDigit().foregroundStyle(secondaryText)
                        } else if store.isWaitingForNextRun(item) {
                            HStack(spacing: scaled(8)) {
                                Text("For next run").foregroundStyle(secondaryText)
                                Button { store.enqueueForCurrentRun(item.id) } label: {
                                    Label("Add to current run", systemImage: "plus")
                                }
                                .disabled(store.processControl.isCancelled)
                            }
                            .font(.system(size: scaled(11)))
                        } else {
                            Text(inactiveItemStatusLine(for: item))
                                .font(.system(size: scaled(11))).monospacedDigit().foregroundStyle(secondaryText)
                        }
                    }
                    Spacer(minLength: 8)
                    if !store.isConverting {
                        Button { store.removeVideo(at: index) } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: scaled(10)))
                                .padding(scaled(8))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).foregroundStyle(ink(0.4))
                            .help("Remove from list").accessibilityLabel("Remove from list")
                    }
                }.padding(.horizontal, scaled(14)).padding(.vertical, scaled(12))
                if index != store.videos.count - 1 { Divider().overlay(ink(0.07)) }
            }
        }.background(faintSurface).clipShape(RoundedRectangle(cornerRadius: scaled(9)))
    }

    private func fileActionButton(_ icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: scaled(13)))
                .frame(width: scaled(28), height: scaled(28))
                .contentShape(RoundedRectangle(cornerRadius: scaled(6)))
        }
        .buttonStyle(.plain).modifier(FolderHover()).help(title).accessibilityLabel(title)
    }

    private func originalMetadataLine(for item: VideoItem) -> String {
        if item.isOriginalTrashed { return "Original in Trash" }
        if let duration = item.sourceDuration, duration > 0 {
            return "Original · \(store.formattedSize(item.url)) · \(ConversionTiming.format(duration))"
        }
        return "Original · \(store.formattedSize(item.url))"
    }

    private func convertedMetadataLine(for item: VideoItem, output: URL) -> String {
        if let elapsed = item.conversionElapsed {
            return "Converted · \(store.formattedSize(output)) · Took \(ConversionTiming.format(elapsed))"
        }
        return "Converted · \(store.formattedSize(output))"
    }

    private func activeItemTimingLine(for item: VideoItem) -> String {
        let prefix = item.state == "Paused" ? "Paused · " : ""
        let elapsedText = "Elapsed \(ConversionTiming.format(item.conversionElapsed ?? 0))"
        let remainingText = item.conversionRemaining.map { "~\(ConversionTiming.format($0))" } ?? "—"
        return "\(prefix)\(elapsedText) · Left \(remainingText)"
    }

    private func inactiveItemStatusLine(for item: VideoItem) -> String {
        if item.state == "Done" { return "Converted video in Trash" }
        if store.isConverting, item.state == "Ready", !item.isOriginalTrashed { return "Queued" }
        if item.state == "Cancelled", let elapsed = item.conversionElapsed {
            return "Cancelled · \(ConversionTiming.format(elapsed))"
        }
        return item.state
    }

    private var footer: some View {
        Group {
            if store.isConverting {
                HStack(spacing: scaled(14)) {
                    VStack(alignment: .leading, spacing: scaled(5)) {
                        HStack(spacing: scaled(8)) {
                            Text("\(store.isPaused ? "Paused" : "Converting") · \(min(store.runCompletedCount + 1, max(1, store.runTotalCount))) of \(max(1, store.runTotalCount))")
                                .font(.system(size: scaled(12), weight: .semibold))
                            Text("Elapsed \(ConversionTiming.format(store.batchElapsed))")
                                .font(.system(size: scaled(11))).monospacedDigit().foregroundStyle(secondaryText)
                            Text("· Left \(store.batchRemaining.map { "~\(ConversionTiming.format($0))" } ?? "—")")
                                .font(.system(size: scaled(11))).monospacedDigit().foregroundStyle(secondaryText)
                        }
                        ProgressView(value: store.batchProgress)
                            .tint(Color(red: 0.95, green: 0.49, blue: 0.35))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: scaled(8)) {
                        Button { store.togglePause() } label: {
                            Label(store.isPaused ? "Resume" : "Pause", systemImage: store.isPaused ? "play.fill" : "pause.fill")
                                .font(.system(size: scaled(13), weight: .semibold))
                                .padding(.horizontal, scaled(16)).frame(height: scaled(40))
                                .background(store.isPaused ? pauseResumeButtonColor : footerSecondaryButtonColor(hover: isPauseHover))
                                .clipShape(RoundedRectangle(cornerRadius: scaled(8)))
                        }
                        .buttonStyle(.plain)
                        .onHover { isPauseHover = $0 }
                        .help(store.isPaused ? "Resume conversion" : "Pause conversion")

                        Button { store.cancelConversion() } label: {
                            Label("Cancel", systemImage: "xmark")
                                .font(.system(size: scaled(13), weight: .semibold))
                                .padding(.horizontal, scaled(16)).frame(height: scaled(40))
                                .background(footerSecondaryButtonColor(hover: isCancelHover))
                                .clipShape(RoundedRectangle(cornerRadius: scaled(8)))
                        }
                        .buttonStyle(.plain)
                        .onHover { isCancelHover = $0 }
                        .help("Cancel conversion")
                    }
                }
            } else {
                ZStack {
                    if let summary = store.lastBatchSummary {
                        HStack {
                            Text(summary)
                                .font(.system(size: scaled(11), weight: .medium)).monospacedDigit()
                                .foregroundStyle(secondaryText)
                                .lineLimit(1)
                            Spacer()
                        }
                    }
                    Button { store.startConversion() } label: {
                        Text("Convert").font(.system(size: scaled(14), weight: .semibold))
                            .padding(.horizontal, scaled(25)).frame(height: scaled(48))
                            .contentShape(RoundedRectangle(cornerRadius: scaled(9)))
                            .background(convertButtonColor)
                            .clipShape(RoundedRectangle(cornerRadius: scaled(9)))
                            .shadow(color: isConvertHover && store.hasConvertibleVideos ? Color(red: 0.95, green: 0.36, blue: 0.25).opacity(0.34) : .clear, radius: scaled(8), y: scaled(2))
                    }.buttonStyle(.plain)
                        .onHover { isConvertHover = $0 }
                        .help(store.hasConvertibleVideos ? "Convert queued videos" : "Add videos to enable conversion")
                        .disabled(!store.hasConvertibleVideos || !store.dependenciesAvailable)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, scaled(24)).padding(.top, scaled(10)).padding(.bottom, scaled(8))
        .background {
            ZStack(alignment: .bottom) {
                Rectangle().fill(.ultraThinMaterial).mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black.opacity(0.2), location: 0.38), .init(color: .black, location: 1)], startPoint: .top, endPoint: .bottom))
                Rectangle().fill(.regularMaterial).mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .clear, location: 0.48), .init(color: .black.opacity(0.7), location: 1)], startPoint: .top, endPoint: .bottom))
            }
        }
        .overlay(alignment: .top) { LinearGradient(colors: [ink(0), ink(0.04)], startPoint: .top, endPoint: .bottom).frame(height: scaled(1)) }
    }

    private var dependencySheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(store.dependenciesAvailable ? "FFmpeg ready" : "FFmpeg required", systemImage: "film.stack")
                .font(.system(size: 20, weight: .semibold))
            Text(store.dependenciesAvailable
                 ? "FFmpeg works, but Homebrew reported an installation error. You can still convert videos."
                 : "ReelConverter needs FFmpeg and ffprobe. One or both are missing or cannot run on this Mac.")
                .font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            if let homebrewPath = store.homebrewPath {
                if store.isInstallingFFmpeg {
                    ProgressView()
                    Text(store.installationMessage).font(.system(size: 12, weight: .medium))
                } else {
                    if !store.dependenciesAvailable {
                        Button { store.installFFmpeg() } label: {
                            Label("Install FFmpeg", systemImage: "arrow.down.circle.fill")
                                .frame(maxWidth: .infinity).frame(height: 40)
                        }.buttonStyle(.borderedProminent).tint(Color(red: 0.88, green: 0.32, blue: 0.21))
                        Text("Runs `brew install --yes ffmpeg` using Homebrew at \(homebrewPath).")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    if !store.installationMessage.isEmpty && store.installationMessage != "FFmpeg is ready." {
                        Text(store.installationMessage).font(.system(size: 11)).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !store.installationOutput.isEmpty {
                    ScrollView {
                        Text(store.installationOutput)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 120)
                    Button("Copy Homebrew log") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(store.installationOutput, forType: .string)
                    }.buttonStyle(.plain)
                }
            } else {
                Text("Homebrew is not installed. Install it first, then reopen ReelConverter to install FFmpeg.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Link(destination: URL(string: "https://brew.sh")!) {
                    Label("Get Homebrew", systemImage: "safari")
                        .frame(maxWidth: .infinity).frame(height: 40)
                }.buttonStyle(.borderedProminent).tint(Color(red: 0.88, green: 0.32, blue: 0.21))
            }

            HStack {
                Spacer()
                Button(store.isInstallingFFmpeg ? "Continue in background" : "Later") { store.showDependencySheet = false }
                    .buttonStyle(.plain)
            }
        }
        .padding(24).frame(width: 410)
        .background(pageBackground)
    }

    private var convertButtonColor: Color {
        if !store.hasConvertibleVideos { return ink(0.12) }
        return isConvertHover ? Color(red: 0.98, green: 0.43, blue: 0.31) : Color(red: 0.88, green: 0.32, blue: 0.21)
    }

    private var pauseResumeButtonColor: Color {
        isPauseHover ? Color(red: 0.98, green: 0.43, blue: 0.31) : Color(red: 0.88, green: 0.32, blue: 0.21)
    }

    private func footerSecondaryButtonColor(hover: Bool) -> Color {
        hover ? selectedSurface : buttonSurface
    }

    private func pickFiles() {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = true; panel.canChooseDirectories = false
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        panel.beginSheetModal(for: window) { if $0 == .OK { store.addFiles(panel.urls) } }
    }

    private func confirmTrash(_ url: URL, for id: UUID, kind: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Move \(kind) to Trash?"
        alert.informativeText = "This will move the file to the macOS Trash:\n\n\(url.path)"
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        let move = alert.addButton(withTitle: "Move to Trash")
        move.keyEquivalent = ""
        move.hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do {
            try store.trashFile(url, for: id)
        } catch {
            let failure = NSAlert()
            failure.alertStyle = .warning
            failure.messageText = "Could not move file to Trash"
            failure.informativeText = error.localizedDescription
            failure.runModal()
        }
    }

    private func receiveDrop(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers { _ = provider.loadObject(ofClass: URL.self) { url, _ in if let url { DispatchQueue.main.async { store.addFiles([url]) } } } }
        return true
    }

    private func revealInFinder(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
}

private struct ConfigFrame: ViewModifier {
    let title: String
    let icon: String
    let height: CGFloat
    let scale: CGFloat
    @Environment(\.colorScheme) private var colorScheme
    private var background: Color { colorScheme == .dark ? Color(red: 0.075, green: 0.082, blue: 0.095) : Color(red: 0.94, green: 0.95, blue: 0.97) }
    private var border: Color { colorScheme == .dark ? Color.white.opacity(0.15) : Color.black.opacity(0.14) }
    private var labelText: Color { colorScheme == .dark ? Color.white.opacity(0.70) : Color.black.opacity(0.68) }

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8 * scale).padding(.top, 16 * scale)
            .frame(height: height * scale, alignment: .top)
            .background(background.opacity(0.01))
            .overlay(RoundedRectangle(cornerRadius: 9 * scale).strokeBorder(border, lineWidth: 1))
            .overlay(alignment: .topLeading) {
                Label(title, systemImage: icon)
                    .font(.system(size: 11 * scale, weight: .medium))
                    .foregroundStyle(labelText)
                    .padding(.horizontal, 5 * scale)
                    .background(background)
                    .offset(x: 10 * scale, y: -7 * scale)
            }
            .padding(.top, 8 * scale)
    }
}

private extension View {
    func configFrame(_ title: String, icon: String, height: CGFloat, scale: CGFloat) -> some View {
        modifier(ConfigFrame(title: title, icon: icon, height: height, scale: scale))
    }
}

private struct StableInput: NSViewRepresentable {
    @Binding var text: String
    @Environment(\.colorScheme) private var colorScheme
    let scale: CGFloat
    let onFocus: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.isEditable = true
        field.isSelectable = true
        field.lineBreakMode = .byClipping
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        let font = NSFont.monospacedSystemFont(ofSize: 12 * scale, weight: .regular)
        field.font = font
        field.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        field.textColor = colorScheme == .dark ? NSColor.white.withAlphaComponent(0.92) : NSColor.labelColor
        field.placeholderAttributedString = NSAttributedString(string: "Custom", attributes: [
            .font: font,
            .foregroundColor: colorScheme == .dark ? NSColor.white.withAlphaComponent(0.42) : NSColor.secondaryLabelColor
        ])
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: StableInput
        init(_ parent: StableInput) { self.parent = parent }
        func controlTextDidBeginEditing(_ notification: Notification) {
            if let field = notification.object as? NSTextField,
               let editor = field.currentEditor() as? NSTextView {
                editor.font = field.font
                editor.textColor = field.textColor
            }
            parent.onFocus()
        }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            control.window?.makeFirstResponder(nil)
            return true
        }
    }
}

private struct SettingHover: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false
    func body(content: Content) -> some View {
        content
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .background(hovering ? (colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.07)) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .onHover { hovering = $0 }
    }
}

private struct FolderHover: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false
    func body(content: Content) -> some View {
        content
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .background(hovering ? (colorScheme == .dark ? Color.white.opacity(0.15) : Color.black.opacity(0.10)) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .onHover { hovering = $0 }
    }
}

struct FlowButtons: Layout {
    let scale: CGFloat
    let columns: Int
    let hasCustom: Bool
    var spacing: CGFloat = 4
    private var gap: CGFloat { spacing * scale }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        layout(proposal: proposal, subviews: subviews).size
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = layout(proposal: ProposedViewSize(width: bounds.width, height: nil), subviews: subviews)
        for (index, item) in result.items.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + item.point.x, y: bounds.minY + item.point.y),
                                  proposal: ProposedViewSize(width: item.width, height: item.height))
        }
    }
    private func layout(proposal: ProposedViewSize, subviews: Subviews) -> (size: CGSize, items: [(point: CGPoint, width: CGFloat, height: CGFloat)]) {
        let measured = subviews.map { $0.sizeThatFits(.unspecified) }
        let fallback = measured.prefix(columns).reduce(CGFloat(0)) { $0 + $1.width } + gap * CGFloat(max(0, columns - 1))
        let width = proposal.width ?? fallback
        var items: [(point: CGPoint, width: CGFloat, height: CGFloat)] = []
        var index = 0
        var y: CGFloat = 0
        while index < subviews.count {
            var count = min(columns, subviews.count - index)
            while count > 1 && measured[index..<(index + count)].reduce(CGFloat(0), { $0 + $1.width }) + gap * CGFloat(count - 1) > width {
                count -= 1
            }
            let range = index..<(index + count)
            let total = range.reduce(CGFloat(0)) { $0 + measured[$1].width } + gap * CGFloat(count - 1)
            let free = max(0, width - total)
            let expandLast = hasCustom && index + count == subviews.count
            let rowHeight = range.map { measured[$0].height }.max() ?? 0
            var x: CGFloat = 0
            for i in range {
                let extra = expandLast ? (i == subviews.count - 1 ? free : 0) : free / CGFloat(count)
                let itemWidth = measured[i].width + extra
                items.append((CGPoint(x: x, y: y), itemWidth, rowHeight))
                x += itemWidth + gap
            }
            y += rowHeight + gap
            index += count
        }
        return (CGSize(width: width, height: max(0, y - gap)), items)
    }
}

struct WindowAspectRatio: NSViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { context.coordinator.attach(to: view.window) }
    }

    final class Coordinator: NSObject, NSWindowDelegate {
        private weak var attachedWindow: NSWindow?
        private weak var upstreamDelegate: NSWindowDelegate?
        private var resizeObserver: NSObjectProtocol?

        func attach(to window: NSWindow?) {
            guard let window else { return }
            if window.delegate !== self {
                upstreamDelegate = window.delegate
                window.delegate = self
            }
            guard attachedWindow !== window else { return }
            attachedWindow = window
            window.contentAspectRatio = NSSize(width: 820, height: 650)
            enforceMinimum(on: window)

            // SwiftUI resets NSWindow.minSize after its initial layout and sometimes
            // while resizing. Enforce the minimum on the actual window, not the
            // GeometryReader: the latter must always see the real viewport size.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, weak window] in
                guard let self, let window else { return }
                self.enforceMinimum(on: window)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self, weak window] in
                guard let self, let window else { return }
                self.enforceMinimum(on: window)
            }
            resizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self, weak window] _ in
                DispatchQueue.main.async { [weak self, weak window] in
                    guard let self, let window else { return }
                    self.enforceMinimum(on: window)
                }
            }
            window.makeFirstResponder(nil)
        }

        @MainActor
        func windowShouldClose(_ sender: NSWindow) -> Bool {
            guard AppExitGuard.shared.confirmExit(actionLabel: "Close") else { return false }
            return upstreamDelegate?.windowShouldClose?(sender) ?? true
        }

        @MainActor
        func windowWillClose(_ notification: Notification) {
            AppExitGuard.shared.cancelAll()
            upstreamDelegate?.windowWillClose?(notification)
        }

        override func responds(to aSelector: Selector!) -> Bool {
            super.responds(to: aSelector) || (upstreamDelegate?.responds(to: aSelector) ?? false)
        }

        override func forwardingTarget(for aSelector: Selector!) -> Any? {
            if let upstreamDelegate, upstreamDelegate.responds(to: aSelector) {
                return upstreamDelegate
            }
            return super.forwardingTarget(for: aSelector)
        }

        private func enforceMinimum(on window: NSWindow) {
            let content = NSSize(width: 750, height: 595)
            let minimum = window.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
            window.contentMinSize = content
            window.minSize = minimum
            let frame = window.frame
            guard frame.width < minimum.width - 1 || frame.height < minimum.height - 1 else { return }
            let width = max(frame.width, minimum.width)
            let height = max(frame.height, minimum.height)
            window.setFrame(NSRect(x: frame.minX, y: frame.maxY - height, width: width, height: height), display: true)
        }

        deinit { if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) } }
    }
}

enum ConversionError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}
