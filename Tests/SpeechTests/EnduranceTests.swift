import Foundation
import Testing
@testable import Speech

@MainActor struct EnduranceTests {
    // Вымышленные реплики, виртуальные часы. Один журнал на всю серию.
    @Test func interruptedSessions() async throws {
        let f = try Fixture()
        let block = Data(repeating: 91, count: 9600)
        var largestQueue = 0
        var requests = 0
        for index in 0..<300 {
            f.verified = true
            try f.controller.activate(f.approval)
            let current = try f.reply()
            try await f.controller.speak(current)
            requests += f.wire.requests.count
            let request = try #require(f.wire.requests.first)
            let payload = try JSONDecoder().decode(Payload.self, from: #require(request.httpBody))
            let correct = payload.text == "Готово"
            #expect(correct)
            let callback = try #require(f.wire.callbacks.first)
            f.wire.header()
            f.wire.push(block)
            largestQueue = max(largestQueue, f.output.acknowledgments.count)
            let late = try #require(f.output.acknowledgments.first)
            switch index % 5 {
            case 0:
                f.wire.end()
                f.output.drain()
                #expect(f.controller.canReplay)
            case 1:
                f.controller.stop()
                f.controller.stop()
            case 2:
                f.verified = false
                f.controller.tick()
                #expect(f.controller.error == .denied)
            case 3:
                callback(.failure(.interrupted))
                #expect(f.controller.error == .interrupted)
            default:
                // Два ожидающих ответа конкурируют за последнее место. Стоп убирает оба.
                try await f.controller.speak(f.reply())
                try await f.controller.speak(f.reply())
                f.controller.stop()
            }
            f.controller.stop()
            let bytes = f.output.samples.count
            callback(.bytes(block))
            callback(.end)
            late()
            await Task.yield()
            #expect(f.output.samples.count == bytes && f.output.acknowledgments.isEmpty)
            #expect(!f.controller.busy && !f.controller.canReplay && f.controller.mode == .off)
            #expect(f.wire.requests.count == 1)
            f.wire.requests.removeAll()
            f.wire.callbacks.removeAll()
            f.output.samples.removeAll()
        }
        let usage = try f.usage()
        #expect(requests == 300 && f.wire.cancelled == 240)
        #expect(largestQueue == 3)
        #expect(usage.session == 1800 && usage.unknown == 1440 && usage.measuredUnits == 360)
        let files = try FileManager.default.contentsOfDirectory(atPath: f.files.directory.path)
        #expect(files == ["usage.sqlite"])
        let db = try Data(contentsOf: f.files.directory.appendingPathComponent("usage.sqlite"))
        for marker in ["Готово", "Открой файл", "Чужое окно", "xi-api-key"] {
            #expect(db.range(of: Data(marker.utf8)) == nil)
        }
        #expect(db.range(of: block.prefix(512)) == nil)
        print("S5 endurance requests=\(requests) cancelled=\(f.wire.cancelled) buffers=\(largestQueue) unknown=\(usage.unknown)")
    }
}
