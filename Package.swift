// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "sky-relay",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "skydive-voice", targets: ["SkydiveVoice"]),
        .executable(name: "sky-relay-hook", targets: ["CodexHook"]),
        .executable(name: "sky-relay-demo", targets: ["SkyRelayDemo"]),
        .executable(name: "voice-budget", targets: ["VoiceBudget"]),
        .library(name: "ReplyRecognition", targets: ["ReplyRecognition"]),
        .executable(name: "reply-probe", targets: ["ReplyProbe"]),
    ],
    targets: [
        .target(name: "LocalChannel", linkerSettings: [.linkedFramework("Carbon")]),
        .target(name: "TurnSignal", dependencies: ["LocalChannel"]),
        .executableTarget(name: "CodexHook", dependencies: ["TurnSignal", "LocalChannel"]),
        .target(name: "Harness", dependencies: ["Speech"]),
        .testTarget(name: "HarnessTests", dependencies: ["Harness", "Speech"]),
        .target(name: "VoiceControl", dependencies: ["LocalChannel", "Speech", "Harness", "ReplyRecognition", "TurnSignal"]),
        .executableTarget(name: "SkydiveVoice", dependencies: ["VoiceControl", "Speech"]),
        .testTarget(name: "VoiceControlTests", dependencies: [
            "VoiceControl", "Speech", "ReplyRecognition", "SyntheticFrames", "SkydiveVoice", "Harness", "TurnSignal"
        ]),
        .target(name: "Speech", dependencies: ["ReplyRecognition"]),
        .executableTarget(name: "SkyRelayDemo", dependencies: ["VoiceControl", "Speech", "ReplyRecognition", "SyntheticFrames"]),
        .executableTarget(name: "VoiceBudget", dependencies: ["Speech"]),
        .testTarget(name: "SpeechTests", dependencies: ["Speech", "SyntheticFrames"]),
        .target(name: "ReplyRecognition"),
        .target(name: "SyntheticFrames", dependencies: ["ReplyRecognition"]),
        .executableTarget(name: "ReplyProbe", dependencies: ["ReplyRecognition", "SyntheticFrames"]),
        .testTarget(name: "ReplyRecognitionTests", dependencies: ["ReplyRecognition", "SyntheticFrames"]),
    ]
)
