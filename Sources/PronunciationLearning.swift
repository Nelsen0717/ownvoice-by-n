import Foundation

struct PronunciationObservation: Identifiable {
    let id: String
    let word: String
    let sourceCount: Int
    let clipCount: Int
    let latestClipID: String

    init?(_ row: [String: Any]) {
        guard row["state"] as? String == "observed_not_verified",
              let id = row["id"] as? String, let word = row["word"] as? String,
              let sourceCount = row["source_count"] as? Int,
              let clipCount = row["clip_count"] as? Int,
              let latest = row["latest_clip_id"] as? String,
              !id.isEmpty, !word.isEmpty, sourceCount > 0, clipCount > 0 else { return nil }
        self.id = id; self.word = word; self.sourceCount = sourceCount
        self.clipCount = clipCount; latestClipID = latest
    }
}
