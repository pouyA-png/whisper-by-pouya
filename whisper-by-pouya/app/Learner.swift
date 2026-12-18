// Learns spellings from the user's own corrections of dictated text.
//
// After a paste, the focused text field is watched (Accessibility API). When the user
// rewrites a word of the dictated sentence, the corrected spelling is learned:
//   - the new spelling goes into woerter.txt (Whisper vocabulary prompt)
//   - if the dictated spelling was not a real word, "wrong → right" goes into
//     korrekturen.txt and is replaced automatically from then on.
import ApplicationServices
import Cocoa
import NaturalLanguage

struct LearnedPair { let old: String; let new: String; let autoReplace: Bool }

final class Learner {
    var onLearned: (([LearnedPair]) -> Void)?

    private var pasted = ""
    private var element: AXUIElement?
    private var snapshots: [(value: String, caret: Int?)] = []
    private var timer: Timer?
    private var started = Date()
    private let watchSeconds: TimeInterval = 120

    // MARK: watching

    func startWatching(pastedText: String) {
        finish()
        guard AXIsProcessTrusted() else { return }
        pasted = pastedText
        // Let the target app process Cmd+V first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, let el = Learner.focusedElement() else { return }
            guard let v = Learner.value(of: el) else { return }
            self.element = el
            self.snapshots = [(v, Learner.caret(of: el))]
            self.started = Date()
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
            RunLoop.main.add(t, forMode: .common)
            self.timer = t
        }
    }

    private func poll() {
        guard let el = element else { return finish() }
        if Date().timeIntervalSince(started) > watchSeconds { return finish() }
        guard let focused = Learner.focusedElement(), CFEqual(focused, el),
              let v = Learner.value(of: el) else { return finish() }
        if v != snapshots.last?.value {
            snapshots.append((v, Learner.caret(of: el)))
            if snapshots.count > 400 { snapshots.removeFirst(snapshots.count - 400) }
        }
    }

    /// Ends the current watch and learns from the newest state that still contains the sentence.
    func finish() {
        timer?.invalidate(); timer = nil
        defer { element = nil; snapshots = []; pasted = "" }
        guard !pasted.isEmpty, snapshots.count > 1 else { return }
        for snap in snapshots.reversed() {
            if let pairs = Learner.corrections(pasted: pasted, now: snap.value, caret: snap.caret) {
                if !pairs.isEmpty { save(pairs) }
                return
            }
        }
    }

    // MARK: Accessibility helpers

    static func focusedElement() -> AXUIElement? {
        let sys = AXUIElementCreateSystemWide()
        var app: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedApplicationAttribute as CFString, &app) == .success,
              let app else { return nil }
        let appEl = app as! AXUIElement
        // Electron/Chromium apps only expose text fields once asked to.
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var el: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &el) == .success,
              let el else { return nil }
        return (el as! AXUIElement)
    }

    static func value(of el: AXUIElement) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &v) == .success else { return nil }
        return v as? String
    }

    static func caret(of el: AXUIElement) -> Int? {
        var r: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &r) == .success,
              let r, CFGetTypeID(r) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(r as! AXValue, .cfRange, &range) else { return nil }
        return range.location
    }

    // MARK: diff

    static func tokens(_ s: String) -> [String] {
        let re = try! NSRegularExpression(pattern: "[\\p{L}\\p{N}](?:[\\p{L}\\p{N}'’\\-]*[\\p{L}\\p{N}])?")
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    /// nil = sentence not found in `now`; [] = found, nothing to learn.
    static func corrections(pasted: String, now: String, caret: Int?) -> [LearnedPair]? {
        let a = tokens(pasted)
        guard a.count >= 1 else { return nil }
        // Only look at the text around the caret (or the end), so long documents stay cheap.
        let ns = now as NSString
        let span = pasted.count * 3 + 400
        let center = min(max(caret ?? ns.length, 0), ns.length)
        let lo = max(0, center - span), hi = min(ns.length, center + span)
        let b = tokens(ns.substring(with: NSRange(location: lo, length: hi - lo)))
        guard !b.isEmpty else { return nil }

        // Fitting alignment: whole `a` against any stretch of `b` (free ends in b).
        let m = a.count, n = b.count
        let al = a.map { $0.lowercased() }, bl = b.map { $0.lowercased() }
        var d = [[Int]](repeating: [Int](repeating: 0, count: n + 1), count: m + 1)
        for i in 1...m { d[i][0] = i }
        for i in 1...m {
            for j in 1...n {
                let sub = d[i - 1][j - 1] + (a[i - 1] == b[j - 1] ? 0 : (al[i - 1] == bl[j - 1] ? 0 : 1))
                d[i][j] = min(sub, d[i - 1][j] + 1, d[i][j - 1] + 1)
            }
        }
        var bestJ = 0
        for j in 0...n where d[m][j] <= d[m][bestJ] { bestJ = j }  // ties: prefer substitution over deletion
        let dist = d[m][bestJ]
        guard Double(dist) <= max(1.0, Double(m) * 0.4) else { return nil }

        // Trace back into blocks of differing tokens between exact matches.
        var i = m, j = bestJ
        var blocks: [([String], [String])] = []
        var curA: [String] = [], curB: [String] = []
        func flush() {
            if !curA.isEmpty || !curB.isEmpty { blocks.append((curA.reversed(), curB.reversed())) }
            curA = []; curB = []
        }
        while i > 0 {
            if j > 0 && a[i - 1] == b[j - 1] && d[i][j] == d[i - 1][j - 1] {
                flush(); i -= 1; j -= 1
            } else if j > 0 && d[i][j] == d[i - 1][j - 1] + 1 {
                curA.append(a[i - 1]); curB.append(b[j - 1]); i -= 1; j -= 1
            } else if j > 0 && al[i - 1] == bl[j - 1] && d[i][j] == d[i - 1][j - 1] {
                curA.append(a[i - 1]); curB.append(b[j - 1]); i -= 1; j -= 1  // case change
            } else if d[i][j] == d[i - 1][j] + 1 {
                curA.append(a[i - 1]); i -= 1
            } else {
                curB.append(b[j - 1]); j -= 1
            }
        }
        flush()

        var out: [LearnedPair] = []
        for (oa, nb) in blocks {
            guard (1...3).contains(oa.count), (1...3).contains(nb.count) else { continue }
            let old = oa.joined(separator: " "), new = nb.joined(separator: " ")
            guard old != new, similarity(old, new) >= 0.5 else { continue }
            let oldKnown = oa.allSatisfy(isDictionaryWord), newKnown = nb.allSatisfy(isDictionaryWord)
            if oldKnown && newKnown && old.lowercased() != new.lowercased() {
                // Both real words: only a capitalised name respelled (Raffael → Rafael) counts,
                // not grammar like Haus → Hauses (one is the other plus an ending).
                let o = old.lowercased(), nw = new.lowercased()
                let isName = isProperName(new, in: b.joined(separator: " "))
                if !isName || o.hasPrefix(nw) || nw.hasPrefix(o) || similarity(old, new) < 0.75 { continue }
            }
            out.append(LearnedPair(old: old, new: new, autoReplace: !oldKnown))
        }
        return out
    }

    /// True if macOS's name recogniser tags `word` as a person, place or organisation in `context`.
    static func isProperName(_ word: String, in context: String) -> Bool {
        guard word.first?.isUppercase == true else { return false }
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = context
        var found = false
        tagger.enumerateTags(in: context.startIndex..<context.endIndex, unit: .word, scheme: .nameType,
                             options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, range in
            if let tag, [.personalName, .placeName, .organizationName].contains(tag),
               context[range].contains(word) { found = true; return false }
            return true
        }
        return found
    }

    static func similarity(_ x: String, _ y: String) -> Double {
        let a = Array(x.lowercased().filter { !$0.isWhitespace && $0 != "-" })
        let b = Array(y.lowercased().filter { !$0.isWhitespace && $0 != "-" })
        if a.isEmpty || b.isEmpty { return 0 }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + [Int](repeating: 0, count: b.count)
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return 1 - Double(prev[b.count]) / Double(max(a.count, b.count))
    }

    static func isDictionaryWord(_ w: String) -> Bool {
        if w.count <= 2 || w.allSatisfy(\.isNumber) { return true }
        let sc = NSSpellChecker.shared
        for lang in ["de", "en"] where sc.availableLanguages.contains(where: { $0.hasPrefix(lang) }) {
            let r = sc.checkSpelling(of: w, startingAt: 0, language: lang, wrap: false,
                                     inSpellDocumentWithTag: 0, wordCount: nil)
            if r.location == NSNotFound { return true }
        }
        return false
    }

    // MARK: storage

    private func save(_ pairs: [LearnedPair]) {
        Learner.store(pairs)
        onLearned?(pairs)
    }

    static func store(_ pairs: [LearnedPair]) {
        let words = baseDir + "/woerter.txt", fixes = baseDir + "/korrekturen.txt"
        var w = (try? String(contentsOfFile: words, encoding: .utf8)) ?? ""
        var f = (try? String(contentsOfFile: fixes, encoding: .utf8))
            ?? "# Gelernte Korrekturen: falsch → richtig (eine pro Zeile, löschen erlaubt)\n"
        let existingWords = Set(w.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        for p in pairs {
            if !existingWords.contains(p.new.lowercased()) {
                if !w.isEmpty && !w.hasSuffix("\n") { w += "\n" }
                w += p.new + "\n"
            }
            if p.autoReplace {
                // newest rule for the same wrong spelling wins
                f = f.split(separator: "\n", omittingEmptySubsequences: false)
                    .filter { !$0.lowercased().hasPrefix(p.old.lowercased() + " →") }
                    .joined(separator: "\n")
                if !f.hasSuffix("\n") { f += "\n" }
                f += "\(p.old) → \(p.new)\n"
            }
            log("gelernt: \(p.old) → \(p.new)\(p.autoReplace ? " (ersetzt künftig)" : " (Wortliste)")")
        }
        try? w.write(toFile: words, atomically: true, encoding: .utf8)
        try? f.write(toFile: fixes, atomically: true, encoding: .utf8)
    }
}
