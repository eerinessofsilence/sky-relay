import Foundation
import Speech

/// Отдельный журнал. Его отсутствие после настройки блокирует отправку.
@MainActor package final class LiveAccount {
    let file: URL
    let ledger: Ledger
    let zone: TimeZone
    let defaults: UserDefaults
    let transport: any Transport
    let keys: any KeySource
    let player: any Player
    let backgroundWrites: Bool
    var lastSession = UUID()
    package var profile: LiveProfile? {
        guard let nik = defaults.string(forKey: "nikID"), let hope = defaults.string(forKey: "hopeID")
        else { return nil }
        return try? LiveProfile(nik: nik, hope: hope, monthly: defaults.integer(forKey: "monthlyLimit"))
    }
    package var configured: Bool { profile != nil }

    package convenience init(player: VoicePlayer) {
        self.init(directory: URL.applicationSupportDirectory.appending(path: "SkydiveVoice/ElevenLabs"),
                  defaults: .standard, transport: HTTPS(), keys: SpeechKeychain(), player: player, backgroundWrites: true)
    }

    init(directory: URL, defaults: UserDefaults, transport: any Transport,
         keys: any KeySource, player: any Player, backgroundWrites: Bool = false) {
        file = directory.appendingPathComponent("usage.sqlite")
        ledger = Ledger(file: file)
        self.defaults = defaults
        self.transport = transport
        self.keys = keys
        self.player = player
        self.backgroundWrites = backgroundWrites
        zone = defaults.string(forKey: "billingZone").flatMap(TimeZone.init(identifier:)) ?? .current
    }

    package func save(_ profile: LiveProfile, newKey: String) throws {
        guard let keychain = keys as? SpeechKeychain else { throw SpeechError.denied }
        try prepareLedger()
        if newKey.isEmpty { _ = try keychain.read() }
        else { try keychain.save(newKey) }
        commit(profile)
    }

    func configure(_ profile: LiveProfile) throws {
        try prepareLedger()
        commit(profile)
    }

    private func prepareLedger() throws {
        let folder = file.deletingLastPathComponent()
        if !defaults.bool(forKey: "liveProvisioned") && !FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try ledger.provision(zone: zone)
        }
        _ = try usage()
    }

    private func commit(_ profile: LiveProfile) {
        defaults.set(true, forKey: "liveProvisioned")
        defaults.set(zone.identifier, forKey: "billingZone")
        defaults.set(profile.nik.id, forKey: "nikID")
        defaults.set(profile.hope.id, forKey: "hopeID")
        defaults.set(profile.monthly, forKey: "monthlyLimit")
    }

    package func snapshot() async -> Usage? {
        await Task.detached { [ledger, zone, lastSession] in
            try? ledger.usage(session: lastSession, now: Date(), zone: zone)
        }.value
    }

    func usage() throws -> Usage {
        try ledger.usage(session: lastSession, now: Date(), zone: zone)
    }

    package var totals: [String] {
        format(try? usage())
    }

    var hasHistory: Bool {
        configured || defaults.bool(forKey: "liveProvisioned") || FileManager.default.fileExists(atPath: file.path)
    }

    func format(_ snapshot: Usage?) -> [String] {
        guard hasHistory else { return ["ElevenLabs не настроен"] }
        guard let u = snapshot else { return ["Журнал ElevenLabs недоступен"] }
        return (u.lastUnsettled ? ["Последняя отправка не подтверждена · при --on пропускается начальный кадр"] : []) +
               ["Сегодня · \(u.day) из 15 000", "Месяц · \(u.month) из \(profile.map { String($0.monthly) } ?? "неизвестно")",
                "Неопределённо за все периоды · \(u.unknown)",
                "Часовой пояс · \(zone.identifier)"]
    }
}
