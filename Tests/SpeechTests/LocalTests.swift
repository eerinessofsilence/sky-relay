import Foundation
import Testing
@testable import Speech

@MainActor struct LocalTests {
    // По одному синтетическому импульсу на событие. Временные файлы изолированы.
    private func stage(_ f: Fixture) throws -> Manifest {
        var entries: [Manifest.Entry] = []
        for (index, event) in Phrase.allCases.enumerated() {
            var sound = Data(count: 2400)
            sound[1] = UInt8(index + 1)
            let url = f.files.directory.appendingPathComponent(event.rawValue + ".pcm")
            try sound.write(to: url)
            entries.append(.init(event: event, revision: 1, checksum: Manifest.checksum(sound)))
        }
        let result = Manifest(version: 1, voice: f.voice, format: "pcm_24000", entries: entries)
        return try JSONDecoder().decode(Manifest.self, from: JSONEncoder().encode(result))
    }

    @Test func offlineAndDeduplication() throws {
        let f = try Fixture(available: false)
        let library = try PhraseLibrary(manifest: stage(f), approved: f.voice, directory: f.files.directory)
        try Data("damaged".utf8).write(to: f.files.ledger.file)
        f.controller.activateLocal(library)
        let id = UUID()
        try f.controller.notify(.blocked, id: id)
        f.output.drain()
        #expect(throws: SpeechError.duplicate) { try f.controller.notify(.blocked, id: id) }
        try f.controller.notify(.blocked, id: UUID())
        f.output.drain()
        try f.controller.replay()
        f.output.drain()
        #expect(f.output.samples.count == 7200)
        #expect(f.wire.requests.isEmpty)
        f.controller.pause()
        #expect(throws: SpeechError.denied) { try f.controller.replay() }
    }

    @Test func rejectIncompleteOrModified() throws {
        let f = try Fixture()
        let manifest = try stage(f)
        let other = try Voice(id: voiceID, model: .turbo)
        #expect(throws: SpeechError.invalidManifest) {
            try PhraseLibrary(manifest: manifest, approved: other, directory: f.files.directory)
        }
        var altered = manifest
        altered.entries[1] = altered.entries[0]
        #expect(throws: SpeechError.invalidManifest) {
            try PhraseLibrary(manifest: altered, approved: f.voice, directory: f.files.directory)
        }
        let path = f.files.directory.appendingPathComponent("qa_passed.pcm")
        try Data(count: 2400).write(to: path)
        #expect(throws: SpeechError.invalidManifest) {
            try PhraseLibrary(manifest: manifest, approved: f.voice, directory: f.files.directory)
        }
        try FileManager.default.removeItem(at: path)
        #expect(throws: SpeechError.missingPhrase) {
            try PhraseLibrary(manifest: manifest, approved: f.voice, directory: f.files.directory)
        }
        #expect(f.wire.requests.isEmpty && f.output.samples.isEmpty)
    }

    @Test func pilotBudgetAndApproval() async throws {
        let ids = ["A", "B", "C"].map { String(repeating: $0, count: 20) }
        let f = try Fixture()
        let plan = try Pilot(id: UUID(), candidates: ids, finalist: ids[1])
        #expect(Pilot.total == 1380)
        #expect(Pilot.cost(Pilot.total) == Decimal(552) / 10000)
        #expect(Pilot.cost(Pilot.cap) == Decimal(8) / 100)
        try f.controller.activate(f.approval)
        await #expect(throws: SpeechError.denied) { try await f.controller.sample(0) }
        try f.controller.activate(Approval(session: f.scene.session, purpose: .pilot(plan), limits: limits))
        await #expect(throws: SpeechError.denied) { try await f.controller.speak(f.reply()) }
        for slot in 0..<4 {
            try await f.controller.sample(slot)
            let request = try #require(f.wire.requests.last)
            let payload = try JSONDecoder().decode(Payload.self, from: #require(request.httpBody))
            #expect(payload.units == 345)
            #expect(payload.model_id == (slot < 3 ? Model.flash : Model.turbo).rawValue)
            #expect(request.url == (try ElevenLabs.endpoint(plan.voices[slot])))
            f.wire.header()
            f.wire.push(Data(count: 2400))
            f.wire.end()
            f.output.drain()
            #expect(f.wire.requests.count == slot + 1)
        }
        await #expect(throws: SpeechError.duplicate) { try await f.controller.sample(0) }
        await #expect(throws: SpeechError.denied) { try await f.controller.sample(4) }
        #expect(f.wire.requests.count == 4)
        #expect(try f.usage().session == Pilot.total)
        f.controller.stop()
    }
}
