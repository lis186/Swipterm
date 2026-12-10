import AVFoundation
import Foundation
import SwiptermKit

nonisolated extension HostCommands {
    static let sayUsage = usage("swipterm say [options] [<text>...]", [
        ("options", [
            ("-l, --language <code>", "Voice language, e.g. zh-TW or en-US"),
            ("-h, --help", "Show help"),
        ]),
        ("input", [
            ("<text>", "Text to speak; read from standard input when omitted"),
        ]),
    ])

    func handleSay(_ invocation: HostCommandInvocation, arguments: ArraySlice<String>) async throws -> Int32 {
        var language: String?
        var words: [String] = []
        var iterator = arguments.makeIterator()
        while let argument = iterator.next() {
            switch argument {
            case "-h", "--help":
                try await invocation.standardOutput.write(Data(Self.sayUsage.utf8))
                return 0
            case "-l", "--language":
                guard let value = iterator.next() else {
                    try await invocation.standardError.write(Data(Self.sayUsage.utf8))
                    return 2
                }
                language = value
            default:
                words.append(argument)
            }
        }
        var text = words.joined(separator: " ")
        if words.isEmpty {
            var data = Data()
            while let chunk = try await invocation.standardInput.read() {
                data.append(chunk)
            }
            text = String(decoding: data, as: UTF8.self)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            try await invocation.standardError.write(Data(Self.sayUsage.utf8))
            return 2
        }
        do {
            try await HostSpeech.shared.speak(text, language: language)
            return 0
        } catch {
            try await invocation.standardError.write(Data("swipterm say: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }
}

@MainActor
final class HostSpeech: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = HostSpeech()

    private let synthesizer = AVSpeechSynthesizer()
    private var pending: [ObjectIdentifier: CheckedContinuation<Void, Never>] = [:]

    override private init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String, language: String?) async throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, options: .duckOthers)
        try session.setActive(true)
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.voice(for: text, language: language)
        await withCheckedContinuation { continuation in
            pending[ObjectIdentifier(utterance)] = continuation
            synthesizer.speak(utterance)
        }
    }

    /// Uses `language` when given; otherwise a Chinese voice for text with CJK ideographs
    /// (agent output often mixes them with English) and English for the rest.
    /// Prefers the highest-quality installed voice for that language.
    static func voice(for text: String, language: String?) -> AVSpeechSynthesisVoice? {
        let code = language ?? (text.unicodeScalars.contains { $0.properties.isIdeographic } ? "zh-TW" : "en-US")
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language == code }
            .max { $0.quality.rawValue < $1.quality.rawValue }
            ?? AVSpeechSynthesisVoice(language: code)
    }

    nonisolated func speechSynthesizer(_: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.finish(id) }
    }

    nonisolated func speechSynthesizer(_: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.finish(id) }
    }

    private func finish(_ id: ObjectIdentifier) {
        pending.removeValue(forKey: id)?.resume()
        if pending.isEmpty {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}
