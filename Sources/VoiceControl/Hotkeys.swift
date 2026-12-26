import LocalChannel

@MainActor package enum Hotkeys {
    package static weak var desk: VoiceDesk?
    package static func toggle(_ enabled: Bool) -> Bool {
        sv_hotkeys(enabled ? 1 : 0) { number in
            Task { @MainActor in
                guard let desk = Hotkeys.desk, desk.hotkeysEnabled, (0...3).contains(number) else { return }
                let commands: [Command] = [desk.suspended ? .resume : .pause, .skip, .replay, .stop]
                _ = try? desk.execute(commands[Int(number)])
            }
        } == 1
    }
}
