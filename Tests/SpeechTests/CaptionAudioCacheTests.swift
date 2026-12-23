import Foundation
import Testing
@testable import Speech

@MainActor struct CaptionAudioCacheTests {
    @Test func boundedKeysAndEviction() throws {
        let cache = CaptionAudioCache()
        let voice = try Voice(id: String(repeating: "N", count: 20), model: .flash)
        func key(_ n: Int) -> CaptionAudioCache.Key { .init(text: "Фраза \(n)", voice: voice, language: "ru") }
        for i in 0..<16 { cache.store(Data([UInt8(i)]), for: key(i)) }
        #expect(cache.lookup(key(0)) == Data([0]))
        cache.store(Data([16]), for: key(16))
        #expect(cache.lookup(key(1)) == nil && cache.lookup(key(0)) != nil)
        #expect(cache.lookup(.init(text: "Фраза 0.", voice: voice, language: "ru")) == nil)
        #expect(cache.lookup(.init(text: "Фраза 0", voice: voice, language: "en")) == nil)
        let alternate = try Voice(id: String(repeating: "X", count: 20), model: .flash)
        #expect(cache.lookup(.init(text: "Фраза 0", voice: alternate, language: "ru")) == nil)
        for i in 20...26 { cache.store(Data(count: 2 * 1024 * 1024), for: key(i)) }
        #expect(cache.lookup(key(20)) == nil && cache.lookup(key(21)) != nil)
    }
}
