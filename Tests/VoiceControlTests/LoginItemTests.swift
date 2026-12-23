import ServiceManagement
import Testing
import VoiceControl
@testable import SkydiveVoice

struct LoginItemTests {
    @Test func optInAndApproval() throws {
        var state = SMAppService.Status.notFound
        var operations = [Bool]()
        func command(_ value: Bool?) throws -> String {
            try LoginItem.apply(value, status: { state }, register: {
                operations.append(true)
                state = .requiresApproval
            }, unregister: {
                operations.append(false)
                state = .notRegistered
            })
        }
        #expect(try command(nil).contains("не нашла"))
        #expect(operations.isEmpty)
        #expect(try command(true).contains("подтверждение"))
        #expect(try command(true).contains("подтверждение"))
        state = .enabled
        #expect(try command(true).contains("включён"))
        #expect(try command(false).contains("выключен"))
        #expect(try command(false).contains("выключен"))
        #expect(operations == [true, false])
    }

    @Test func noFalseSuccessAfterChange() {
        for (action, status) in [(true, SMAppService.Status.notFound), (true, .notRegistered), (false, .enabled)] {
            #expect(throws: LoginItemError.unconfirmed) {
                try LoginItem.apply(action, status: { status }, register: {}, unregister: {})
            }
        }
    }
}
