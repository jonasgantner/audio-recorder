import AppKit
import SwiftUI
import Carbon

/// Keep keyboard/VoiceOver access without AppKit's persistent focus ring.
@MainActor struct PanelIconButton: NSViewRepresentable {
    let symbol: String
    let title: String
    var tint: NSColor = .secondaryLabelColor
    var value: String? = nil
    var action: () -> Void
    final class Coordinator: NSObject {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action }
        @objc func performAction(_ sender: NSButton) { action() }
    }
    func makeCoordinator() -> Coordinator { Coordinator(action: action) }
    func makeNSView(context: Context) -> NSButton {
        let button = NSButton()
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.focusRingType = .none
        button.target = context.coordinator
        button.action = #selector(Coordinator.performAction(_:))
        return button
    }
    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.action = action
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.contentTintColor = tint
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.setAccessibilityValue(value)
    }
}

struct ActivityTrace: View {
    let values: [Double]
    let opacity: Double
    var body: some View {
        Canvas { context, size in
            let step = size.width / Double(values.count)
            for (index, db) in values.enumerated() {
                let height = max(1.5, AudioMeter.height(db: db) * size.height)
                let bar = CGRect(x: Double(index) * step, y: (size.height - height) / 2, width: max(1, step - 0.9), height: height)
                context.fill(Path(roundedRect: bar, cornerRadius: 0.7), with: .color(.cyan.opacity(opacity)))
            }
        }
        .frame(height: 30)
        .accessibilityLabel("Eight seconds of audio activity")
    }
}

