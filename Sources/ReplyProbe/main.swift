import SyntheticFrames
import ReplyRecognition
import Foundation

let passed = await Task.detached {
    do {
        let scene = Scene()
        let image = try scene.render("Проверка не пройдена.")
        let reader = ReplyReader(source: scene)
        var count = 0
        for ms in stride(from: 0, through: 1000, by: 250) {
            scene.show(image, at: ms)
            let result = reader.poll()
            print("Кадр \(scene.state.latest) · \(result.status.rawValue)")
            if let reply = result.reply {
                guard reply.text == "Проверка не пройдена." else { return false }
                count += 1
            }
        }
        return count == 1 && reader.ocrCount == 1
    } catch {
        return false
    }
}.value
print(passed ? "Синтетическая проверка пройдена" : "Синтетическая проверка не пройдена")
if !passed { exit(1) }
