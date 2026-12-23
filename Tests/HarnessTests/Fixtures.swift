import Foundation
@testable import Harness

func fixture(_ name: String) throws -> Data {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    return try Data(contentsOf: root.appendingPathComponent("integration/fixtures/\(name).json"))
}

func load<T: Decodable>(_ name: String) throws -> T {
    try JSONDecoder().decode(T.self, from: fixture(name))
}

func attempt(_ name: String = "skydive") throws -> Attempt {
    let values: [String: Attempt] = try load("attempts")
    guard let expected = values[name] else { throw Rejection.schema }
    return expected
}

func encoded(_ value: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(value)
}
