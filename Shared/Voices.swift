import AVFoundation

/// One system voice backed by a Qwen3-TTS speaker. Infinite Flight picks voices by
/// language (en-US, en-GB, ...), so each English locale gets at least one voice.
struct InfiniteVoiceSpec {
    let name: String
    let speaker: String
    let locale: String
    let gender: AVSpeechSynthesisVoiceGender

    // Infinite Flight only loads voices whose id contains compact/enhanced/extended/premium.
    var identifier: String { "com.kyleboas.qwenvoice.premium.\(locale).\(speaker)" }
}

enum InfiniteVoices {
    static let appGroup = "45XN58SH64.com.kyleboas.qwenvoice"
    static var socketPath: String? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
            .appendingPathComponent("qwen.sock").path
    }
    static let healthURL = URL(string: "http://127.0.0.1:8822/health")!
    static let settingsURL = URL(string: "http://127.0.0.1:8822/settings")!
    static let speakURL = URL(string: "http://127.0.0.1:8822/speak")!

    // Generated from server/voices/voices.json. Each voice is a copy of a real speaker
    // (see README, License) made by the voice server; see README.
    static let all: [InfiniteVoiceSpec] = [
        InfiniteVoiceSpec(name: "American Man A", speaker: "american_male_0", locale: "en-US", gender: .male),
        InfiniteVoiceSpec(name: "American Man B", speaker: "american_male_1", locale: "en-US", gender: .male),
        InfiniteVoiceSpec(name: "American Man C", speaker: "american_male_2", locale: "en-US", gender: .male),
        InfiniteVoiceSpec(name: "American Man D", speaker: "american_male_3", locale: "en-US", gender: .male),
        InfiniteVoiceSpec(name: "American Woman A", speaker: "american_female_0", locale: "en-US", gender: .female),
        InfiniteVoiceSpec(name: "American Woman B", speaker: "american_female_1", locale: "en-US", gender: .female),
        InfiniteVoiceSpec(name: "American Woman C", speaker: "american_female_2", locale: "en-US", gender: .female),
        InfiniteVoiceSpec(name: "American Woman D", speaker: "american_female_3", locale: "en-US", gender: .female),
        InfiniteVoiceSpec(name: "Canadian Man A", speaker: "canadian_male_0", locale: "en-US", gender: .male),
        InfiniteVoiceSpec(name: "Canadian Man B", speaker: "canadian_male_1", locale: "en-US", gender: .male),
        InfiniteVoiceSpec(name: "Canadian Woman A", speaker: "canadian_female_0", locale: "en-US", gender: .female),
        InfiniteVoiceSpec(name: "Canadian Woman B", speaker: "canadian_female_1", locale: "en-US", gender: .female),
        InfiniteVoiceSpec(name: "British Man A", speaker: "british_male_0", locale: "en-GB", gender: .male),
        InfiniteVoiceSpec(name: "British Man B", speaker: "british_male_1", locale: "en-GB", gender: .male),
        InfiniteVoiceSpec(name: "British Woman A", speaker: "british_female_0", locale: "en-GB", gender: .female),
        InfiniteVoiceSpec(name: "British Woman B", speaker: "british_female_1", locale: "en-GB", gender: .female),
        InfiniteVoiceSpec(name: "Scottish Man A", speaker: "scottish_male_0", locale: "en-GB", gender: .male),
        InfiniteVoiceSpec(name: "Scottish Man B", speaker: "scottish_male_1", locale: "en-GB", gender: .male),
        InfiniteVoiceSpec(name: "Scottish Woman A", speaker: "scottish_female_0", locale: "en-GB", gender: .female),
        InfiniteVoiceSpec(name: "Scottish Woman B", speaker: "scottish_female_1", locale: "en-GB", gender: .female),
        InfiniteVoiceSpec(name: "Irish Man A", speaker: "irish_male_0", locale: "en-IE", gender: .male),
        InfiniteVoiceSpec(name: "Irish Man B", speaker: "irish_male_1", locale: "en-IE", gender: .male),
        InfiniteVoiceSpec(name: "Irish Woman A", speaker: "irish_female_0", locale: "en-IE", gender: .female),
        InfiniteVoiceSpec(name: "Irish Woman B", speaker: "irish_female_1", locale: "en-IE", gender: .female),
        InfiniteVoiceSpec(name: "Welsh Man A", speaker: "welsh_male_0", locale: "en-GB", gender: .male),
        InfiniteVoiceSpec(name: "Welsh Man B", speaker: "welsh_male_1", locale: "en-GB", gender: .male),
        InfiniteVoiceSpec(name: "Welsh Woman A", speaker: "welsh_female_0", locale: "en-GB", gender: .female),
        InfiniteVoiceSpec(name: "Australian Man A", speaker: "australian_male_0", locale: "en-AU", gender: .male),
        InfiniteVoiceSpec(name: "Australian Man B", speaker: "australian_male_1", locale: "en-AU", gender: .male),
        InfiniteVoiceSpec(name: "Australian Woman A", speaker: "australian_female_0", locale: "en-AU", gender: .female),
        InfiniteVoiceSpec(name: "Australian Woman B", speaker: "australian_female_1", locale: "en-AU", gender: .female),
        InfiniteVoiceSpec(name: "New Zealand Man A", speaker: "new_zealand_male_0", locale: "en-AU", gender: .male),
        InfiniteVoiceSpec(name: "New Zealand Man B", speaker: "new_zealand_male_1", locale: "en-AU", gender: .male),
        InfiniteVoiceSpec(name: "New Zealand Woman A", speaker: "new_zealand_female_0", locale: "en-AU", gender: .female),
        InfiniteVoiceSpec(name: "New Zealand Woman B", speaker: "new_zealand_female_1", locale: "en-AU", gender: .female),
        InfiniteVoiceSpec(name: "South African Man A", speaker: "south_african_male_0", locale: "en-ZA", gender: .male),
        InfiniteVoiceSpec(name: "South African Man B", speaker: "south_african_male_1", locale: "en-ZA", gender: .male),
        InfiniteVoiceSpec(name: "South African Woman A", speaker: "south_african_female_0", locale: "en-ZA", gender: .female),
        InfiniteVoiceSpec(name: "Indian Man A", speaker: "indian_male_0", locale: "en-IN", gender: .male),
        InfiniteVoiceSpec(name: "Indian Man B", speaker: "indian_male_1", locale: "en-IN", gender: .male),
        InfiniteVoiceSpec(name: "Indian Woman A", speaker: "indian_female_0", locale: "en-IN", gender: .female),
        InfiniteVoiceSpec(name: "Indian Woman B", speaker: "indian_female_1", locale: "en-IN", gender: .female),
        InfiniteVoiceSpec(name: "German Man A", speaker: "german_male_0", locale: "en-GB", gender: .male),
        InfiniteVoiceSpec(name: "German Man B", speaker: "german_male_1", locale: "en-GB", gender: .male),
        InfiniteVoiceSpec(name: "German Woman A", speaker: "german_female_0", locale: "en-GB", gender: .female),
        InfiniteVoiceSpec(name: "German Woman B", speaker: "german_female_1", locale: "en-GB", gender: .female),
        InfiniteVoiceSpec(name: "French Man A", speaker: "french_male_0", locale: "en-GB", gender: .male),
        InfiniteVoiceSpec(name: "French Man B", speaker: "french_male_1", locale: "en-GB", gender: .male),
        InfiniteVoiceSpec(name: "French Woman A", speaker: "french_female_0", locale: "en-GB", gender: .female),
        InfiniteVoiceSpec(name: "French Woman B", speaker: "french_female_1", locale: "en-GB", gender: .female),
        InfiniteVoiceSpec(name: "Spanish Man A", speaker: "spanish_male_0", locale: "en-GB", gender: .male),
        InfiniteVoiceSpec(name: "Spanish Man B", speaker: "spanish_male_1", locale: "en-GB", gender: .male),
        InfiniteVoiceSpec(name: "Spanish Woman A", speaker: "spanish_female_0", locale: "en-GB", gender: .female),
        InfiniteVoiceSpec(name: "Spanish Woman B", speaker: "spanish_female_1", locale: "en-GB", gender: .female),
        InfiniteVoiceSpec(name: "Italian Man A", speaker: "italian_male_0", locale: "en-GB", gender: .male),
        InfiniteVoiceSpec(name: "Italian Man B", speaker: "italian_male_1", locale: "en-GB", gender: .male),
        InfiniteVoiceSpec(name: "Italian Woman A", speaker: "italian_female_0", locale: "en-GB", gender: .female),
        InfiniteVoiceSpec(name: "Italian Woman B", speaker: "italian_female_1", locale: "en-GB", gender: .female),
        InfiniteVoiceSpec(name: "Dutch Man A", speaker: "dutch_male_0", locale: "en-GB", gender: .male),
        InfiniteVoiceSpec(name: "Dutch Man B", speaker: "dutch_male_1", locale: "en-GB", gender: .male),
        InfiniteVoiceSpec(name: "Dutch Woman A", speaker: "dutch_female_0", locale: "en-GB", gender: .female),
        InfiniteVoiceSpec(name: "Dutch Woman B", speaker: "dutch_female_1", locale: "en-GB", gender: .female),
        InfiniteVoiceSpec(name: "Swedish Man A", speaker: "swedish_male_0", locale: "en-GB", gender: .male),
        InfiniteVoiceSpec(name: "Swedish Man B", speaker: "swedish_male_1", locale: "en-GB", gender: .male),
        InfiniteVoiceSpec(name: "Swedish Woman A", speaker: "swedish_female_0", locale: "en-GB", gender: .female),
        InfiniteVoiceSpec(name: "Swedish Woman B", speaker: "swedish_female_1", locale: "en-GB", gender: .female),
        InfiniteVoiceSpec(name: "Brazilian Man A", speaker: "brazilian_male_0", locale: "en-US", gender: .male),
        InfiniteVoiceSpec(name: "Brazilian Man B", speaker: "brazilian_male_1", locale: "en-US", gender: .male),
        InfiniteVoiceSpec(name: "Brazilian Woman A", speaker: "brazilian_female_0", locale: "en-US", gender: .female),
        InfiniteVoiceSpec(name: "Brazilian Woman B", speaker: "brazilian_female_1", locale: "en-US", gender: .female),
        InfiniteVoiceSpec(name: "Mexican Man A", speaker: "mexican_male_0", locale: "en-US", gender: .male),
        InfiniteVoiceSpec(name: "Mexican Man B", speaker: "mexican_male_1", locale: "en-US", gender: .male),
        InfiniteVoiceSpec(name: "Mexican Woman A", speaker: "mexican_female_0", locale: "en-US", gender: .female),
        InfiniteVoiceSpec(name: "Mexican Woman B", speaker: "mexican_female_1", locale: "en-US", gender: .female),
        InfiniteVoiceSpec(name: "Arab Man A", speaker: "arab_male_0", locale: "en-US", gender: .male),
        InfiniteVoiceSpec(name: "Arab Man B", speaker: "arab_male_1", locale: "en-US", gender: .male),
        InfiniteVoiceSpec(name: "Arab Woman A", speaker: "arab_female_0", locale: "en-US", gender: .female),
        InfiniteVoiceSpec(name: "Arab Woman B", speaker: "arab_female_1", locale: "en-US", gender: .female),
        InfiniteVoiceSpec(name: "Japanese Man A", speaker: "japanese_male_0", locale: "en-US", gender: .male),
        InfiniteVoiceSpec(name: "Japanese Man B", speaker: "japanese_male_1", locale: "en-US", gender: .male),
        InfiniteVoiceSpec(name: "Japanese Woman A", speaker: "japanese_female_0", locale: "en-US", gender: .female),
        InfiniteVoiceSpec(name: "Japanese Woman B", speaker: "japanese_female_1", locale: "en-US", gender: .female),
    ]

    static let englishLocales = ["en-US", "en-GB", "en-AU", "en-IE", "en-IN", "en-ZA"]

    static func spec(for identifier: String) -> InfiniteVoiceSpec? {
        all.first { identifier == $0.identifier || identifier.hasSuffix("." + $0.identifier) }
    }

    static var providerVoices: [AVSpeechSynthesisProviderVoice] {
        all.map { s in
            let v = AVSpeechSynthesisProviderVoice(name: s.name, identifier: s.identifier,
                                                   primaryLanguages: [s.locale],
                                                   supportedLanguages: englishLocales)
            v.gender = s.gender
            v.version = "1.0"
            return v
        }
    }
}
