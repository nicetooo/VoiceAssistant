import Foundation
import NaturalLanguage

/// Translates text with auto-flip: English ↔ Chinese.
/// Uses Google Translate free endpoint (no API key needed).
class TranslationService {

    /// Translation result with language info
    struct Result {
        let text: String
        let sourceLang: String
        let targetLang: String
        /// The misspellings Google found in the original, if any.
        var correction: Correction? = nil

        /// What the overlay's two Speak buttons read for `original`,
        /// translated into this: the original in its language (as corrected,
        /// if it was misspelled) and the translation in its own.
        func readings(original: String) -> (original: Spoken, translation: Spoken) {
            (Spoken(text: correction?.text ?? original, language: sourceLang), Spoken(text: text, language: targetLang))
        }
    }

    /// Text to read aloud, and the language to read it in ("en", "ja", "zh-CN", …).
    struct Spoken: Equatable {
        let text: String
        let language: String

        /// The language as two or three letters beside the button: "EN", "JA", "中".
        var tag: String {
            let base = language.split(separator: "-").first.map(String.init) ?? language
            return base == "zh" ? "中" : base.uppercased()
        }
    }

    /// Google's spelling correction of the text it was asked to translate,
    /// reduced to the words that changed ("recieved" → "received").
    struct Correction: Equatable {
        struct Change: Equatable {
            let from: String
            let to: String
        }

        /// The whole original, corrected, as Google wrote it.
        let text: String
        let changes: [Change]
        /// The original with only those words exchanged — its line breaks,
        /// indentation and spacing as they were. What goes back into the
        /// document.
        let replacement: String

        /// Nil when the two don't differ by whole words on both sides — there
        /// is nothing to point at then.
        init?(original: String, corrected: String) {
            let a = Correction.tokens(original), b = Correction.tokens(corrected)
            // Words the two share, in order (longest common subsequence),
            // after setting aside what they start and end with in common.
            var head = 0
            while head < a.count, head < b.count, a[head] == b[head] { head += 1 }
            var tail = 0
            while tail < a.count - head, tail < b.count - head, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
            let n = a.count - head - tail, m = b.count - head - tail
            guard n > 0, m > 0, n * m <= 1_000_000 else { return nil }

            var table = [Int](repeating: 0, count: (n + 1) * (m + 1))
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    table[i * (m + 1) + j] = a[head + i] == b[head + j]
                        ? table[(i + 1) * (m + 1) + j + 1] + 1
                        : max(table[(i + 1) * (m + 1) + j], table[i * (m + 1) + j + 1])
                }
            }

            var changes: [Change] = []
            var edits: [(Range<String.Index>, String)] = []
            func add(_ from: Substring, _ to: Substring) {
                guard let (from, to) = Correction.trimmed(from, to) else { return }
                changes.append(Change(from: String(from), to: String(to)))
                edits.append((from.startIndex..<from.endIndex, String(to)))
            }
            var i = 0, j = 0, fromStart = 0, toStart = 0
            func close(_ i: Int, _ j: Int) {
                // A word only added or only dropped has no counterpart to show.
                guard i > fromStart, j > toStart else { return }
                if i - fromStart == j - toStart {
                    // Misspelled words side by side: one change per word.
                    for k in 0..<(i - fromStart) {
                        add(a[head + fromStart + k], b[head + toStart + k])
                    }
                } else {
                    let from = original[a[head + fromStart].startIndex..<a[head + i - 1].endIndex]
                    let to = corrected[b[head + toStart].startIndex..<b[head + j - 1].endIndex]
                    add(from, to)
                }
            }
            while i < n || j < m {
                if i < n, j < m, a[head + i] == b[head + j] {
                    close(i, j)
                    i += 1; j += 1
                    fromStart = i; toStart = j
                } else if j == m || (i < n && table[(i + 1) * (m + 1) + j] >= table[i * (m + 1) + j + 1]) {
                    i += 1
                } else {
                    j += 1
                }
            }
            close(n, m)

