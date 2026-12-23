import Testing
import Speech
@testable import Harness

@MainActor struct MilestoneTests {
    @Test func onlyRecordedFacts() throws {
        var notices: [Phrase] = []
        let adapter = EventAdapter { notices.append($0.event) }
        let action = try attempt()
        let gate: Admission = try load("admission")
        let run = action.run
        #expect(adapter.recorded(.started(action, gate), run: "other") == .failure(.route))
        #expect(adapter.recorded(.nativeRoute(action, gate), run: run) == .failure(.route))
        #expect(adapter.recorded(.budget(remaining: 15, required: 15), run: run) == .failure(.gate))
        #expect(adapter.recorded(.implementation(confirmed: false), run: run) == .failure(.gate))
        #expect(adapter.recorded(.checks(required: 2, passed: 1, failed: 0), run: run) == .failure(.gate))
        #expect(adapter.recorded(.checks(required: 2, passed: 2, failed: 1), run: run) == .failure(.gate))
        #expect(notices.isEmpty)
        #expect(adapter.recorded(.started(action, gate), run: run) == .success(.started))
        #expect(adapter.recorded(.started(action, gate), run: run) == .failure(.duplicate))
        #expect(adapter.recorded(.budget(remaining: 14, required: 15), run: run) == .success(.budget))
        #expect(adapter.recorded(.implementation(confirmed: true), run: run) == .success(.implemented))
        #expect(adapter.recorded(.checks(required: 2, passed: 2, failed: 0), run: run) == .success(.checks))
        let native = try attempt("native")
        var nativeGate = gate
        nativeGate.ticket = native.ticket
        nativeGate.quota = nil
        #expect(adapter.recorded(.nativeRoute(native, nativeGate), run: run) == .success(.native))
        #expect(adapter.finished(try fixture("native-pass"), expected: native, admission: nativeGate) == .success(.passed))
        #expect(adapter.recorded(.started(native, nativeGate), run: run) == .failure(.duplicate))
        #expect(notices == [.started, .budget, .implemented, .checks, .native, .passed])
    }
}
