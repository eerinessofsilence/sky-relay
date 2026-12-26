import Foundation
import LocalChannel
import TurnSignal

var buffer = [UInt8](repeating: 0, count: TurnSignal.limit + 1)
let size = sv_input(&buffer, Int32(buffer.count))
if size > 0 {
    TurnSignal.send(Data(buffer.prefix(Int(size))),
                    directory: FileManager.default.temporaryDirectory.appendingPathComponent("SkydiveVoice-S3"))
}
print("{}")
