import ServiceManagement
import VoiceControl

enum LoginItem {
    static func apply(_ enabled: Bool?, status: () -> SMAppService.Status,
                      register: () throws -> Void, unregister: () throws -> Void) throws -> String {
        let before = status()
        if let enabled {
            switch before {
            case .notFound, .notRegistered:
                if enabled { try register() }
            case .enabled, .requiresApproval:
                if !enabled { try unregister() }
            @unknown default: throw LoginItemError.unconfirmed
            }
        }
        let after = enabled == nil ? before : status()
        switch after {
        case .enabled where enabled != false:
            return "Автозапуск включён · чтение только по skydive --on"
        case .requiresApproval where enabled != false:
            return "Нужно подтверждение macOS в разделе «Объекты входа»"
        case .notRegistered where enabled != true:
            return "Автозапуск выключен"
        case .notFound where enabled != true:
            return "macOS не нашла объект автозапуска · регистрация через skydive --autostart on"
        default: throw LoginItemError.unconfirmed
        }
    }
}
