import Foundation
import Testing
import Speech
import ReplyRecognition
@testable import VoiceControl

@MainActor struct AcceptanceTests {
    @Test func firstFrameWithinFirstMillisecond() async throws {
        let start = Duration.microseconds(100_850)
        let session = Session(id: UUID(), generation: 1, start: start, deadline: start + .seconds(5))
        let source = TestWindow(session: session)
        let decision = try await source.read(at: start + .microseconds(50))
        #expect(decision.status == .waiting)
        let stable = try await source.read(at: start + .milliseconds(501))
        #expect(stable.status == .accepted)
    }

    @Test func rollbackSettingsWithoutRollingBackUsage() throws {
        let rig = try Rig()
        defer { rig.clean() }
        let defaults = rig.settings
        let keys = ["volume", "timbre", "model"]
        defaults.set(65, forKey: "volume")
        defaults.set(Model.turbo.rawValue, forKey: "model")
        defaults.set("before", forKey: "unrelated")
        let snapshot = try #require(defaults.persistentDomain(forName: rig.name))
        let copy = rig.folder.appendingPathComponent("settings.plist")
        try PropertyListSerialization.data(fromPropertyList: snapshot, format: .binary, options: 0)
            .write(to: copy, options: .withoutOverwriting)

        let desk = rig.desk
        desk.configure(timbre: .high, model: .flash)
        desk.setVolume(10)
        desk.select(.harness)
        try desk.testSound()
        #expect(desk.busy && desk.volume == 10)
        defaults.set("after", forKey: "unrelated")
        let session = UUID(), now = Date()
        let limits = Limits(reply: 500, session: 5000, day: 15000, month: 150000, zone: .current)
        _ = try rig.ledger.reserve(id: "pending", session: session, count: 345, limits: limits, now: now)

        desk.stop()
        let saved = try #require(PropertyListSerialization.propertyList(
            from: Data(contentsOf: copy), format: nil) as? [String: Any])
        for key in keys {
            if let value = saved[key] { defaults.set(value, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        let next = rig.fresh()
        #expect(next.mode == .off && !next.reading && !next.busy && !next.canReplay)
        #expect(next.volume == 65 && next.model == .turbo && next.timbre == .medium)
        #expect(defaults.object(forKey: "timbre") == nil)
        #expect(defaults.string(forKey: "unrelated") == "after")
        #expect(rig.output.callbacks.isEmpty && rig.stream.started == 0)
        let usage = try rig.ledger.usage(session: session, now: now, zone: .current)
        #expect(usage.unknown == 345 && usage.month == 345)
    }

    @Test func noEventContentInStorageOrDiagnostics() throws {
        let rig = try Rig()
        defer { rig.clean() }
        let desk = rig.desk
        desk.select(.quiet)
        let marker = "SyntheticMarkerS5"
        try desk.manualSignal(.blocked, id: marker)
        rig.output.finish()
        desk.stop()
        for command in [Command.status, .usage] {
            let report = try desk.execute(command)
            #expect(!report.contains(marker))
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: rig.folder.path)
        #expect(files == ["s3.sqlite"])
        let data = try Data(contentsOf: rig.folder.appendingPathComponent("s3.sqlite"))
        #expect(data.range(of: Data(marker.utf8)) == nil)
        #expect(rig.settings.persistentDomain(forName: rig.name)?.isEmpty != false)
        #expect(rig.stream.started == 0)
    }
}