struct RecorderPanel: View {
    @State private var optionsVisible = false
    @ObservedObject var model: RecorderModel
    var pinChanged: () -> Void
    var closePanel: () -> Void
    var quit: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Audio Recorder").font(.system(size: 16, weight: .semibold))
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                PanelIconButton(symbol: model.pinned ? "pin.fill" : "pin", title: model.pinned ? "Unpin panel" : "Keep panel open",
                                tint: model.pinned ? .controlAccentColor : .secondaryLabelColor, value: model.pinned ? "Pinned" : "Unpinned") {
                    model.pinned.toggle(); pinChanged()
                }.frame(width: 18, height: 20)
                PanelIconButton(symbol: "xmark", title: "Close panel", action: closePanel)
                    .frame(width: 18, height: 20)
            }.padding(.horizontal, 18).padding(.vertical, 12)
            Divider()
            VStack(spacing: 3) {
                ForEach(CallSession.all) { session in
                    if session.isMicrophoneOnly { Divider().padding(.horizontal, 12).padding(.vertical, 4) }
                    VStack(spacing: 12) {
                        HStack(spacing: 12) {
                            Button { model.select(session) } label: {
                                HStack(spacing: 10) {
                                    appIcon(session)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(session.id).font(.system(size: 14, weight: .medium))
                                        Text(rowStatus(session)).font(.system(size: 11)).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                }.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(model.busy || model.recording)
                            .accessibilityLabel("Preview \(session.id)")
                            if model.recording && model.selected == session {
                                Button(action:model.togglePause) {
                                    Image(systemName:model.paused ? "play.fill":"pause.fill").frame(width:22)
                                }.buttonStyle(.bordered).disabled(model.busy)
                                    .help(model.paused ? "Resume recording":"Pause recording")
                                    .accessibilityLabel(model.paused ? "Resume recording":"Pause recording")
                            }
                            Button { model.run(session) } label: {
                                Text(model.recording && model.selected == session ? "Stop" : model.appIsRunning(session) ? "Run" : "Open")
                                    .frame(width: 50)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(model.recording && model.selected == session ? .red : .cyan)
                            .controlSize(.regular)
                            .disabled(rowDisabled(session))
                            .accessibilityLabel("\(model.recording && model.selected == session ? "Stop" : model.appIsRunning(session) ? "Record" : "Open") \(session.id)")
                        }
                        if model.selected == session {
                            VStack(spacing: 8) {
                                trace(label: session.isMicrophoneOnly ? "Mic" : "Mic · L", values: model.micHistory, peak: model.micPeak, opacity: 0.9)
                                if !session.isMicrophoneOnly { trace(label: "Audio · R", values: model.callHistory, peak: model.callPeak, opacity: 0.55) }
                                HStack {
                                    Text(session.isMicrophoneOnly ? "Microphone only · lossless" : "Audio only · lossless").foregroundStyle(.secondary)
                                    Spacer()
                                    Text(model.recording ? model.timeText : session.isMicrophoneOnly ? "48 kHz mono WAV" : "48 kHz WAV")
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }.font(.system(size: 11)).padding(.top, 3)
                            }
                        }
                    }
                    .padding(12)
                    .background(model.selected == session ? Color.accentColor.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
                }
            }.padding(8)

            if let notice = model.notice {
                AudioNoticeView(notice:notice,openPermissions:model.showAudioPrivacy,
                                retry:model.canRetryRecording ? {model.retry()}:nil,
                                dismiss:!model.recording && !model.busy ? {model.dismissNotice()}:nil)
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background((notice.severity == .information ? Color.secondary:Color.orange).opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 12).padding(.bottom, 12)
            } else if let notice = model.quietNotice {
                Label(notice, systemImage: "waveform.slash").font(.system(size: 11))
                    .foregroundStyle(.secondary).padding(.horizontal, 16).padding(.bottom, 12)
            } else if model.busy {
                Text(model.phase).font(.system(size: 11)).foregroundStyle(.secondary).padding(.bottom, 10)
            } else if model.phase == "Saved", let file = model.lastFile {
                Label("Saved \(file.lastPathComponent)", systemImage: "checkmark.circle")
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                    .padding(.horizontal, 16).padding(.bottom, 10)
            }
            if model.recoverableCount > 0 {
                Button(model.recoverableCount == 1 ? "Recover unsaved recording":"Recover \(model.recoverableCount) recordings") { model.recover() }
                    .disabled(model.recording || model.busy).padding(.bottom, 10)
            }
            if optionsVisible {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Button("Save folder…") { model.chooseFolder() }.disabled(model.recording || model.busy)
                        Button("Audio permissions") { model.showAudioPrivacy() }
                        Spacer()
                        Button("Quit", action: quit)
                    }.controlSize(.small)
                    Text(model.hotkeyAvailable ? "Start/Stop selected app: ⌃⌥⌘R" : "Shortcut unavailable: ⌃⌥⌘R")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }.padding(.horizontal, 16).padding(.bottom, 12)
            }
            Divider()
            if model.bluetoothMicrophoneSelected {
                Text("For clear headphone sound, use a built-in or USB mic.")
                    .font(.system(size:11)).foregroundStyle(.secondary).padding(.horizontal,16).padding(.top,10)
            }
            HStack(spacing: 12) {
                Picker("Microphone",selection:$model.microphonePreference) {
                    Text("Auto · \(model.automaticInputName)").tag("")
                    Text("System default").tag("system")
                    Divider()
                    ForEach(model.inputs) { input in Text(input.name).tag(input.id) }
                }.labelsHidden().pickerStyle(.menu).controlSize(.small).frame(maxWidth:255)
                    .disabled(model.recording || model.busy).help("Recording microphone: \(model.inputName)")
                    .accessibilityLabel("Recording microphone")
                Spacer(minLength: 0)
                Button("Library ↗") { model.revealRecordings() }.buttonStyle(.plain).font(.system(size: 11))
                PanelIconButton(symbol: "ellipsis.circle", title: "More options") { optionsVisible.toggle(); pinChanged() }
                    .frame(width: 18, height: 18)
            }.padding(.horizontal, 16).padding(.vertical, 13)
        }
        .frame(width: 450)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor:.windowBackgroundColor),in:RoundedRectangle(cornerRadius:14))
        .clipShape(RoundedRectangle(cornerRadius:14))
        .ignoresSafeArea()
        .onExitCommand(perform: closePanel)
    }

    private func appIcon(_ session: CallSession) -> some View {
        Group {
            if let icon = model.appIcons[session.bundleID] {
                Image(nsImage: icon).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: session.symbol).font(.system(size: 16)).foregroundStyle(.secondary)
            }
        }.frame(width: 24, height: 24).accessibilityHidden(true)
    }

    private func trace(label: String, values: [Double], peak: Double, opacity: Double) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 54, alignment: .leading)
            ActivityTrace(values: values, opacity: opacity)
            Text(peak <= -95 ? "—" : String(format: "%.0f dB", peak))
                .font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
        }
    }

    private func rowStatus(_ session: CallSession) -> String {
        if model.recording && model.selected == session { return model.phase }
        if !model.appIsRunning(session) { return "App closed" }
        return model.busy ? "Preparing…" : "Ready"
    }

    private func rowDisabled(_ session: CallSession) -> Bool {
        if model.busy { return true }
        if model.recording { return session != model.selected }
        if !model.appIsRunning(session) { return false }
        return !model.canRun
    }
}

