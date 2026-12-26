import Foundation
import Testing
import Speech
@testable import Harness

@MainActor struct PhaseTests {
    // Одни и те же состояния для включённого и выключенного приёмника.
    @Test(arguments: [false, true])
    func phaseGates(enabled: Bool) throws {
        let original = try fixture("phase-complete")
        let base: PhaseReport = try load("phase-complete")
        let project = try attempt().project
        let requirements = PhaseRequirements(project: project, ui: true, humanUAT: true, acceptedBuild: project.build)
        let cases: [(String, Phrase?, (inout PhaseReport) -> Void)] = [
            ("план ожидает", .user, { $0.planApproved = false }),
            ("нет UI-SPEC", nil, { $0.uiSpecApproved = false }),
            ("ветка", nil, { $0.branchChecked = false }),
            ("нет Task Commits", nil, { $0.commitsRecorded = false }),
            ("частичные тесты", nil, { $0.allTestsPassed = false }),
            ("ошибка исполнителя", nil, { $0.workersSucceeded = false }),
            ("UI заблокирован", nil, { $0.uiVerified = false }),
            ("Human UAT", .uat, { $0.humanUAT = .pending }),
            ("другая сборка", nil, { $0.project.build += "-changed" }),
            ("подтверждено GSD", .complete, { _ in }),
            ("нет UI hint", nil, { $0.uiHint = false }),
            ("нет запроса", nil, { $0.requested = false }),
            ("нет сохранения", nil, { $0.saved = false }),
            ("нет независимой проверки", nil, { $0.independentVerification = false }),
            ("нет итогового подтверждения", nil, { $0.confirmedByGSD = false }),
            ("нет проверки плана", nil, { $0.planChecked = false }),
            ("нет повторной проверки", nil, { $0.executionChecked = false }),
            ("нет SUMMARY", nil, { $0.summariesChecked = false }),
            ("отклонено человеком", nil, { $0.humanUAT = .rejected }),
            ("отменили обязательную UAT", nil, { $0.humanUAT = .notRequired })
        ]
        for (name, expected, edit) in cases {
            var report = base
            edit(&report)
            let before = try encoded(report)
            var attempts: [Phrase] = []
            let adapter = EventAdapter {
                attempts.append($0.event)
                if !enabled { throw SpeechError.denied }
            }
            let decision = adapter.phase(before, expected: requirements)
            #expect(attempts == (expected.map { [$0] } ?? []), "\(name)")
            if let expected {
                #expect(decision == (enabled ? .success(expected) : .failure(.unavailable)))
                #expect(adapter.phase(before, expected: requirements) == .failure(.duplicate))
                #expect(attempts.count == 1)
            }
            #expect(try encoded(report) == before)
        }
        #expect(try fixture("phase-complete") == original)
    }

    @Test func acceptanceIsIndependentAndBuildBound() throws {
        let report = try fixture("phase-complete")
        let project = try attempt().project
        var requirements = PhaseRequirements(project: project, ui: true, humanUAT: true, acceptedBuild: nil)
        var received = [Phrase]()
        let adapter = EventAdapter { received.append($0.event) }
        #expect(adapter.phase(report, expected: requirements) == .failure(.gate))
        requirements.acceptedBuild = "old"
        #expect(adapter.phase(report, expected: requirements) == .failure(.gate))
        var pending: PhaseReport = try load("phase-complete")
        pending.humanUAT = .pending
        pending.confirmedByGSD = false
        #expect(adapter.phase(try encoded(pending), expected: requirements) == .success(.uat))
        requirements.acceptedBuild = project.build
        #expect(adapter.phase(report, expected: requirements) == .success(.complete))
        #expect(received == [.uat, .complete])
    }
}

extension PhaseTests {
    @Test func auditTruncatedBuild() throws {
        var report: PhaseReport = try load("phase-complete")
        report.project.build = String(report.project.build.prefix(12))
        let requirements = PhaseRequirements(project: report.project, ui: true, humanUAT: true, acceptedBuild: report.project.build)
        #expect(throws: Rejection.identity) { try report.event(expected: requirements) }
    }
}
