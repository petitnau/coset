#if os(Windows)
import CosetPlatform
#else
import CEnchant
#endif
import Foundation

/// Spelling uses installed local dictionaries. The desktop clients agree on what
/// counts as TeX prose, including literal environments and reference keys.
enum Prose {
    private static let lock = NSLock()
    private static let pattern = try! NSRegularExpression(
        pattern: #"[\p{L}\p{M}]+(?:['’][\p{L}\p{M}]+)*"#)
    private static let missing = CosetError("Choose an installed spelling dictionary in Settings.")

    static func call(_ v: JSON) throws -> JSON {
        let op = v.str("op")
        let text = v.str("text")
        if op == "count" { return ["count": SourceFormat.wordCount(text)] }
        lock.lock()
        defer { lock.unlock() }
        #if os(Windows)
        let language = v.str("language").replacingOccurrences(of: "_", with: "-")
        guard op == "languages" || language.range(
            of: #"^[a-zA-Z0-9-]{1,63}$"#, options: .regularExpression) != nil else { throw missing }
        guard let dictionary = op == "languages" ? coset_spell_open(nil) : coset_spell_open(language)
        else { throw missing }
        defer { coset_spell_close(dictionary) }
        func list(_ word: String?) -> [String] {
            guard let values = coset_spell_words(dictionary, word) else { return [] }
            defer { coset_string_free(values) }
            return String(cString: values).split(separator: "\n").map(String.init)
        }
        if op == "languages" { return ["languages": list(nil).sorted()] }
        if op == "suggest" || op == "learn" {
            let word = v.str("word")
            guard !word.isEmpty, word.utf8.count <= 192, !word.utf8.contains(0) else { return [:] }
            if op == "learn" {
                guard coset_spell_learn(dictionary, word) == 0 else {
                    throw CosetError("Couldn’t add this word to the Windows dictionary.")
                }
                return [:]
            }
            return ["alternatives": Array(list(word).prefix(8))]
        }
        let check: (String) -> Bool = { coset_spell_error(dictionary, $0) > 0 }
        #else
        guard let broker = enchant_broker_init() else { throw missing }
        defer { enchant_broker_free(broker) }
        if op == "languages" {
            final class Names { var values = Set<String>() }
            let names = Names()
            enchant_broker_list_dicts(
                broker,
                { tag, _, _, _, context in
                    guard let tag, let context else { return }
                    Unmanaged<Names>.fromOpaque(context).takeUnretainedValue().values.insert(String(cString: tag))
                }, Unmanaged.passUnretained(names).toOpaque())
            return ["languages": names.values.sorted()]
        }
        let language = v.str("language")
        guard language.range(of: #"^[a-zA-Z0-9_@.-]{1,63}$"#, options: .regularExpression) != nil,
            let dictionary = enchant_broker_request_dict(broker, language)
        else { throw missing }
        defer { enchant_broker_free_dict(broker, dictionary) }
        if op == "suggest" || op == "learn" {
            let word = v.str("word")
            guard !word.isEmpty, word.utf8.count <= 192, !word.utf8.contains(0) else { return [:] }
            if op == "learn" {
                enchant_dict_add(dictionary, word, -1)
                return [:]
            }
            var count = 0
            guard let list = enchant_dict_suggest(dictionary, word, -1, &count) else { return [:] }
            defer { enchant_dict_free_string_list(dictionary, list) }
            return ["alternatives": (0..<min(8, count)).compactMap { list[$0].map { String(cString: $0) } }]
        }
        let check: (String) -> Bool = { enchant_dict_check(dictionary, $0, -1) > 0 }
        #endif
        let storage = text as NSString
        let prose = TeXProse(text, pairs: TeXPairs(text))
        let range = wireRange(v)
        guard range.location >= 0, range.location <= storage.length, range.length <= storage.length - range.location
        else { return [:] }
        var flags = [String: Bool]()
        var misspelled = [JSON]()
        pattern.enumerateMatches(in: text, range: range) { match, _, _ in
            guard let part = match?.range, part.length > 1, part.length <= 96, prose.contains(part) else { return }
            let word = storage.substring(with: part)
            let error = flags[word] ?? check(word)
            flags[word] = error
            if error { misspelled.append(wireRange(part)) }
        }
        return ["marks": misspelled, "count": SourceFormat.wordCount(text)]
    }
}
