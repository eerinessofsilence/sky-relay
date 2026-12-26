import AppKit
import CoreAudio
import ServiceManagement
import Speech
import VoiceControl

@MainActor final class Application: NSObject, NSApplicationDelegate {
    private var desk: VoiceDesk?
    private var server: LocalServer?
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var observation = UUID()
    private var reconnect: Task<Void, Never>?
    private var activeRoute: OutputRoute?
    private var output = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)

    func applicationDidFinishLaunching(_ notification: Notification) {
        let player = VoicePlayer()
        let desk = VoiceDesk(defaults: .standard, player: player)
        desk.live = LiveAccount(player: player)
        do {
            server = try LocalServer(desk: desk)
        } catch {
            fputs("Приложение уже запущено или локальный канал недоступен.\n", stderr)
            NSApp.terminate(nil)
            return
        }
        self.desk = desk
        desk.loginItem = { enabled in
            let app = SMAppService.mainApp
            return try LoginItem.apply(enabled, status: { app.status },
                                       register: { try app.register() }, unregister: { try app.unregister() })
        }
        desk.permission = { request in
            if CGPreflightScreenCaptureAccess() { return true }
            if request { Task { @MainActor in _ = CGRequestScreenCaptureAccess() } }
            return false
        }
        desk.routeReady = { [weak self, weak desk] in
            guard let route = OutputRoute.current() else { return false }
            return self?.activeRoute == route && (desk?.requireHeadphones != true || route.headphones)
        }
        desk.startCaptions = { [weak desk] localOnly, once in
            guard let desk else { throw SpeechError.denied }
            try AutoRead.start(desk, localOnly: localOnly, once: once, newOnly: desk.newOnly)
        }
        desk.quit = { DispatchQueue.main.async { NSApp.terminate(nil) } }
        desk.systemHealth = {
            let owners = NSRunningApplication.runningApplications(withBundleIdentifier: SkydiveWindow.ownerID)
            let source = owners.isEmpty ? "нет процесса" :
                (owners.count == 1 && SkydiveWindow.signed(owners[0]) ? "подпись подтверждена" : "не подтверждён")
            let route = OutputRoute.current().map { $0.headphones ? "наушники" : "другой выход" } ?? "нет устройства"
            return "Skydive · " + source + " · звук · " + route
        }
        desk.hotkeyToggle = Hotkeys.toggle
        Hotkeys.desk = desk
        desk.observeDevices = { [weak self] mode in self?.observe(mode) ?? false }
        desk.stopObserving = { [weak self] in self?.stopObserving() }
    }

    private func observe(_ mode: Mode) -> Bool {
        let version = observation
        activeRoute = OutputRoute.current()
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.observation == version, let desk = self.desk, desk.mode != .off || desk.reviewing else { return }
                desk.outputChanged()
                guard desk.waitingForOutput else { return }
                let session = desk.workflowID
                self.reconnect?.cancel()
                self.reconnect = Task { @MainActor [weak self, weak desk] in
                    // У Bluetooth несколько уведомлений могут прийти подряд.
                    try? await Task.sleep(for: .milliseconds(250))
                    while !Task.isCancelled, self?.observation == version, let desk,
                          desk.workflowID == session, desk.waitingForOutput {
                        if let next = OutputRoute.current(), !desk.requireHeadphones || next.headphones,
                           self?.activeRoute?.allows(next) ?? next.headphones,
                           desk.reconnectOutput(expected: session) {
                            self?.activeRoute = next
                            return
                        }
                        try? await Task.sleep(for: .milliseconds(600))
                    }
                }
            }
        }
        guard AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &output,
                                                  .main, listener) == noErr else { return false }
        desk?.routeChanged = { [weak self] in
            guard let self else { return }
            var address = self.output
            listener(1, &address)
        }
        deviceListener = listener
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(sleepSoon),
            name: NSWorkspace.willSleepNotification, object: nil)
        if mode == .conversation {
            NotificationCenter.default.addObserver(self, selector: #selector(displaysChanged),
                name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }
        return true
    }

    @objc private func sleepSoon() { if desk?.mode != .off || desk?.reviewing == true { desk?.pause(.sleep) } }
    @objc private func displaysChanged() {
        guard let desk else { return }
        if desk.continuous {
            // Закрываем текущую привязку. Следующий кадр потребует новой проверки.
            desk.onPause?()
        } else if desk.automatic || desk.reading || desk.reviewing {
            desk.pause(.display)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        _ = Hotkeys.toggle(false)
        desk?.stop()
        server?.shutdown()
    }

    private func stopObserving() {
        observation = UUID()
        reconnect?.cancel()
        reconnect = nil
        activeRoute = nil
        desk?.routeChanged = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        if let deviceListener {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &output,
                                                   .main, deviceListener)
            self.deviceListener = nil
        }
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["setup"], Bundle.main.bundleIdentifier == "local.skydivevoice.menubar" {
    exit(CLI.setup())
}
if !arguments.isEmpty { exit(CLI.run(arguments)) }
guard Bundle.main.bundleIdentifier == "local.skydivevoice.menubar" else {
    exit(CLI.run([]))
}
let app = NSApplication.shared
let delegate = Application()
app.setActivationPolicy(.prohibited)
app.delegate = delegate
app.run()
