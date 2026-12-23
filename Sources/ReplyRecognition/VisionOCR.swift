import Foundation
import Vision

struct Line {
    let text: String
    let confidence: Float
    let box: CGRect
}

struct VisionOCR {
    enum Failure: Error { case unavailable, unreadable }

    static func read(_ image: CGImage) throws -> [Line] {
        try read(image, correction: true)
    }

    static func read(_ image: CGImage, correction: Bool) throws -> [Line] {
        guard !Thread.isMainThread else { throw Failure.unavailable }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        let languages = ["ru-RU", "en-US"]
        let supported = try request.supportedRecognitionLanguages()
        guard languages.allSatisfy(supported.contains) else { throw Failure.unavailable }
        request.recognitionLanguages = languages
        request.usesLanguageCorrection = correction
        request.customWords = ["Instagram"]
        try VNImageRequestHandler(cgImage: image).perform([request])
        return try (request.results ?? []).map { observation in
            guard let result = observation.topCandidates(1).first else { throw Failure.unreadable }
            return Line(text: normalizePreposition(result.string), confidence: result.confidence,
                        box: observation.boundingBox)
        }
    }

    // В начале русской фразы перед латинским названием Vision путает В и B.
    // Не заменяем буквы внутри слов, в обозначениях вариантов и в английских фразах.
    static func normalizePreposition(_ text: String) -> String {
        guard text.range(of: #"^B\s+[A-Z][a-zA-Z]+\s+[а-яё]{2,}\b"#,
                         options: .regularExpression) != nil else { return text }
        return "В" + text.dropFirst()
    }
}
