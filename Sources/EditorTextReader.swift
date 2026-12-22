import Foundation

enum EditorTextSource: Int {
    case range = 1
    case value = 2
}

struct EditorTextSnapshot {
    let text: String?
    let source: EditorTextSource?
    /// Numeric representation evidence only; never retain text in diagnostics.
    let counts: [String: Int]
}

/// Shared by copies of one captured target, never between separate captures.
/// Native callers access this session on the main actor. Confirmation stores
/// only the exact receipt's source, not the document or a relaxed comparison.
final class EditorTextReadSession {
    private(set) var source: EditorTextSource?

    @discardableResult
    func confirm(_ source: EditorTextSource, expected: String, observed: String?) -> Bool {
        guard observed == expected else { return false }
        return confirm(source)
    }

    /// 收據已經核對過（逐字相同，或只有換行寫法不同），記下這次是哪種讀法成功。
    @discardableResult
    func confirm(_ source: EditorTextSource) -> Bool {
        guard self.source == nil else { return false }
        self.source = source
        return true
    }
}

/// Keep UTF-16 offsets and document text on the same host representation.
/// Some editors provide a reliable range API but an empty/stale AXValue.
struct EditorTextReader {
    let characterCount: () -> Int?
    let stringForRange: (Int) -> String?
    let value: () -> String?

    func read(limit: Int, source: EditorTextSource? = nil) -> String? {
        snapshot(limit: limit, source: source).text
    }

    func snapshot(limit: Int, source: EditorTextSource? = nil) -> EditorTextSnapshot {
        var counts = ["reported_chars": -1, "range_attempted": 0,
                      "range_chars": -1, "value_chars": -1,
                      "requested_source": source?.rawValue ?? 0]
        func result(_ text: String?, source: EditorTextSource?) -> EditorTextSnapshot {
            var evidence = counts
            evidence["read_source"] = source?.rawValue ?? 0
            evidence["read_chars"] = text?.utf16.count ?? -1
            evidence["read_is_single_lf"] = text == "\n" ? 1 : 0
            return EditorTextSnapshot(text: text, source: source, counts: evidence)
        }
        guard limit >= 0 else { return result(nil, source: nil) }
        // Once a receipt chose AXValue, do not consult a disagreeing range API.
        // This retains the one-read fast path used to acknowledge the paste.
        if source != .value {
            let count = characterCount()
            counts["reported_chars"] = count ?? -1
            if let count {
                guard count >= 0, count <= limit else { return result(nil, source: nil) }
                if count > 0 {
                    counts["range_attempted"] = 1
                    let text = stringForRange(count)
                    counts["range_chars"] = text?.utf16.count ?? -1
                    if let text, text.utf16.count == count { return result(text, source: .range) }
                } else if source == .range {
                    return result("", source: .range)
                }
            }
            // A pinned source becoming unavailable pauses its observer. Never
            // silently switch representations after accepting a receipt.
            if source == .range { return result(nil, source: nil) }
        }
        let text = value()
        counts["value_chars"] = text?.utf16.count ?? -1
        guard let text, text.utf16.count <= limit else { return result(nil, source: nil) }
        return result(text, source: .value)
    }
}

/// Diagnose representation differences without logging either document or
/// accepting an approximate match. All offsets use the host's UTF-16 units.
enum PasteReadbackSummary {
    static func counts(expected: String, observed: String?, insertion: NSRange) -> [String: Int] {
        var result = ["expected_chars": expected.utf16.count, "observed_chars": observed?.utf16.count ?? -1]
        guard let observed else { return result }
        let left = Array(expected.utf16), right = Array(observed.utf16)
        var start = 0, tail = 0
        while start < min(left.count, right.count), left[start] == right[start] { start += 1 }
        while tail < min(left.count, right.count) - start,
              left[left.count - 1 - tail] == right[right.count - 1 - tail] { tail += 1 }
        let missing = Array(left[start..<(left.count - tail)])
        let added = Array(right[start..<(right.count - tail)])
        result["matching_prefix_chars"] = start
        result["matching_suffix_chars"] = tail
        result["expected_difference_chars"] = missing.count
        result["observed_difference_chars"] = added.count
        let differs = !missing.isEmpty || !added.isEmpty
        result["difference_before_insert"] = differs && start < insertion.location ? 1 : 0
        result["difference_after_insert"] = differs && left.count - tail > insertion.location + insertion.length ? 1 : 0
        for (prefix, units) in [("expected", missing), ("observed", added)] {
            result[prefix + "_line_breaks"] = units.filter { $0 == 10 || $0 == 13 }.count
            result[prefix + "_spaces"] = units.filter { $0 == 32 || $0 == 9 || $0 == 160 }.count
            result[prefix + "_invisible_formatting"] = units.filter { $0 == 0x200B || $0 == 0xFEFF || $0 == 0xFFFC }.count
        }
        return result
    }
}
