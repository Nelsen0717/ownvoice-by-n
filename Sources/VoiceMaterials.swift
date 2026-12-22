import Foundation

struct VoiceClip: Identifiable {
    let id: String
    let path: String
    let text: String
    let duration: Double
    let sourceID: String
}

struct SeedParagraph: Decodable, Identifiable {
    let id: String
    let tone: String
    let text: String
}

struct VoiceSeedScript: Decodable {
    let title: String
    let instructions: String
    let paragraphs: [SeedParagraph]
}