            guard !changes.isEmpty else { return nil }
            self.text = corrected
            self.changes = changes
            var replacement = original
            for (range, to) in edits.reversed() { replacement.replaceSubrange(range, with: to) }
            self.replacement = replacement
        }

        /// Words between spaces; a Chinese, Japanese or Korean character is a
        /// word by itself.
        private static func tokens(_ s: String) -> [Substring] {
            var out: [Substring] = []
            var start: String.Index?
            for i in s.indices {
                let c = s[i]
                let alone = c.unicodeScalars.contains {
                    switch $0.value {
                    case 0x2E80...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x2EBEF: return true
                    default: return false
                    }
                }
                if c.isWhitespace || alone {
                    if let from = start { out.append(s[from..<i]); start = nil }
                    if alone { out.append(s[i..<s.index(after: i)]) }
                } else if start == nil {
                    start = i
                }
            }
            if let from = start { out.append(s[from...]) }
            return out
        }

        /// "mesage," → "message," is about the word, not the comma.
        private static func trimmed(_ from: Substring, _ to: Substring) -> (Substring, Substring)? {
            var from = from, to = to
            while let x = from.last, let y = to.last, x == y, x.isPunctuation { from.removeLast(); to.removeLast() }
            while let x = from.first, let y = to.first, x == y, x.isPunctuation { from.removeFirst(); to.removeFirst() }
            guard !from.isEmpty, !to.isEmpty, from != to else { return nil }
            return (from, to)
        }
    }

    /// What to ask the endpoint for.
    struct Plan: Equatable {
        /// Language the text is taken to be in ("zh", "en", "ja", …) — shown in history.
        let source: String
        /// "en" or "zh-CN".
        let target: String
        /// The request's `sl` value: a language code, or "auto".
        let sourceParam: String
    }

    /// Translate text. Calls completion on a background thread.
    func translate(_ text: String, completion: @escaping (String?) -> Void) {
        let result = translateWithInfo(text)
        completion(result?.text)
    }

    /// Translate text, returning full result with language info.
    func translateWithInfo(_ text: String) -> Result? {
        let plan = TranslationService.plan(for: text)
        log("Translation: \(plan.source) → \(plan.target) (sl=\(plan.sourceParam))")

        guard let answer = TranslationService.correctingAll(text, ask: {
            self.googleTranslate($0, from: plan.sourceParam, to: plan.target)
        }) else { return nil }
        if let correction = answer.correction {
            log("Translation: spelling \(correction.changes.map { "\($0.from) → \($0.to)" }.joined(separator: ", "))")
        }
        return Result(text: answer.text, sourceLang: plan.source, targetLang: plan.target, correction: answer.correction)
    }

    /// Google corrects three words per answer and no more (measured: a
    /// sentence with eleven misspellings came back with three fixed, asked
    /// again with those fixed, three more). So an answer that corrected that
    /// many is asked again with them fixed, a few times at most; an answer
    /// that corrected fewer has said all it has to say. The translation is
    /// the last answer's; the correction is everything, against the original.
    static let correctionsPerAnswer = 3
    static let correctionRounds = 4

    static func correctingAll(_ text: String, ask: (String) -> (text: String, correction: Correction?)?)
        -> (text: String, correction: Correction?)? {
        guard var answer = ask(text) else { return nil }
        var corrected = text
        var rounds = 1
        while let correction = answer.correction {
            corrected = correction.replacement
            guard correction.changes.count >= correctionsPerAnswer, rounds < correctionRounds,
                  let next = ask(corrected) else { break }
            answer = next
            rounds += 1
        }
        return (answer.text, corrected == text ? nil : Correction(original: text, corrected: corrected))
    }

    // MARK: - Direction

    /// Decide which way to translate. Chinese goes to English; everything
    /// else goes to Chinese.
    ///
    /// Text that mixes Chinese characters with Latin words needs care on both
    /// ends. NLLanguageRecognizer mostly reads the Latin letters and calls
    /// "这个 API 的 response 格式不对" Indonesian, so the direction for such
    /// text is decided from its makeup instead. And Google's own auto-detect
    /// calls any text containing Chinese characters Chinese — asked to turn
    /// "Please check the 配置文件" into Chinese it returns it untouched — so
    /// when the target is Chinese the source language is named explicitly.
    static func plan(for text: String) -> Plan {
        let makeup = Makeup(text)

        // No Chinese characters at all, or Japanese / Korean (kana or hangul
        // next to the kanji): the recognizer handles single-script text well.
        guard makeup.han > 0, !makeup.hasKanaOrHangul else {
            let source = detectLanguage(text)
            return Plan(source: source, target: source == "zh" ? "en" : "zh-CN", sourceParam: "auto")
        }
        if makeup.isChineseSentence {
            return Plan(source: "zh", target: "en", sourceParam: "auto")
        }
        // A Latin-script sentence with Chinese words in it. Assumed English:
        // the Latin part is often too short to identify reliably.
        return Plan(source: "en", target: "zh-CN", sourceParam: "en")
    }

    /// Counts that tell a Chinese sentence using English terms ("merge 一下
    /// PR") from an English sentence using Chinese words ("Send it to 张三").
    private struct Makeup {
        private(set) var han = 0
        private(set) var hasKanaOrHangul = false
        private(set) var latinWords = 0
        /// Stretches of Chinese grammatical characters (的 了 是 一下 这个 …).
        private(set) var chineseFunctionRuns = 0
        /// English grammatical words (the, to, is, please …).
        private(set) var englishFunctionWords = 0
        private var firstIsHan: Bool?
        private var lastIsHan: Bool?

        init(_ text: String) {
            var word = ""
            var inFunctionRun = false

            func sawLetter(isHan: Bool, _ me: inout Makeup) {
                if me.firstIsHan == nil { me.firstIsHan = isHan }
                me.lastIsHan = isHan
            }
            func endWord(_ me: inout Makeup) {
                guard !word.isEmpty else { return }
                me.latinWords += 1
                sawLetter(isHan: false, &me)
                if Makeup.isEnglishFunctionWord(word) { me.englishFunctionWords += 1 }
                word = ""
            }

            for scalar in text.unicodeScalars {
                if Makeup.isHan(scalar) {
                    endWord(&self)
                    han += 1
                    sawLetter(isHan: true, &self)
                    if Makeup.chineseFunctionCharacters.contains(scalar) {
                        if !inFunctionRun { chineseFunctionRuns += 1 }
                        inFunctionRun = true
                    } else {
                        inFunctionRun = false
                    }
                } else if Makeup.isLatinLetter(scalar) {
                    word.unicodeScalars.append(scalar)
                    inFunctionRun = false
                } else {
                    endWord(&self)
                    inFunctionRun = false
                    if Makeup.isKanaOrHangul(scalar) { hasKanaOrHangul = true }
                }
            }
            endWord(&self)
        }

        /// Whether Chinese supplies the sentence and the Latin words are
        /// borrowed terms, rather than the other way round.
        var isChineseSentence: Bool {
            if latinWords == 0 { return true }
            // 1. Whichever language supplies the grammar words owns the sentence.
            if chineseFunctionRuns != englishFunctionWords {
                return chineseFunctionRuns > englishFunctionWords
            }
            // 2. A sentence usually starts and ends in its own language.
            if let first = firstIsHan, let last = lastIsHan, first == last { return first }
            // 3. Otherwise by bulk; a tie goes to Chinese ("GitHub Actions 构建失败").
            return han >= latinWords
        }

        // MARK: Character classes

        private static func isHan(_ s: Unicode.Scalar) -> Bool {
            switch s.value {
            case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0xF900...0xFAFF, 0x20000...0x2EBEF: return true
            default: return false
            }
        }

        private static func isKanaOrHangul(_ s: Unicode.Scalar) -> Bool {
            switch s.value {
            case 0x3040...0x30FF, 0x31F0...0x31FF, 0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF: return true
            default: return false
            }
        }

        private static func isLatinLetter(_ s: Unicode.Scalar) -> Bool {
            s.properties.isAlphabetic && (s.value < 0x0250 || (0x1E00...0x1EFF).contains(s.value))
        }

        private static let chineseFunctionCharacters: Set<Unicode.Scalar> = Set(
            ("的了是在我你他她它们們这這那和把被给給从從到不没沒也都就还還很吗嗎呢吧啊着著得之而但"
                + "请請让讓用个個一下么麼什怎谁誰哪些再才只已将將其此该該与與或后後前").unicodeScalars
        )

        private static let englishFunctionWordList: Set<String> = [
            "the", "an", "of", "to", "in", "on", "at", "for", "with", "by", "from", "and", "or", "but", "if",
            "is", "are", "was", "were", "be", "been", "am", "do", "does", "did", "have", "has", "had",
            "will", "would", "can", "could", "should", "may", "might", "must",
            "you", "he", "she", "it", "we", "they", "me", "my", "your", "his", "her", "its", "our", "their",
            "us", "them", "this", "that", "these", "those", "there", "here", "not", "no", "please", "let",
            "as", "so", "than", "then", "when", "where", "which", "who", "what", "why", "how",
            "before", "after", "about", "into", "just", "also", "very", "too",
        ]

        private static func isEnglishFunctionWord(_ word: String) -> Bool {
            // "I" and "a" only in their sentence case: "方案 A" is a label.
            if word.count == 1 { return word == "I" || word == "a" }
            // All-caps words are acronyms and labels: "IT 部门", "OR 条件".
            if word == word.uppercased() { return false }
            return englishFunctionWordList.contains(word.lowercased())
        }
    }

    // MARK: - Language Detection

    /// The recognizer always names a language, sure or not. It is sure of
    /// real foreign words ("bonjour": French, 0.99) and not at all of short
    /// English ones — "logic" comes out Romanian (0.35, English 0.33),
    /// "mesage" Turkish, "test" Danish. That language is shown beside the
    /// Speak button and picks its voice, so Latin-script text it is unsure
    /// of is taken to be English.
    static let sureEnough = 0.8

    private static func detectLanguage(_ text: String) -> String {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)

        guard let (language, probability) = recognizer.languageHypotheses(withMaximum: 1).first else {
            return "en" // Default to English
        }
        if probability < sureEnough, isLatinScript(text) { return "en" }

        switch language {
        case .simplifiedChinese, .traditionalChinese:
            return "zh"
        default:
            return language.rawValue
        }
    }

    /// Whether every letter in `text` is a Latin one (and there is one).
    private static func isLatinScript(_ text: String) -> Bool {
        var letters = 0
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            guard scalar.value < 0x0250 || (0x1E00...0x1EFF).contains(scalar.value) else { return false }
            letters += 1
        }
        return letters > 0
    }

    // MARK: - Google Translate (free endpoint, no API key)

    /// Everything outside this set is percent-encoded. Deliberately strict:
    /// `.urlQueryAllowed` lets "&" and "+" through, which cut the selected
    /// text off at the first "&" and turned every "+" into a space.
    private static let queryValueAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// Reads the endpoint's answer: the translation, and — asked for with
    /// `dt=qca` — the original as Google would have spelled it.
    ///
    ///     [[["译文","original",…],…], null, "en", …, ["I <b><i>received</i></b> it","I received it",…], …]
    ///
    /// The eighth item is null when Google has no correction. This is not a
    /// documented API: anything unexpected there means no correction, never
    /// a failed translation.
    static func parse(response data: Data, original: String) -> (text: String, correction: Correction?)? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let sentences = json.first as? [Any] else { return nil }
        var translated = ""
        for sentence in sentences {
            if let parts = sentence as? [Any], let text = parts.first as? String {
                translated += text
            }
        }
        guard !translated.isEmpty else { return nil }

        var correction: Correction?
        if json.count > 7, let spelling = json[7] as? [Any], spelling.count > 1,
           let corrected = spelling[1] as? String, !corrected.isEmpty {
            correction = Correction(original: original, corrected: corrected)
        }
        return (translated, correction)
    }

    private func googleTranslate(_ text: String, from sourceParam: String, to targetLang: String) -> (text: String, correction: Correction?)? {
        guard let encoded = text.addingPercentEncoding(withAllowedCharacters: TranslationService.queryValueAllowed),
              let url = URL(string: "https://translate.googleapis.com/translate_a/single?client=gtx&sl=\(sourceParam)&tl=\(targetLang)&dt=t&dt=qca&q=\(encoded)")
        else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 10

        let semaphore = DispatchSemaphore(value: 0)
        var result: (text: String, correction: Correction?)?

        let task = URLSession.shared.dataTask(with: request) { data, _, error in
            defer { semaphore.signal() }
            guard let data = data, error == nil else {
                log("Translation request failed: \(error?.localizedDescription ?? "unknown")")
                return
            }

            result = TranslationService.parse(response: data, original: text)
        }

        task.resume()
        semaphore.wait()
        return result
    }
}
