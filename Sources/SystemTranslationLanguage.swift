import Foundation
import NaturalLanguage

enum SystemLanguagePlan: Equatable {
    case unchanged, translate(String), automatic
}

enum SystemTranslationLanguage {
    static func plans(_ texts: [String], target: TranslationTarget) -> [SystemLanguagePlan] {
        let analyzed = texts.map { analyze($0, target: target) }
        let context = plan(texts.joined(separator: "\n\n"), target: target)
        let source: String?
        if case .translate(let language) = context { source = language }
        else {
            var weights: [String: Int] = [:]
            for (index, item) in analyzed.enumerated() {
                if case .translate(let language) = item.plan { weights[language, default: 0] += texts[index].count }
            }
            source = weights.max(by: { $0.value < $1.value })?.key
        }
        return analyzed.enumerated().map { index, item in
            if item.plan == .automatic, let source { return .translate(source) }
            // Short Latin tokens like "Redo", "nil", "Tags", or "Menu" are frequently misclassified
            // into rare languages by NLLanguageRecognizer; inherit the screenshot's dominant Latin language.
            if let source, case .translate(let detected) = item.plan, detected != source,
               isShortAmbiguousLatin(texts[index], confidence: item.confidence),
               !source.hasPrefix("zh"), !source.hasPrefix("ja"), !source.hasPrefix("ko") {
                return .translate(source)
            }
            return item.plan
        }
    }
    static func plan(_ text: String, target: TranslationTarget) -> SystemLanguagePlan {
        analyze(text, target: target).plan
    }
    private static func isShortAmbiguousLatin(_ text: String, confidence: Double) -> Bool {
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard !letters.isEmpty, letters.count <= 16 else { return false }
        let asciiLatin = letters.allSatisfy { (65...90).contains($0.value) || (97...122).contains($0.value) }
        guard asciiLatin else { return false }
        let wordCount = text.split(whereSeparator: { $0.isWhitespace }).count
        return wordCount <= 2 && confidence < 0.85
    }
    private static func analyze(_ text: String, target: TranslationTarget) -> (plan: SystemLanguagePlan, confidence: Double) {
        guard text.unicodeScalars.contains(where: CharacterSet.letters.contains) else { return (.unchanged, 1.0) }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let language = recognizer.dominantLanguage else { return (.automatic, 0) }
        let confidence = recognizer.languageHypotheses(withMaximum: 1)[language] ?? 0
        guard confidence >= 0.45 else { return (.automatic, confidence) }
        let source = language.rawValue
        let targetCode = target.rawValue
        let same = source == targetCode || (source.split(separator: "-").first == targetCode.split(separator: "-").first && !source.hasPrefix("zh"))
        if same {
            let hasLatin = text.unicodeScalars.contains { (65...90).contains($0.value) || (97...122).contains($0.value) }
            let hasCJK = text.unicodeScalars.contains { (0x3040...0x30ff).contains($0.value) || (0x3400...0x9fff).contains($0.value) || (0xac00...0xd7af).contains($0.value) }
            // Mixed scripts need translation even when the dominant language matches the target.
            if hasLatin && hasCJK { return (.automatic, confidence) }
            return (.unchanged, confidence)
        }
        return (.translate(source), confidence)
    }
}
