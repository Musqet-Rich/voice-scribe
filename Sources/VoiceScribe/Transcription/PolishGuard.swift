import Foundation

/// Decides whether a polished result is still the user's dictation, or the model has wandered off
/// (answered it, obeyed an instruction in it, or rambled).
///
/// Length alone is a bad test: digits and lists are much shorter than speech ("number one, four oh
/// four…" → "1. 404"). Instead compare words, ignoring number words, list cues and short words:
/// the output must keep at least half of what was said, and at most half of it may be new.
enum PolishGuard {
    static func isPlausible(original: String, polished: String) -> Bool {
        guard !polished.isEmpty else { return false }
        // Hard cap on growth: formatting adds a few characters per line, never paragraphs
        guard Double(polished.count) <= Double(original.count) * 1.5 + 20 else { return false }

        let said = words(original), written = words(polished)
        let saidSet = Set(said), writtenSet = Set(written)
        if said.count >= 4 {
            let kept = said.filter { writtenSet.contains($0) }.count
            if Double(kept) / Double(said.count) < 0.5 { return false }
        }
        if written.count >= 4 {
            let new = written.filter { !saidSet.contains($0) }.count
            if Double(new) / Double(written.count) > 0.5 { return false }
        }
        return true
    }

    /// Lowercased words that carry meaning: no numbers, number words, list cues, fillers or short words
    static func words(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.letters.inverted)
            .filter { $0.count > 2 && !ignored.contains($0) }
    }

    private static let ignored: Set<String> = [
        // numbers and ordinals
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven",
        "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
        "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand",
        "million", "billion", "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth",
        "ninth", "tenth", "eleventh", "twelfth", "twentieth", "thirtieth", "and", "point",
        // list cues
        "number", "bullet", "points", "item", "next",
        // fillers and self-corrections
        "umm", "uhh", "erm", "like", "well", "actually", "basically", "mean", "let", "see", "okay",
    ]
}
