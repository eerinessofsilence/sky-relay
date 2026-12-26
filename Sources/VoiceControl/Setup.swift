import Foundation
import LocalChannel
import Speech

extension CLI {
    // Запускается только в терминале. Ключ не передаётся в аргументах или по сокету.
    @MainActor package static func setup() -> Int32 {
        guard isatty(STDIN_FILENO) == 1 else {
            print("Для настройки нужен интерактивный терминал.")
            return 64
        }
        guard let lock = try? LocalServer.acquireLock(in: directory) else {
            print("Нет доступа к настройке. Завершите сервис через skydive --quit.")
            return 1
        }
        defer { close(lock) }
        let account = LiveAccount(player: VoicePlayer())
        print("Ввод скрыт. При первой настройке нужны оба Voice ID и ключ. При обновлении Enter сохраняет текущее значение. Для отмены нажмите Ctrl+C.")
        do {
            try configure(current: account.profile, read: hiddenInput, save: account.save)
            print("Настройки сохранены. Озвучка выключена.")
            return 0
        } catch {
            print("Настройка не завершена. Проверьте Voice ID, доступ к Связке ключей и журналу расходов.")
            return 1
        }
    }

    @MainActor static func configure(current: LiveProfile?, read: (String) throws -> String,
                                     save: (LiveProfile, String) throws -> Void) throws {
        let nik = try read("Voice ID для русского (Nik): ")
        let hope = try read("Voice ID для английского (Hope): ")
        guard let russian = nik.isEmpty ? current?.nik.id : nik,
              let english = hope.isEmpty ? current?.hope.id : hope else { throw SpeechError.denied }
        let profile = try LiveProfile(nik: russian, hope: english, monthly: current?.monthly ?? 30)
        try save(profile, read("Ключ ElevenLabs: "))
    }

    private static func hiddenInput(_ prompt: String) throws -> String {
        // Дополнительный байт позволяет отклонить слишком длинный ключ, даже если ввод усечён.
        var buffer = [CChar](repeating: 0, count: 258)
        let count = buffer.count
        defer { sv_clear_input(&buffer, count) }
        guard readpassphrase(prompt, &buffer, count, RPP_REQUIRE_TTY | RPP_ECHO_OFF) != nil
        else { throw SpeechError.denied }
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }
}