@MainActor final class RecorderWindow: NSPanel {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = RecorderModel()
    private var statusItem: NSStatusItem!
    private var panel: RecorderWindow!
    private var hosting: NSHostingView<RecorderPanel>!
    private var outsideClickMonitor: Any?
    private var hotkey: EventHotKeyRef?
    private var hotkeyHandler: EventHandlerRef?
    private var exitConfirmed = false
    private var library: AudioLibraryController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        ApplicationMenus.install(on:NSApp)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        statusItem.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        panel = RecorderWindow(contentRect: NSRect(x: 0, y: 0, width: 450, height: 470), styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Audio Recorder"
        panel.isOpaque=false;panel.backgroundColor = .clear;panel.hasShadow=true
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.onEscape = { [weak self] in self?.hidePanel() }
        hosting = NSHostingView(rootView: RecorderPanel(model: model, pinChanged: { [weak self] in self?.resizePanel() }, closePanel: { [weak self] in self?.hidePanel() }, quit: { [weak self] in self?.requestQuit() }))
        panel.contentView = hosting
        model.onStatusChange = { [weak self] in self?.updateIcon(); self?.resizePanel() }
        model.onOpenLibrary = { [weak self] in self?.openLibrary() }
        model.onRecordingSaved = { [weak self] _ in self?.library?.model.refresh() }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            let point = NSEvent.mouseLocation
            Task { @MainActor in self?.dismissForOutsideClick(at: point) }
        }
        updateIcon()
        registerShortcut()
        // Make the first user launch discoverable; later opens use the menu bar item.
        DispatchQueue.main.async { [weak self] in self?.togglePanel() }
    }

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        let hasIssue=model.notice.map{$0.severity != .information} ?? false
        let symbol = hasIssue ? "exclamationmark.circle.fill" : model.paused ? "pause.circle.fill" : model.recording ? "record.circle.fill" : model.busy ? "ellipsis.circle" : "waveform"
        let color: NSColor = hasIssue || model.paused ? .systemOrange : model.recording ? .systemRed : .white
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: model.recording ? "Recording audio" : "Audio Recorder")?
            .withSymbolConfiguration(.init(paletteColors: [color]))
        // Preserve the requested foreground instead of automatic menu-bar tinting.
        button.image?.isTemplate = false
        button.contentTintColor = color
        let source=model.selected.isMicrophoneOnly ? "Microphone":model.selected.id
        button.attributedTitle = NSAttributedString(string: model.recording ? " \(source) \(model.timeText)" : "", attributes: [
            .foregroundColor: NSColor.white,
            .font: button.font ?? NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        ])
        button.toolTip = model.notice?.title ?? (model.paused ? "Audio Recorder · Paused":"Audio Recorder · ⌃⌥⌘R")
        NativeDiagnostics.reportUI(button:button,model:model,panel:panel)
    }

    private func openLibrary() {
        if library == nil {
            library=AudioLibraryController(root:{ [weak self] in self?.model.folder ?? FileManager.default.homeDirectoryForCurrentUser },record:{ [weak self] in
                guard let self else { return };if !self.panel.isVisible { self.togglePanel() }
            })
        }
        hidePanel();library?.show()
    }

    @objc private func togglePanel() {
        guard let button = statusItem.button else { return }
        if panel.isVisible { hidePanel() }
        else {
            hosting.layoutSubtreeIfNeeded()
            let height = max(350, hosting.fittingSize.height)
            let screen = button.window?.screen ?? NSScreen.main
            let screenFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1000, height: 800)
            let anchor = button.window?.convertToScreen(button.convert(button.bounds, to: nil)) ?? NSRect(x: screenFrame.maxX - 30, y: screenFrame.maxY, width: 20, height: 20)
            let x = max(screenFrame.minX + 8, min(anchor.midX - 225, screenFrame.maxX - 458))
            panel.setFrame(NSRect(x: x, y: min(anchor.minY, screenFrame.maxY) - height - 8, width: 450, height: height), display: false)
            panel.makeKeyAndOrderFront(nil)
            model.opened()
        }
    }

    private func dismissForOutsideClick(at point: NSPoint) {
        guard panel.isVisible, !model.pinned, !panel.frame.contains(point) else { return }
        // The status item owns show/hide; its click must not also dismiss the
        // panel here before/after togglePanel runs, regardless of event order.
        if let button = statusItem.button, let window = button.window,
           window.convertToScreen(button.convert(button.bounds, to: nil)).contains(point) { return }
        hidePanel()
    }

    private func hidePanel() {
        guard panel?.isVisible == true else { return }
        panel.orderOut(nil)
        model.closed()
    }

    private func resizePanel() {
        guard panel?.isVisible == true else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.hosting.layoutSubtreeIfNeeded()
            let height = max(350, self.hosting.fittingSize.height)
            let old = self.panel.frame
            self.panel.setFrame(NSRect(x: old.minX, y: old.maxY - height, width: 450, height: height), display: true)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !panel.isVisible { togglePanel() }; return true
    }

    private func registerShortcut() {
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor in delegate.model.shortcut() }
            return noErr
        }, 1, &event, context, &hotkeyHandler)
        let registered = RegisterEventHotKey(UInt32(kVK_ANSI_R), UInt32(controlKey | optionKey | cmdKey), EventHotKeyID(signature: 0x43414C4C, id: 1), GetApplicationEventTarget(), 0, &hotkey)
        model.hotkeyAvailable = installed == noErr && registered == noErr
    }

    func requestQuit() { NSApplication.shared.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if exitConfirmed { return .terminateNow }
        guard !model.busy else {
            model.showError("Wait for the current recording action to finish before quitting.")
            return .terminateCancel
        }
        if model.recording {
            let alert = NSAlert()
            alert.messageText = "A recording is running"
            alert.informativeText = "Stop and save the recording before quitting."
            alert.addButton(withTitle: "Save & Quit")
            alert.addButton(withTitle: "Cancel")
            let answer = alert.runModal()
            if answer == .alertFirstButtonReturn {
                Task {
                    do { try await model.stopForQuit(); exitConfirmed = true; NSApp.terminate(nil) }
                    catch { model.showError(error.localizedDescription,operation:.save) }
                }
            }
            return .terminateCancel
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.engine.shutdown()
        library?.model.shutdown()
        if let hotkey { UnregisterEventHotKey(hotkey) }
        if let hotkeyHandler { RemoveEventHandler(hotkeyHandler) }
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
    }
}

@main enum CallRecorderApp {
    @MainActor static func main() {
        if LoginItemControl.runIfRequested() { return }
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        if NativeDiagnostics.runIfRequested() { return }
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}
