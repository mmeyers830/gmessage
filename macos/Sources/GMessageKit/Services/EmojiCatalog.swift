import Foundation

public enum EmojiCategory: String, CaseIterable, Identifiable, Sendable {
    case recent = "FREQUENTLY USED"
    case smileys = "SMILEYS AND EMOTION"
    case people = "PEOPLE AND BODY"
    case animals = "ANIMALS AND NATURE"
    case food = "FOOD AND DRINK"
    case travel = "TRAVEL AND PLACES"
    case activities = "ACTIVITIES"
    case objects = "OBJECTS"
    case symbols = "SYMBOLS"
    case flags = "FLAGS"

    public var id: String { rawValue }

    public var title: String { rawValue }

    public var sfSymbol: String {
        switch self {
        case .recent: return "clock"
        case .smileys: return "face.smiling"
        case .people: return "figure.stand"
        case .animals: return "pawprint"
        case .food: return "cup.and.saucer"
        case .travel: return "building.2"
        case .activities: return "trophy"
        case .objects: return "lightbulb"
        case .symbols: return "number"
        case .flags: return "flag"
        }
    }

    public static var browsableCategories: [EmojiCategory] {
        allCases.filter { $0 != .recent }
    }
}

public struct EmojiEntry: Identifiable, Hashable, Sendable {
    public var id: String { "\(emoji):\(shortcode)" }
    public let emoji: String
    public let shortcode: String
    public let aliases: [String]
    public let keywords: [String]
    public let category: EmojiCategory

    public init(
        _ emoji: String,
        _ shortcode: String,
        aliases: [String] = [],
        keywords: [String] = [],
        category: EmojiCategory
    ) {
        self.emoji = emoji
        self.shortcode = shortcode
        self.aliases = aliases
        self.keywords = keywords
        self.category = category
    }
}

public struct ActiveEmojiShortcode: Equatable, Sendable {
    /// UTF-16 range covering `:query` (including the leading `:`).
    public let rangeUTF16: NSRange
    /// Query text after the leading `:`, e.g. `"grim"` for `":grim"`.
    public let query: String
}

public struct ExactEmojiShortcode: Equatable, Sendable {
    /// UTF-16 range covering `:shortcode:` (including both colons).
    public let rangeUTF16: NSRange
    public let entry: EmojiEntry
}

public enum EmojiCatalog {
    private static let recentDefaultsKey = "gmessage.recentEmojis"
    private static let maxRecentCount = 27

    public static func recentEmojis() -> [EmojiEntry] {
        let saved = UserDefaults.standard.stringArray(forKey: recentDefaultsKey) ?? []
        var out: [EmojiEntry] = []
        var seen = Set<String>()
        for glyph in saved {
            guard !seen.contains(glyph), let entry = byEmoji[glyph] else { continue }
            seen.insert(glyph)
            out.append(entry)
        }
        return out
    }

    public static func recordRecent(_ emoji: String) {
        guard !emoji.isEmpty else { return }
        var saved = UserDefaults.standard.stringArray(forKey: recentDefaultsKey) ?? []
        saved.removeAll(where: { $0 == emoji })
        saved.insert(emoji, at: 0)
        if saved.count > maxRecentCount {
            saved = Array(saved.prefix(maxRecentCount))
        }
        UserDefaults.standard.set(saved, forKey: recentDefaultsKey)
    }

    public static func entries(for category: EmojiCategory) -> [EmojiEntry] {
        if category == .recent {
            return recentEmojis()
        }
        return entriesByCategory[category] ?? []
    }

    public static func lookupExactShortcode(_ raw: String) -> EmojiEntry? {
        let norm = normalizeQuery(raw)
        guard !norm.isEmpty else { return nil }
        return exactShortcodeMap[norm]
    }

    /// Searches emojis by shortcode, Slack aliases, and descriptive keywords.
    /// Ranks exact matches first, then primary shortcode prefix, alias prefix, substring, and keyword matches.
    public static func search(_ rawQuery: String, limit: Int = 60) -> [EmojiEntry] {
        let q = normalizeQuery(rawQuery)
        guard !q.isEmpty else { return [] }

        var scored: [(entry: EmojiEntry, rank: Int, index: Int)] = []
        scored.reserveCapacity(min(limit * 2, all.count))

        for (idx, item) in indexed.enumerated() {
            if item.normShortcode == q {
                scored.append((item.entry, 0, idx))
                continue
            }
            if item.normAliases.contains(q) {
                scored.append((item.entry, 1, idx))
                continue
            }
            if item.normShortcode.hasPrefix(q) {
                scored.append((item.entry, 2, idx))
                continue
            }
            if item.normAliases.contains(where: { $0.hasPrefix(q) }) {
                scored.append((item.entry, 3, idx))
                continue
            }
            if item.shortcodeTokens.contains(where: { $0.hasPrefix(q) }) {
                scored.append((item.entry, 4, idx))
                continue
            }
            if item.normShortcode.contains(q) {
                scored.append((item.entry, 5, idx))
                continue
            }
            if item.normAliases.contains(where: { $0.contains(q) }) {
                scored.append((item.entry, 6, idx))
                continue
            }
            if item.normKeywords.contains(where: { $0.hasPrefix(q) }) {
                scored.append((item.entry, 7, idx))
                continue
            }
            if item.normKeywords.contains(where: { $0.contains(q) }) {
                scored.append((item.entry, 8, idx))
            }
        }

        scored.sort { a, b in
            if a.rank != b.rank { return a.rank < b.rank }
            if a.entry.shortcode.count != b.entry.shortcode.count {
                return a.entry.shortcode.count < b.entry.shortcode.count
            }
            return a.index < b.index
        }
        return scored.prefix(limit).map(\.entry)
    }

    /// Detects an active Slack-style `:query` token immediately preceding the cursor (e.g. `:grim`).
    /// Requires at least 2 valid shortcode characters after `:` and a word/punctuation boundary before `:`
    /// so URLs (`https://...`) and timestamps (`4:30pm`) never trigger autocomplete.
    public static func activeShortcodeQuery(in text: String, cursorUTF16: Int) -> ActiveEmojiShortcode? {
        let ns = text as NSString
        guard cursorUTF16 >= 3, cursorUTF16 <= ns.length else { return nil }

        var colonPos = -1
        var i = cursorUTF16 - 1
        while i >= 0 {
            let codeUnit = ns.character(at: i)
            if codeUnit == 58 { // ':'
                colonPos = i
                break
            }
            if !isShortcodeChar(codeUnit) {
                return nil
            }
            if cursorUTF16 - i > 40 {
                return nil
            }
            i -= 1
        }
        guard colonPos >= 0 else { return nil }

        // Require boundary before ':' (start of string, whitespace, or opening punctuation)
        if colonPos > 0 {
            let prev = ns.character(at: colonPos - 1)
            if !isValidBoundaryBeforeColon(prev) {
                return nil
            }
        }

        let queryLen = cursorUTF16 - (colonPos + 1)
        guard queryLen >= 2 else { return nil }
        let query = ns.substring(with: NSRange(location: colonPos + 1, length: queryLen))
        return ActiveEmojiShortcode(
            rangeUTF16: NSRange(location: colonPos, length: cursorUTF16 - colonPos),
            query: query
        )
    }

    /// Detects a completed `:shortcode:` immediately before the cursor (when the user types the closing `:`).
    public static func exactShortcodeBeforeCursor(in text: String, cursorUTF16: Int) -> ExactEmojiShortcode? {
        let ns = text as NSString
        guard cursorUTF16 >= 4, cursorUTF16 <= ns.length else { return nil }
        guard ns.character(at: cursorUTF16 - 1) == 58 else { return nil } // must end with ':'

        var openColon = -1
        var i = cursorUTF16 - 2
        while i >= 0 {
            let codeUnit = ns.character(at: i)
            if codeUnit == 58 { // ':'
                openColon = i
                break
            }
            if !isShortcodeChar(codeUnit) {
                return nil
            }
            if cursorUTF16 - i > 42 {
                return nil
            }
            i -= 1
        }
        guard openColon >= 0 else { return nil }
        if openColon > 0 {
            let prev = ns.character(at: openColon - 1)
            if !isValidBoundaryBeforeColon(prev) {
                return nil
            }
        }
        let innerLen = (cursorUTF16 - 1) - (openColon + 1)
        guard innerLen >= 2 else { return nil }
        let code = ns.substring(with: NSRange(location: openColon + 1, length: innerLen))
        guard let entry = lookupExactShortcode(code) else { return nil }
        return ExactEmojiShortcode(
            rangeUTF16: NSRange(location: openColon, length: cursorUTF16 - openColon),
            entry: entry
        )
    }

    private static func isShortcodeChar(_ c: unichar) -> Bool {
        (c >= 97 && c <= 122) // a-z
            || (c >= 65 && c <= 90) // A-Z
            || (c >= 48 && c <= 57) // 0-9
            || c == 95 // _
            || c == 45 // -
            || c == 43 // +
    }

    private static func isValidBoundaryBeforeColon(_ c: unichar) -> Bool {
        c == 32 || c == 9 || c == 10 || c == 13 // space, tab, LF, CR
            || c == 40 || c == 91 || c == 123 // ( [ {
            || c == 34 || c == 39 // " '
            || c == 42 || c == 95 || c == 126 // * _ ~
            || c == 160 // NBSP
    }

    private static func normalizeQuery(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
    }

    // MARK: - Indexed Lookup Tables

    private struct IndexedEntry {
        let entry: EmojiEntry
        let normShortcode: String
        let shortcodeTokens: [String]
        let normAliases: [String]
        let normKeywords: [String]
    }

    private static let indexed: [IndexedEntry] = all.map { entry in
        let norm = normalizeQuery(entry.shortcode)
        let tokens = norm.split(separator: "_").map(String.init)
        let aliases = entry.aliases.map(normalizeQuery)
        let keywords = entry.keywords.map(normalizeQuery)
        return IndexedEntry(
            entry: entry,
            normShortcode: norm,
            shortcodeTokens: tokens,
            normAliases: aliases,
            normKeywords: keywords
        )
    }

    private static let byEmoji: [String: EmojiEntry] = {
        var map: [String: EmojiEntry] = [:]
        map.reserveCapacity(all.count)
        for entry in all where map[entry.emoji] == nil {
            map[entry.emoji] = entry
        }
        return map
    }()

    private static let exactShortcodeMap: [String: EmojiEntry] = {
        var map: [String: EmojiEntry] = [:]
        map.reserveCapacity(all.count * 2)
        for item in indexed {
            if map[item.normShortcode] == nil {
                map[item.normShortcode] = item.entry
            }
            for alias in item.normAliases where map[alias] == nil {
                map[alias] = item.entry
            }
        }
        return map
    }()

    private static let entriesByCategory: [EmojiCategory: [EmojiEntry]] = {
        Dictionary(grouping: all, by: \.category)
    }()

    // MARK: - Comprehensive Emoji Table (Google Messages categories + Slack shortcodes)

    public static let all: [EmojiEntry] = [
        // SMILEYS AND EMOTION
        EmojiEntry("😀", "grinning", keywords: ["happy", "smile", "face", "joy"], category: .smileys),
        EmojiEntry("😃", "smiley", keywords: ["happy", "smile", "joy", "haha"], category: .smileys),
        EmojiEntry("😄", "smile", keywords: ["happy", "joy", "laugh", "pleased"], category: .smileys),
        EmojiEntry("😁", "grin", keywords: ["happy", "smile", "teeth"], category: .smileys),
        EmojiEntry("😆", "laughing", aliases: ["satisfied"], keywords: ["happy", "joy", "lol", "haha"], category: .smileys),
        EmojiEntry("😅", "sweat_smile", keywords: ["hot", "nervous", "phew", "relief"], category: .smileys),
        EmojiEntry("😂", "joy", keywords: ["tears", "laugh", "lol", "lmao", "cry"], category: .smileys),
        EmojiEntry("🤣", "rofl", aliases: ["rolling_on_the_floor_laughing"], keywords: ["lol", "lmao", "laugh", "floor"], category: .smileys),
        EmojiEntry("😭", "sob", keywords: ["sad", "cry", "bawling", "tears"], category: .smileys),
        EmojiEntry("😉", "wink", keywords: ["flirt", "joke"], category: .smileys),
        EmojiEntry("😗", "kissing", keywords: ["kiss", "love"], category: .smileys),
        EmojiEntry("😙", "kissing_smiling_eyes", keywords: ["kiss", "love"], category: .smileys),
        EmojiEntry("😚", "kissing_closed_eyes", keywords: ["kiss", "love"], category: .smileys),
        EmojiEntry("😘", "kissing_heart", keywords: ["flirt", "love", "kiss"], category: .smileys),
        EmojiEntry("🥰", "smiling_face_with_3_hearts", aliases: ["smiling_face_with_hearts", "in_love"], keywords: ["love", "hearts", "adore", "crush"], category: .smileys),
        EmojiEntry("😍", "heart_eyes", keywords: ["love", "crush", "adore"], category: .smileys),
        EmojiEntry("🤩", "star_struck", aliases: ["star-struck"], keywords: ["eyes", "excited", "wow", "amazing"], category: .smileys),
        EmojiEntry("🥳", "partying_face", keywords: ["celebration", "birthday", "party", "woohoo"], category: .smileys),
        EmojiEntry("🫠", "melting_face", keywords: ["melt", "awkward", "embarrassed", "hot", "disappear"], category: .smileys),
        EmojiEntry("🙃", "upside_down_face", keywords: ["sarcasm", "silly", "irony"], category: .smileys),
        EmojiEntry("🙂", "slightly_smiling_face", keywords: ["smile", "ok", "fine"], category: .smileys),
        EmojiEntry("🥲", "smiling_face_with_tear", keywords: ["grateful", "proud", "touched", "pain", "smile"], category: .smileys),
        EmojiEntry("🥹", "face_holding_back_tears", aliases: ["holding_back_tears"], keywords: ["proud", "touched", "aww", "emotional", "cry"], category: .smileys),
        EmojiEntry("😊", "blush", keywords: ["proud", "happy", "smile", "warm"], category: .smileys),
        EmojiEntry("☺️", "relaxed", keywords: ["blush", "pleased", "warm"], category: .smileys),
        EmojiEntry("😌", "relieved", keywords: ["whew", "calm", "peaceful"], category: .smileys),
        EmojiEntry("😏", "smirk", keywords: ["smug", "flirt", "sly"], category: .smileys),
        EmojiEntry("😴", "sleeping", keywords: ["zzz", "tired", "sleep", "nap"], category: .smileys),
        EmojiEntry("😪", "sleepy", keywords: ["tired", "sleep"], category: .smileys),
        EmojiEntry("🤤", "drooling_face", keywords: ["drool", "hungry", "yum", "delicious"], category: .smileys),
        EmojiEntry("😋", "yum", keywords: ["tongue", "lick", "delicious", "tasty"], category: .smileys),
        EmojiEntry("😛", "stuck_out_tongue", keywords: ["playful", "silly"], category: .smileys),
        EmojiEntry("😝", "stuck_out_tongue_closed_eyes", keywords: ["prank", "playful", "silly"], category: .smileys),
        EmojiEntry("😜", "stuck_out_tongue_winking_eye", keywords: ["prank", "silly", "crazy"], category: .smileys),
        EmojiEntry("🤪", "zany_face", keywords: ["goofy", "wacky", "crazy", "silly"], category: .smileys),
        EmojiEntry("🥴", "woozy_face", keywords: ["dizzy", "drunk", "tipsy", "uneasy"], category: .smileys),
        EmojiEntry("😔", "pensive", keywords: ["sad", "dejected", "sorry"], category: .smileys),
        EmojiEntry("🥺", "pleading_face", keywords: ["puppy", "eyes", "please", "beg", "aww"], category: .smileys),
        EmojiEntry("😬", "grimacing", aliases: ["grimace", "awkward"], keywords: ["yikes", "nervous", "eek", "teeth"], category: .smileys),
        EmojiEntry("😑", "expressionless", keywords: ["blank", "deadpan", "annoyed"], category: .smileys),
        EmojiEntry("😐", "neutral_face", keywords: ["meh", "deadpan", "blank"], category: .smileys),
        EmojiEntry("😶", "no_mouth", keywords: ["mute", "silence", "speechless"], category: .smileys),
        EmojiEntry("😶‍🌫️", "face_in_clouds", keywords: ["fog", "confused", "absentminded"], category: .smileys),
        EmojiEntry("🫥", "dotted_line_face", keywords: ["invisible", "hide", "introvert"], category: .smileys),
        EmojiEntry("🤐", "zipper_mouth_face", keywords: ["silence", "secret", "hush", "quiet"], category: .smileys),
        EmojiEntry("🫡", "saluting_face", aliases: ["salute"], keywords: ["yes", "sir", "respect", "aye"], category: .smileys),
        EmojiEntry("🤔", "thinking_face", aliases: ["thinking", "hmm"], keywords: ["think", "wonder", "question"], category: .smileys),
        EmojiEntry("🤫", "shushing_face", aliases: ["shush"], keywords: ["quiet", "silence", "secret", "shh"], category: .smileys),
        EmojiEntry("🫢", "face_with_open_eyes_and_hand_over_mouth", keywords: ["gasp", "oops", "shock", "surprise"], category: .smileys),
        EmojiEntry("🤭", "face_with_hand_over_mouth", aliases: ["giggle"], keywords: ["oops", "teehee", "secret"], category: .smileys),
        EmojiEntry("🥱", "yawning_face", aliases: ["yawn"], keywords: ["tired", "bored", "sleepy"], category: .smileys),
        EmojiEntry("🤗", "hugging_face", aliases: ["hug", "hugs"], keywords: ["warm", "embrace", "jazz_hands"], category: .smileys),
        EmojiEntry("🫣", "face_with_peeking_eye", aliases: ["peeking"], keywords: ["peek", "shy", "scared", "nervous"], category: .smileys),
        EmojiEntry("😱", "scream", keywords: ["horror", "shocked", "omg", "scared"], category: .smileys),
        EmojiEntry("🤨", "face_with_raised_eyebrow", aliases: ["raised_eyebrow"], keywords: ["suspicious", "skeptical", "doubt"], category: .smileys),
        EmojiEntry("🧐", "face_with_monocle", aliases: ["monocle"], keywords: ["inspect", "classy", "skeptical"], category: .smileys),
        EmojiEntry("😒", "unamused", keywords: ["meh", "side_eye", "annoyed"], category: .smileys),
        EmojiEntry("🙄", "face_with_rolling_eyes", aliases: ["rolling_eyes", "eyeroll"], keywords: ["annoyed", "whatever", "sigh"], category: .smileys),
        EmojiEntry("😮‍💨", "face_exhaling", aliases: ["exhale", "sigh"], keywords: ["relief", "tired", "whew"], category: .smileys),
        EmojiEntry("😤", "triumph", keywords: ["smug", "huff", "frustrated", "mad"], category: .smileys),
        EmojiEntry("😠", "angry", keywords: ["mad", "annoyed", "grumpy"], category: .smileys),
        EmojiEntry("😡", "rage", aliases: ["pout"], keywords: ["angry", "furious", "mad"], category: .smileys),
        EmojiEntry("🤬", "face_with_symbols_on_mouth", aliases: ["cursing", "swearing"], keywords: ["angry", "mad", "curse", "swear"], category: .smileys),
        EmojiEntry("😞", "disappointed", keywords: ["sad", "upset", "sorry"], category: .smileys),
        EmojiEntry("😓", "sweat", keywords: ["hard_work", "nervous", "stressed"], category: .smileys),
        EmojiEntry("😟", "worried", keywords: ["nervous", "anxious", "concerned"], category: .smileys),
        EmojiEntry("😥", "disappointed_relieved", keywords: ["phew", "sweat", "nervous"], category: .smileys),
        EmojiEntry("😢", "cry", keywords: ["sad", "tear", "upset"], category: .smileys),
        EmojiEntry("☹️", "frowning_face", aliases: ["frown"], keywords: ["sad", "unhappy"], category: .smileys),
        EmojiEntry("🙁", "slightly_frowning_face", keywords: ["sad", "disappointed"], category: .smileys),
        EmojiEntry("🫤", "face_with_diagonal_mouth", keywords: ["meh", "unsure", "skeptical", "awkward"], category: .smileys),
        EmojiEntry("😕", "confused", keywords: ["unsure", "puzzled"], category: .smileys),
        EmojiEntry("😰", "cold_sweat", keywords: ["nervous", "anxious", "scared"], category: .smileys),
        EmojiEntry("😨", "fearful", keywords: ["scared", "shocked", "oops"], category: .smileys),
        EmojiEntry("😧", "anguished", keywords: ["stunned", "shocked"], category: .smileys),
        EmojiEntry("😦", "frowning", keywords: ["aw", "what"], category: .smileys),
        EmojiEntry("😮", "open_mouth", keywords: ["surprise", "impressed", "wow"], category: .smileys),
        EmojiEntry("😯", "hushed", keywords: ["silence", "speechless", "wow"], category: .smileys),
        EmojiEntry("😲", "astonished", keywords: ["amazed", "gasp", "shocked"], category: .smileys),
        EmojiEntry("😳", "flushed", keywords: ["blush", "embarrassed", "shy", "oops"], category: .smileys),
        EmojiEntry("🤯", "exploding_head", aliases: ["mind_blown", "mindblown"], keywords: ["shocked", "wow", "boom"], category: .smileys),
        EmojiEntry("🥶", "cold_face", aliases: ["freezing"], keywords: ["cold", "ice", "brrr"], category: .smileys),
        EmojiEntry("🥵", "hot_face", keywords: ["heat", "sweating", "spicy"], category: .smileys),
        EmojiEntry("😖", "confounded", keywords: ["frustrated", "ugh"], category: .smileys),
        EmojiEntry("😣", "persevere", keywords: ["struggling", "ugh"], category: .smileys),
        EmojiEntry("😩", "weary", keywords: ["tired", "exhausted", "ugh"], category: .smileys),
        EmojiEntry("😫", "tired_face", keywords: ["upset", "whine", "exhausted"], category: .smileys),
        EmojiEntry("😵", "dizzy_face", keywords: ["spent", "unconscious", "whoa"], category: .smileys),
        EmojiEntry("😵‍💫", "face_with_spiral_eyes", keywords: ["dizzy", "hypnotized", "woah", "confused"], category: .smileys),
        EmojiEntry("🫨", "shaking_face", keywords: ["shock", "earthquake", "vibrate", "nervous"], category: .smileys),
        EmojiEntry("🤢", "nauseated_face", aliases: ["sick"], keywords: ["gross", "yuck", "ew", "green"], category: .smileys),
        EmojiEntry("🤮", "face_vomiting", aliases: ["vomit", "puke"], keywords: ["sick", "gross", "ew"], category: .smileys),
        EmojiEntry("🤧", "sneezing_face", aliases: ["sneeze"], keywords: ["achoo", "sick", "tissue"], category: .smileys),
        EmojiEntry("🤒", "face_with_thermometer", keywords: ["sick", "fever", "ill"], category: .smileys),
        EmojiEntry("🤕", "face_with_head_bandage", keywords: ["hurt", "injured", "ouch"], category: .smileys),
        EmojiEntry("😷", "mask", keywords: ["sick", "ill", "doctor"], category: .smileys),
        EmojiEntry("😇", "innocent", aliases: ["angel"], keywords: ["halo", "good", "blessed"], category: .smileys),
        EmojiEntry("🤠", "face_with_cowboy_hat", aliases: ["cowboy"], keywords: ["yeehaw", "western", "hat"], category: .smileys),
        EmojiEntry("🤑", "money_mouth_face", keywords: ["rich", "money", "dollar"], category: .smileys),
        EmojiEntry("😎", "sunglasses", aliases: ["cool"], keywords: ["chill", "awesome", "shades"], category: .smileys),
        EmojiEntry("🤓", "nerd_face", aliases: ["nerd"], keywords: ["geek", "glasses", "smart"], category: .smileys),
        EmojiEntry("🥸", "disguised_face", aliases: ["disguise"], keywords: ["incognito", "glasses", "mustache"], category: .smileys),
        EmojiEntry("🤡", "clown_face", aliases: ["clown"], keywords: ["silly", "fool", "circus"], category: .smileys),
        EmojiEntry("😈", "smiling_imp", aliases: ["devil"], keywords: ["evil", "horns", "mischievous"], category: .smileys),
        EmojiEntry("👿", "imp", keywords: ["angry", "devil", "horns"], category: .smileys),
        EmojiEntry("👻", "ghost", keywords: ["halloween", "spooky", "boo"], category: .smileys),
        EmojiEntry("💀", "skull", keywords: ["dead", "lmao", "death", "skeleton"], category: .smileys),
        EmojiEntry("☠️", "skull_and_crossbones", keywords: ["danger", "pirate", "poison"], category: .smileys),
        EmojiEntry("👽", "alien", keywords: ["ufo", "space", "extraterrestrial"], category: .smileys),
        EmojiEntry("🤖", "robot_face", aliases: ["robot"], keywords: ["bot", "ai", "tech"], category: .smileys),
        EmojiEntry("💩", "hankey", aliases: ["poop", "shit"], keywords: ["crap", "funny"], category: .smileys),
        EmojiEntry("🙈", "see_no_evil", keywords: ["monkey", "shy", "oops"], category: .smileys),
        EmojiEntry("🙉", "hear_no_evil", keywords: ["monkey", "ignore"], category: .smileys),
        EmojiEntry("🙊", "speak_no_evil", keywords: ["monkey", "oops", "secret"], category: .smileys),
        EmojiEntry("💋", "kiss", keywords: ["lipstick", "love"], category: .smileys),
        EmojiEntry("💌", "love_letter", keywords: ["email", "envelope", "heart"], category: .smileys),
        EmojiEntry("💘", "cupid", keywords: ["love", "heart", "arrow"], category: .smileys),
        EmojiEntry("💝", "gift_heart", keywords: ["love", "ribbon"], category: .smileys),
        EmojiEntry("💖", "sparkling_heart", keywords: ["love", "sparkles"], category: .smileys),
        EmojiEntry("💗", "heartpulse", keywords: ["love", "growing"], category: .smileys),
        EmojiEntry("💓", "heartbeat", keywords: ["love", "pulse"], category: .smileys),
        EmojiEntry("💞", "revolving_hearts", keywords: ["love"], category: .smileys),
        EmojiEntry("💕", "two_hearts", keywords: ["love"], category: .smileys),
        EmojiEntry("❤️‍🔥", "heart_on_fire", keywords: ["love", "passion", "fire"], category: .smileys),
        EmojiEntry("❤️‍🩹", "mending_heart", keywords: ["healing", "recover", "bandage"], category: .smileys),
        EmojiEntry("💔", "broken_heart", keywords: ["sad", "heartbreak"], category: .smileys),
        EmojiEntry("❤️", "heart", aliases: ["red_heart"], keywords: ["love", "like"], category: .smileys),
        EmojiEntry("🩷", "pink_heart", keywords: ["love", "pink"], category: .smileys),
        EmojiEntry("🧡", "orange_heart", keywords: ["love", "orange"], category: .smileys),
        EmojiEntry("💛", "yellow_heart", keywords: ["love", "yellow"], category: .smileys),
        EmojiEntry("💚", "green_heart", keywords: ["love", "green"], category: .smileys),
        EmojiEntry("💙", "blue_heart", keywords: ["love", "blue"], category: .smileys),
        EmojiEntry("🩵", "light_blue_heart", keywords: ["love", "cyan"], category: .smileys),
        EmojiEntry("💜", "purple_heart", keywords: ["love", "purple"], category: .smileys),
        EmojiEntry("🤎", "brown_heart", keywords: ["love", "brown"], category: .smileys),
        EmojiEntry("🖤", "black_heart", keywords: ["love", "black", "dark"], category: .smileys),
        EmojiEntry("🤍", "white_heart", keywords: ["love", "white", "pure"], category: .smileys),
        EmojiEntry("💯", "100", keywords: ["score", "perfect", "agree", "facts", "hundred"], category: .smileys),
        EmojiEntry("💢", "anger", keywords: ["mad", "comic"], category: .smileys),
        EmojiEntry("💥", "boom", aliases: ["collision"], keywords: ["explode", "bang", "impact"], category: .smileys),
        EmojiEntry("💫", "dizzy", keywords: ["star", "sparkle"], category: .smileys),
        EmojiEntry("💦", "sweat_drops", keywords: ["water", "workout", "splash"], category: .smileys),
        EmojiEntry("💨", "dash", keywords: ["wind", "fast", "run", "fart"], category: .smileys),
        EmojiEntry("💬", "speech_balloon", keywords: ["comment", "chat", "message"], category: .smileys),
        EmojiEntry("💭", "thought_balloon", keywords: ["thinking", "idea"], category: .smileys),
        EmojiEntry("💤", "zzz", keywords: ["sleeping", "tired", "nap"], category: .smileys),

        // PEOPLE AND BODY
        EmojiEntry("👋", "wave", keywords: ["hello", "hi", "bye", "hey"], category: .people),
        EmojiEntry("🤚", "raised_back_of_hand", keywords: ["hand", "stop"], category: .people),
        EmojiEntry("🖐️", "raised_hand_with_fingers_splayed", keywords: ["hand", "five"], category: .people),
        EmojiEntry("✋", "hand", aliases: ["raised_hand"], keywords: ["highfive", "stop"], category: .people),
        EmojiEntry("👌", "ok_hand", aliases: ["ok"], keywords: ["perfect", "good", "nice"], category: .people),
        EmojiEntry("🤌", "pinched_fingers", aliases: ["chefs_kiss"], keywords: ["italian", "perfect", "what"], category: .people),
        EmojiEntry("🤏", "pinching_hand", keywords: ["tiny", "small", "little"], category: .people),
        EmojiEntry("✌️", "v", aliases: ["peace"], keywords: ["victory", "two"], category: .people),
        EmojiEntry("🤞", "crossed_fingers", aliases: ["fingers_crossed"], keywords: ["luck", "hope", "wish"], category: .people),
        EmojiEntry("🫰", "hand_with_index_finger_and_thumb_crossed", aliases: ["finger_heart"], keywords: ["money", "snap", "love"], category: .people),
        EmojiEntry("🤟", "i_love_you_hand_sign", aliases: ["love_you_gesture"], keywords: ["ily", "love"], category: .people),
        EmojiEntry("🤘", "the_horns", aliases: ["metal", "rock_on"], keywords: ["rock", "concert"], category: .people),
        EmojiEntry("🤙", "call_me_hand", aliases: ["shaka"], keywords: ["call", "hang_loose", "chill"], category: .people),
        EmojiEntry("👈", "point_left", keywords: ["left", "direction"], category: .people),
        EmojiEntry("👉", "point_right", keywords: ["right", "direction"], category: .people),
        EmojiEntry("👆", "point_up_2", keywords: ["up", "above"], category: .people),
        EmojiEntry("👇", "point_down", keywords: ["down", "below"], category: .people),
        EmojiEntry("☝️", "point_up", keywords: ["up", "one", "idea"], category: .people),
        EmojiEntry("👍", "thumbsup", aliases: ["+1", "thumbs_up"], keywords: ["yes", "approve", "good", "ok", "like"], category: .people),
        EmojiEntry("👎", "thumbsdown", aliases: ["-1", "thumbs_down"], keywords: ["no", "dislike", "bad"], category: .people),
        EmojiEntry("✊", "fist", keywords: ["power", "solidarity"], category: .people),
        EmojiEntry("👊", "facepunch", aliases: ["punch", "fist_bump"], keywords: ["bro", "bump"], category: .people),
        EmojiEntry("👏", "clap", keywords: ["applause", "bravo", "congrats", "praise"], category: .people),
        EmojiEntry("🙌", "raised_hands", aliases: ["hooray"], keywords: ["celebrate", "praise", "yay", "woohoo"], category: .people),
        EmojiEntry("🫶", "heart_hands", keywords: ["love", "appreciate", "thanks"], category: .people),
        EmojiEntry("👐", "open_hands", keywords: ["hug", "open"], category: .people),
        EmojiEntry("🤝", "handshake", keywords: ["deal", "agree", "partner"], category: .people),
        EmojiEntry("🙏", "pray", keywords: ["please", "thanks", "thank_you", "hope", "grateful"], category: .people),
        EmojiEntry("✍️", "writing_hand", keywords: ["write", "note"], category: .people),
        EmojiEntry("💅", "nail_care", keywords: ["sassy", "fabulous", "nails"], category: .people),
        EmojiEntry("💪", "muscle", aliases: ["strong", "flex"], keywords: ["gym", "workout", "bicep", "you_got_this"], category: .people),
        EmojiEntry("🧠", "brain", keywords: ["smart", "think", "mind"], category: .people),
        EmojiEntry("👀", "eyes", keywords: ["look", "watch", "see", "curious", "ooh"], category: .people),
        EmojiEntry("👁️", "eye", keywords: ["look", "see"], category: .people),
        EmojiEntry("🗣️", "speaking_head_in_silhouette", aliases: ["speaking_head"], keywords: ["talk", "shout", "voice"], category: .people),
        EmojiEntry("👤", "bust_in_silhouette", keywords: ["user", "person", "profile"], category: .people),
        EmojiEntry("👥", "busts_in_silhouette", keywords: ["users", "group", "team"], category: .people),
        EmojiEntry("🫂", "people_hugging", keywords: ["hug", "comfort", "support"], category: .people),
        EmojiEntry("👶", "baby", keywords: ["child", "newborn"], category: .people),
        EmojiEntry("👧", "girl", keywords: ["child", "kid"], category: .people),
        EmojiEntry("👦", "boy", keywords: ["child", "kid"], category: .people),
        EmojiEntry("👩", "woman", keywords: ["female", "person"], category: .people),
        EmojiEntry("👨", "man", keywords: ["male", "person"], category: .people),
        EmojiEntry("🤷", "shrug", aliases: ["person_shrugging"], keywords: ["idk", "dunno", "whatever"], category: .people),
        EmojiEntry("🤷‍♂️", "man_shrugging", keywords: ["idk", "shrug"], category: .people),
        EmojiEntry("🤷‍♀️", "woman_shrugging", keywords: ["idk", "shrug"], category: .people),
        EmojiEntry("🤦", "face_palm", aliases: ["facepalm", "person_facepalming"], keywords: ["smh", "doh", "ugh"], category: .people),
        EmojiEntry("🤦‍♂️", "man_facepalming", keywords: ["smh", "facepalm"], category: .people),
        EmojiEntry("🤦‍♀️", "woman_facepalming", keywords: ["smh", "facepalm"], category: .people),
        EmojiEntry("🙆", "ok_woman", aliases: ["person_gesturing_ok"], keywords: ["yes", "ok"], category: .people),
        EmojiEntry("🙅", "no_good", aliases: ["person_gesturing_no"], keywords: ["no", "nope", "stop"], category: .people),
        EmojiEntry("🙋", "raising_hand", keywords: ["me", "question", "volunteer"], category: .people),
        EmojiEntry("🙇", "bow", keywords: ["sorry", "respect", "thanks"], category: .people),
        EmojiEntry("🙎‍♀️", "woman-pouting", aliases: ["woman_pouting"], keywords: ["grimace", "upset", "pout"], category: .people),
        EmojiEntry("🙎‍♂️", "man-pouting", aliases: ["man_pouting"], keywords: ["grimace", "upset", "pout"], category: .people),
        EmojiEntry("🙎", "person_with_pouting_face", keywords: ["grimace", "upset", "pout"], category: .people),
        EmojiEntry("💃", "dancer", aliases: ["woman_dancing"], keywords: ["dance", "party", "fun"], category: .people),
        EmojiEntry("🕺", "man_dancing", keywords: ["dance", "party", "disco"], category: .people),
        EmojiEntry("🏃", "runner", aliases: ["running"], keywords: ["exercise", "jog", "hurry"], category: .people),
        EmojiEntry("🚶", "walking", keywords: ["walk", "stroll"], category: .people),
        EmojiEntry("🧘", "person_in_lotus_position", aliases: ["meditate", "yoga"], keywords: ["zen", "calm", "breathe"], category: .people),
        EmojiEntry("👨‍💻", "male-technologist", aliases: ["man_technologist"], keywords: ["coder", "developer", "laptop", "work"], category: .people),
        EmojiEntry("👩‍💻", "female-technologist", aliases: ["woman_technologist"], keywords: ["coder", "developer", "laptop", "work"], category: .people),
        EmojiEntry("👨‍👩‍👧‍👦", "family", keywords: ["home", "parents", "kids"], category: .people),
        EmojiEntry("💏", "couplekiss", keywords: ["love", "romance"], category: .people),
        EmojiEntry("💑", "couple_with_heart", keywords: ["love", "romance"], category: .people),

        // ANIMALS AND NATURE
        EmojiEntry("🐶", "dog", keywords: ["puppy", "pet", "woof"], category: .animals),
        EmojiEntry("🐱", "cat", keywords: ["kitty", "pet", "meow"], category: .animals),
        EmojiEntry("🐭", "mouse", keywords: ["rodent"], category: .animals),
        EmojiEntry("🐹", "hamster", keywords: ["pet"], category: .animals),
        EmojiEntry("🐰", "rabbit", aliases: ["bunny"], keywords: ["easter", "pet"], category: .animals),
        EmojiEntry("🦊", "fox_face", aliases: ["fox"], keywords: ["animal", "clever"], category: .animals),
        EmojiEntry("🐻", "bear", keywords: ["animal", "grizzly"], category: .animals),
        EmojiEntry("🐼", "panda_face", aliases: ["panda"], keywords: ["bear", "cute"], category: .animals),
        EmojiEntry("🐨", "koala", keywords: ["australia", "cute"], category: .animals),
        EmojiEntry("🐯", "tiger", keywords: ["cat", "wild"], category: .animals),
        EmojiEntry("🦁", "lion_face", aliases: ["lion"], keywords: ["king", "wild"], category: .animals),
        EmojiEntry("🐮", "cow", keywords: ["moo", "farm"], category: .animals),
        EmojiEntry("🐷", "pig", keywords: ["oink", "farm"], category: .animals),
        EmojiEntry("🐸", "frog", keywords: ["ribbit", "kermit"], category: .animals),
        EmojiEntry("🐵", "monkey_face", aliases: ["monkey"], keywords: ["banana", "animal"], category: .animals),
        EmojiEntry("🐔", "chicken", keywords: ["bird", "farm"], category: .animals),
        EmojiEntry("🐧", "penguin", keywords: ["bird", "cold", "linux"], category: .animals),
        EmojiEntry("🐦", "bird", keywords: ["tweet", "fly"], category: .animals),
        EmojiEntry("🐤", "baby_chick", aliases: ["chick"], keywords: ["cute", "bird"], category: .animals),
        EmojiEntry("🦆", "duck", keywords: ["quack", "bird"], category: .animals),
        EmojiEntry("🦅", "eagle", keywords: ["bird", "freedom"], category: .animals),
        EmojiEntry("🦉", "owl", keywords: ["bird", "night", "wise"], category: .animals),
        EmojiEntry("🦇", "bat", keywords: ["halloween", "night"], category: .animals),
        EmojiEntry("🐺", "wolf", keywords: ["animal", "wild"], category: .animals),
        EmojiEntry("🐴", "horse", keywords: ["animal", "ride"], category: .animals),
        EmojiEntry("🦄", "unicorn_face", aliases: ["unicorn"], keywords: ["magic", "fantasy"], category: .animals),
        EmojiEntry("🐝", "bee", aliases: ["honeybee"], keywords: ["bug", "buzz"], category: .animals),
        EmojiEntry("🐛", "bug", keywords: ["insect", "software", "debug"], category: .animals),
        EmojiEntry("🦋", "butterfly", keywords: ["insect", "pretty"], category: .animals),
        EmojiEntry("🐌", "snail", keywords: ["slow"], category: .animals),
        EmojiEntry("🐞", "beetle", aliases: ["ladybug"], keywords: ["bug", "luck"], category: .animals),
        EmojiEntry("🐢", "turtle", keywords: ["slow", "reptile"], category: .animals),
        EmojiEntry("🐍", "snake", keywords: ["python", "reptile"], category: .animals),
        EmojiEntry("🐙", "octopus", keywords: ["sea", "ocean"], category: .animals),
        EmojiEntry("🦈", "shark", keywords: ["ocean", "fish"], category: .animals),
        EmojiEntry("🐳", "whale", keywords: ["ocean", "docker", "sea"], category: .animals),
        EmojiEntry("🐬", "dolphin", keywords: ["ocean", "sea"], category: .animals),
        EmojiEntry("🐟", "fish", keywords: ["sea", "ocean"], category: .animals),
        EmojiEntry("🦩", "flamingo", keywords: ["pink", "bird"], category: .animals),
        EmojiEntry("🐐", "goat", keywords: ["greatest", "animal"], category: .animals),
        EmojiEntry("🦖", "t-rex", aliases: ["t_rex", "dinosaur"], keywords: ["dino"], category: .animals),
        EmojiEntry("🌵", "cactus", keywords: ["desert", "plant"], category: .animals),
        EmojiEntry("🎄", "christmas_tree", keywords: ["holiday", "xmas"], category: .animals),
        EmojiEntry("🌲", "evergreen_tree", keywords: ["nature", "forest", "pine"], category: .animals),
        EmojiEntry("🌴", "palm_tree", keywords: ["beach", "vacation", "tropical"], category: .animals),
        EmojiEntry("🌱", "seedling", keywords: ["plant", "grow", "spring"], category: .animals),
        EmojiEntry("🌿", "herb", keywords: ["leaf", "plant", "nature"], category: .animals),
        EmojiEntry("🍀", "four_leaf_clover", aliases: ["clover"], keywords: ["luck", "irish"], category: .animals),
        EmojiEntry("🍁", "maple_leaf", keywords: ["fall", "autumn", "canada"], category: .animals),
        EmojiEntry("🍂", "fallen_leaf", keywords: ["fall", "autumn"], category: .animals),
        EmojiEntry("💐", "bouquet", keywords: ["flowers", "gift"], category: .animals),
        EmojiEntry("🌹", "rose", keywords: ["flower", "love", "romance"], category: .animals),
        EmojiEntry("🌺", "hibiscus", keywords: ["flower", "tropical"], category: .animals),
        EmojiEntry("🌸", "cherry_blossom", keywords: ["flower", "spring"], category: .animals),
        EmojiEntry("🌼", "blossom", keywords: ["flower", "spring"], category: .animals),
        EmojiEntry("🌻", "sunflower", keywords: ["flower", "summer"], category: .animals),
        EmojiEntry("☀️", "sunny", aliases: ["sun"], keywords: ["weather", "warm", "bright"], category: .animals),
        EmojiEntry("🌤️", "mostly_sunny", keywords: ["weather", "cloud"], category: .animals),
        EmojiEntry("⛅", "partly_sunny", keywords: ["weather", "cloud"], category: .animals),
        EmojiEntry("☁️", "cloud", keywords: ["weather"], category: .animals),
        EmojiEntry("🌧️", "rain_cloud", aliases: ["rain"], keywords: ["weather", "wet"], category: .animals),
        EmojiEntry("⛈️", "thunder_cloud_and_rain", aliases: ["storm"], keywords: ["weather", "lightning"], category: .animals),
        EmojiEntry("⚡", "zap", aliases: ["lightning"], keywords: ["fast", "electric", "energy", "bolt"], category: .animals),
        EmojiEntry("🔥", "fire", aliases: ["lit", "flame"], keywords: ["hot", "awesome", "burn"], category: .animals),
        EmojiEntry("❄️", "snowflake", aliases: ["snow"], keywords: ["winter", "cold", "freeze"], category: .animals),
        EmojiEntry("☃️", "snowman", keywords: ["winter", "snow"], category: .animals),
        EmojiEntry("🌈", "rainbow", keywords: ["color", "pride", "weather"], category: .animals),
        EmojiEntry("🌊", "ocean", aliases: ["water_wave"], keywords: ["sea", "surf", "beach"], category: .animals),
        EmojiEntry("🌙", "crescent_moon", aliases: ["moon"], keywords: ["night", "sleep"], category: .animals),
        EmojiEntry("⭐", "star", keywords: ["favorite", "rating", "night"], category: .animals),
        EmojiEntry("🌟", "star2", aliases: ["glowing_star"], keywords: ["shine", "sparkle"], category: .animals),
        EmojiEntry("✨", "sparkles", keywords: ["shiny", "magic", "clean", "new"], category: .animals),
        EmojiEntry("🌎", "earth_americas", aliases: ["earth", "world"], keywords: ["globe", "planet"], category: .animals),

        // FOOD AND DRINK
        EmojiEntry("🍎", "apple", keywords: ["fruit", "red"], category: .food),
        EmojiEntry("🍊", "tangerine", aliases: ["orange"], keywords: ["fruit", "citrus"], category: .food),
        EmojiEntry("🍋", "lemon", keywords: ["fruit", "sour"], category: .food),
        EmojiEntry("🍌", "banana", keywords: ["fruit"], category: .food),
        EmojiEntry("🍉", "watermelon", keywords: ["fruit", "summer"], category: .food),
        EmojiEntry("🍇", "grapes", keywords: ["fruit", "wine"], category: .food),
        EmojiEntry("🍓", "strawberry", keywords: ["fruit", "berry"], category: .food),
        EmojiEntry("🫐", "blueberries", keywords: ["fruit", "berry"], category: .food),
        EmojiEntry("🍑", "peach", keywords: ["fruit"], category: .food),
        EmojiEntry("🥑", "avocado", keywords: ["guacamole", "toast", "healthy"], category: .food),
        EmojiEntry("🥦", "broccoli", keywords: ["vegetable", "healthy"], category: .food),
        EmojiEntry("🌽", "corn", keywords: ["vegetable", "maize"], category: .food),
        EmojiEntry("🌶️", "hot_pepper", aliases: ["spicy"], keywords: ["chili", "pepper"], category: .food),
        EmojiEntry("🥖", "baguette_bread", aliases: ["bread"], keywords: ["french", "bakery"], category: .food),
        EmojiEntry("🥐", "croissant", keywords: ["breakfast", "french", "pastry"], category: .food),
        EmojiEntry("🥯", "bagel", keywords: ["breakfast", "bread"], category: .food),
        EmojiEntry("🥞", "pancakes", keywords: ["breakfast", "syrup"], category: .food),
        EmojiEntry("🧇", "waffle", keywords: ["breakfast"], category: .food),
        EmojiEntry("🧀", "cheese_wedge", aliases: ["cheese"], keywords: ["dairy"], category: .food),
        EmojiEntry("🥓", "bacon", keywords: ["breakfast", "meat"], category: .food),
        EmojiEntry("🥩", "cut_of_meat", aliases: ["steak"], keywords: ["bbq", "dinner"], category: .food),
        EmojiEntry("🍗", "poultry_leg", aliases: ["chicken_leg"], keywords: ["meat", "dinner"], category: .food),
        EmojiEntry("🍔", "hamburger", aliases: ["burger"], keywords: ["fast_food", "lunch", "dinner"], category: .food),
        EmojiEntry("🍟", "fries", keywords: ["fast_food", "potato"], category: .food),
        EmojiEntry("🍕", "pizza", keywords: ["food", "party", "slice", "dinner"], category: .food),
        EmojiEntry("🌭", "hotdog", keywords: ["fast_food", "bbq"], category: .food),
        EmojiEntry("🥪", "sandwich", keywords: ["lunch"], category: .food),
        EmojiEntry("🌮", "taco", keywords: ["mexican", "tuesday", "dinner"], category: .food),
        EmojiEntry("🌯", "burrito", keywords: ["mexican", "wrap"], category: .food),
        EmojiEntry("🥗", "green_salad", aliases: ["salad"], keywords: ["healthy", "lunch"], category: .food),
        EmojiEntry("🍝", "spaghetti", aliases: ["pasta"], keywords: ["italian", "dinner"], category: .food),
        EmojiEntry("🍜", "ramen", keywords: ["noodles", "soup", "japanese"], category: .food),
        EmojiEntry("🍣", "sushi", keywords: ["japanese", "fish", "dinner"], category: .food),
        EmojiEntry("🥟", "dumpling", keywords: ["asian", "food"], category: .food),
        EmojiEntry("🍿", "popcorn", keywords: ["movie", "drama", "snack"], category: .food),
        EmojiEntry("🍦", "icecream", aliases: ["ice_cream"], keywords: ["dessert", "sweet", "summer"], category: .food),
        EmojiEntry("🍩", "doughnut", aliases: ["donut"], keywords: ["dessert", "sweet", "breakfast"], category: .food),
        EmojiEntry("🍪", "cookie", keywords: ["dessert", "sweet", "snack"], category: .food),
        EmojiEntry("🎂", "birthday", aliases: ["birthday_cake"], keywords: ["cake", "party", "celebration"], category: .food),
        EmojiEntry("🍰", "cake", keywords: ["dessert", "sweet", "birthday"], category: .food),
        EmojiEntry("🧁", "cupcake", keywords: ["dessert", "sweet"], category: .food),
        EmojiEntry("🍫", "chocolate_bar", aliases: ["chocolate"], keywords: ["candy", "sweet"], category: .food),
        EmojiEntry("🍬", "candy", keywords: ["sweet", "halloween"], category: .food),
        EmojiEntry("☕", "coffee", keywords: ["cafe", "espresso", "morning", "caffeine"], category: .food),
        EmojiEntry("🍵", "tea", aliases: ["matcha"], keywords: ["drink", "green"], category: .food),
        EmojiEntry("🧋", "bubble_tea", aliases: ["boba"], keywords: ["drink", "tea"], category: .food),
        EmojiEntry("🥤", "cup_with_straw", aliases: ["soda"], keywords: ["drink"], category: .food),
        EmojiEntry("🍺", "beer", keywords: ["drink", "cheers", "pub"], category: .food),
        EmojiEntry("🍻", "beers", aliases: ["cheers"], keywords: ["drink", "celebrate", "clink"], category: .food),
        EmojiEntry("🥂", "clinking_glasses", aliases: ["champagne_glasses"], keywords: ["cheers", "toast", "celebrate"], category: .food),
        EmojiEntry("🍷", "wine_glass", aliases: ["wine"], keywords: ["drink", "dinner"], category: .food),
        EmojiEntry("🥃", "tumbler_glass", aliases: ["whiskey"], keywords: ["drink", "bourbon"], category: .food),
        EmojiEntry("🍸", "cocktail", aliases: ["martini"], keywords: ["drink", "bar"], category: .food),
        EmojiEntry("🍹", "tropical_drink", keywords: ["vacation", "beach", "drink"], category: .food),
        EmojiEntry("🍾", "champagne", keywords: ["celebrate", "bottle", "party"], category: .food),
        EmojiEntry("🍽️", "knife_fork_plate", aliases: ["dinner"], keywords: ["eat", "restaurant", "meal"], category: .food),

        // TRAVEL AND PLACES
        EmojiEntry("🚗", "car", aliases: ["red_car"], keywords: ["drive", "vehicle", "auto"], category: .travel),
        EmojiEntry("🚕", "taxi", keywords: ["uber", "cab", "ride"], category: .travel),
        EmojiEntry("🚙", "blue_car", aliases: ["suv"], keywords: ["drive", "vehicle"], category: .travel),
        EmojiEntry("🚌", "bus", keywords: ["transit", "commute"], category: .travel),
        EmojiEntry("🚓", "police_car", keywords: ["cop", "siren"], category: .travel),
        EmojiEntry("🚑", "ambulance", keywords: ["emergency", "hospital"], category: .travel),
        EmojiEntry("🚒", "fire_engine", keywords: ["emergency", "fire"], category: .travel),
        EmojiEntry("🚲", "bike", aliases: ["bicycle"], keywords: ["cycle", "exercise"], category: .travel),
        EmojiEntry("🚂", "steam_locomotive", aliases: ["train"], keywords: ["travel", "rail"], category: .travel),
        EmojiEntry("✈️", "airplane", aliases: ["plane", "flight"], keywords: ["travel", "vacation", "fly"], category: .travel),
        EmojiEntry("🚀", "rocket", keywords: ["launch", "ship", "fast", "space", "startup"], category: .travel),
        EmojiEntry("🛸", "flying_saucer", aliases: ["ufo"], keywords: ["alien", "space"], category: .travel),
        EmojiEntry("⛵", "boat", aliases: ["sailboat"], keywords: ["sailing", "sea"], category: .travel),
        EmojiEntry("🚢", "ship", keywords: ["cruise", "boat", "deploy"], category: .travel),
        EmojiEntry("🏠", "house", aliases: ["home"], keywords: ["building", "wfh"], category: .travel),
        EmojiEntry("🏢", "office", keywords: ["building", "work"], category: .travel),
        EmojiEntry("🏥", "hospital", keywords: ["doctor", "medical"], category: .travel),
        EmojiEntry("🏫", "school", keywords: ["education", "study"], category: .travel),
        EmojiEntry("🏨", "hotel", keywords: ["travel", "vacation"], category: .travel),
        EmojiEntry("🏖️", "beach_with_umbrella", aliases: ["beach"], keywords: ["vacation", "summer", "ocean"], category: .travel),
        EmojiEntry("🏔️", "snow_capped_mountain", aliases: ["mountain"], keywords: ["hike", "nature", "ski"], category: .travel),
        EmojiEntry("🏕️", "camping", aliases: ["camp"], keywords: ["tent", "outdoors", "nature"], category: .travel),
        EmojiEntry("🌅", "sunrise", keywords: ["morning", "sun"], category: .travel),
        EmojiEntry("🌇", "city_sunset", aliases: ["sunset"], keywords: ["evening", "dusk"], category: .travel),
        EmojiEntry("🌃", "night_with_stars", keywords: ["city", "night"], category: .travel),
        EmojiEntry("🗺️", "world_map", aliases: ["map"], keywords: ["travel", "geography"], category: .travel),
        EmojiEntry("🧭", "compass", keywords: ["direction", "navigate"], category: .travel),
        EmojiEntry("⛽", "fuelpump", aliases: ["gas"], keywords: ["car", "station"], category: .travel),
        EmojiEntry("🚦", "vertical_traffic_light", aliases: ["traffic_light"], keywords: ["stop", "go"], category: .travel),
        EmojiEntry("🚧", "construction", aliases: ["wip"], keywords: ["work", "building", "warning"], category: .travel),

        // ACTIVITIES
        EmojiEntry("🎉", "tada", aliases: ["party_popper", "party"], keywords: ["celebrate", "congrats", "woohoo", "hooray"], category: .activities),
        EmojiEntry("🎊", "confetti_ball", aliases: ["confetti"], keywords: ["celebrate", "party"], category: .activities),
        EmojiEntry("🎈", "balloon", keywords: ["party", "birthday"], category: .activities),
        EmojiEntry("🎁", "gift", aliases: ["present"], keywords: ["birthday", "christmas", "box"], category: .activities),
        EmojiEntry("🎀", "ribbon", keywords: ["bow", "gift"], category: .activities),
        EmojiEntry("🎆", "fireworks", keywords: ["celebrate", "new_year", "july"], category: .activities),
        EmojiEntry("🎇", "sparkler", keywords: ["celebrate", "night"], category: .activities),
        EmojiEntry("🏆", "trophy", aliases: ["winner", "win"], keywords: ["award", "champion", "first"], category: .activities),
        EmojiEntry("🥇", "first_place_medal", aliases: ["gold_medal"], keywords: ["winner", "1st"], category: .activities),
        EmojiEntry("🥈", "second_place_medal", aliases: ["silver_medal"], keywords: ["2nd"], category: .activities),
        EmojiEntry("🥉", "third_place_medal", aliases: ["bronze_medal"], keywords: ["3rd"], category: .activities),
        EmojiEntry("🏅", "sports_medal", aliases: ["medal"], keywords: ["award", "win"], category: .activities),
        EmojiEntry("⚽", "soccer", keywords: ["sport", "football", "ball"], category: .activities),
        EmojiEntry("🏀", "basketball", keywords: ["sport", "nba", "ball"], category: .activities),
        EmojiEntry("🏈", "football", keywords: ["sport", "nfl", "ball"], category: .activities),
        EmojiEntry("⚾", "baseball", keywords: ["sport", "mlb", "ball"], category: .activities),
        EmojiEntry("🎾", "tennis", keywords: ["sport", "ball"], category: .activities),
        EmojiEntry("🏐", "volleyball", keywords: ["sport", "ball"], category: .activities),
        EmojiEntry("⛳", "golf", keywords: ["sport", "hole"], category: .activities),
        EmojiEntry("⛷️", "skier", aliases: ["ski"], keywords: ["snow", "winter", "mountain"], category: .activities),
        EmojiEntry("🏂", "snowboarder", aliases: ["snowboard"], keywords: ["snow", "winter"], category: .activities),
        EmojiEntry("🏊", "swimmer", aliases: ["swim"], keywords: ["pool", "water"], category: .activities),
        EmojiEntry("🏋️", "weight_lifter", aliases: ["gym"], keywords: ["workout", "fitness"], category: .activities),
        EmojiEntry("🎯", "dart", aliases: ["bullseye", "target"], keywords: ["goal", "accurate", "spot_on"], category: .activities),
        EmojiEntry("🎳", "bowling", keywords: ["game", "strike"], category: .activities),
        EmojiEntry("🎮", "video_game", aliases: ["gaming"], keywords: ["controller", "play"], category: .activities),
        EmojiEntry("🎲", "game_die", aliases: ["dice"], keywords: ["chance", "random", "roll"], category: .activities),
        EmojiEntry("🧩", "jigsaw", aliases: ["puzzle"], keywords: ["piece", "solve"], category: .activities),
        EmojiEntry("🎭", "performing_arts", aliases: ["theater", "drama"], keywords: ["masks"], category: .activities),
        EmojiEntry("🎨", "art", aliases: ["palette"], keywords: ["paint", "design", "creative"], category: .activities),
        EmojiEntry("🎬", "clapper", aliases: ["movie"], keywords: ["film", "action", "cinema"], category: .activities),
        EmojiEntry("🎤", "microphone", aliases: ["mic"], keywords: ["sing", "karaoke", "podcast"], category: .activities),
        EmojiEntry("🎧", "headphones", keywords: ["music", "audio", "listen"], category: .activities),
        EmojiEntry("🎵", "musical_note", aliases: ["music"], keywords: ["song", "tune"], category: .activities),
        EmojiEntry("🎶", "notes", keywords: ["music", "song"], category: .activities),
        EmojiEntry("🎸", "guitar", keywords: ["music", "rock"], category: .activities),
        EmojiEntry("🎹", "musical_keyboard", aliases: ["piano"], keywords: ["music"], category: .activities),
        EmojiEntry("🥁", "drum_with_drumsticks", aliases: ["drum"], keywords: ["music", "drumroll"], category: .activities),
        EmojiEntry("🎟️", "admission_tickets", aliases: ["ticket"], keywords: ["event", "concert", "movie"], category: .activities),

        // OBJECTS
        EmojiEntry("📱", "iphone", aliases: ["phone", "mobile"], keywords: ["smartphone", "call", "text"], category: .objects),
        EmojiEntry("💻", "computer", aliases: ["laptop", "macbook"], keywords: ["tech", "work", "code"], category: .objects),
        EmojiEntry("⌨️", "keyboard", keywords: ["type", "computer"], category: .objects),
        EmojiEntry("🖥️", "desktop_computer", aliases: ["desktop"], keywords: ["monitor", "screen"], category: .objects),
        EmojiEntry("📷", "camera", keywords: ["photo", "picture"], category: .objects),
        EmojiEntry("📹", "video_camera", keywords: ["film", "record"], category: .objects),
        EmojiEntry("📺", "tv", keywords: ["watch", "show", "television"], category: .objects),
        EmojiEntry("🔋", "battery", keywords: ["power", "charge"], category: .objects),
        EmojiEntry("🔌", "electric_plug", aliases: ["plug"], keywords: ["power", "charge"], category: .objects),
        EmojiEntry("💡", "bulb", aliases: ["lightbulb", "idea"], keywords: ["bright", "smart", "tip"], category: .objects),
        EmojiEntry("🔦", "flashlight", keywords: ["light", "dark"], category: .objects),
        EmojiEntry("🕯️", "candle", keywords: ["light", "cozy"], category: .objects),
        EmojiEntry("💵", "dollar", aliases: ["cash"], keywords: ["money", "bill"], category: .objects),
        EmojiEntry("💰", "moneybag", aliases: ["money_bag", "money"], keywords: ["rich", "cash", "pay"], category: .objects),
        EmojiEntry("💸", "money_with_wings", keywords: ["spend", "expensive", "pay"], category: .objects),
        EmojiEntry("💳", "credit_card", keywords: ["pay", "buy", "shopping"], category: .objects),
        EmojiEntry("💎", "gem", aliases: ["diamond"], keywords: ["jewel", "precious", "nice"], category: .objects),
        EmojiEntry("📦", "package", aliases: ["box"], keywords: ["shipping", "delivery", "amazon"], category: .objects),
        EmojiEntry("📧", "e-mail", aliases: ["email"], keywords: ["mail", "inbox"], category: .objects),
        EmojiEntry("📩", "envelope_with_arrow", aliases: ["mail"], keywords: ["email", "send"], category: .objects),
        EmojiEntry("📝", "memo", aliases: ["note", "pencil"], keywords: ["write", "list", "todo"], category: .objects),
        EmojiEntry("📅", "date", aliases: ["calendar"], keywords: ["schedule", "meeting", "event"], category: .objects),
        EmojiEntry("📌", "pushpin", aliases: ["pin"], keywords: ["location", "save", "important"], category: .objects),
        EmojiEntry("📍", "round_pushpin", aliases: ["location"], keywords: ["map", "pin"], category: .objects),
        EmojiEntry("📎", "paperclip", keywords: ["attach", "file"], category: .objects),
        EmojiEntry("✂️", "scissors", keywords: ["cut"], category: .objects),
        EmojiEntry("📚", "books", keywords: ["read", "study", "library"], category: .objects),
        EmojiEntry("📖", "book", keywords: ["read", "open_book"], category: .objects),
        EmojiEntry("🔍", "mag", aliases: ["search", "magnifying_glass"], keywords: ["find", "look", "zoom"], category: .objects),
        EmojiEntry("🔒", "lock", keywords: ["secure", "private", "encrypted"], category: .objects),
        EmojiEntry("🔓", "unlock", keywords: ["open", "security"], category: .objects),
        EmojiEntry("🔑", "key", keywords: ["password", "lock", "important"], category: .objects),
        EmojiEntry("🔨", "hammer", keywords: ["tool", "build", "fix"], category: .objects),
        EmojiEntry("🔧", "wrench", keywords: ["tool", "fix", "settings"], category: .objects),
        EmojiEntry("⚙️", "gear", aliases: ["settings"], keywords: ["config", "tool"], category: .objects),
        EmojiEntry("🧪", "test_tube", aliases: ["experiment"], keywords: ["science", "lab"], category: .objects),
        EmojiEntry("💊", "pill", keywords: ["medicine", "health", "sick"], category: .objects),
        EmojiEntry("🩹", "adhesive_bandage", aliases: ["bandage"], keywords: ["fix", "heal", "ouch"], category: .objects),
        EmojiEntry("⏰", "alarm_clock", aliases: ["alarm"], keywords: ["wake", "time", "morning"], category: .objects),
        EmojiEntry("⏱️", "stopwatch", aliases: ["timer"], keywords: ["time", "fast"], category: .objects),
        EmojiEntry("⏳", "hourglass_flowing_sand", aliases: ["hourglass"], keywords: ["wait", "loading", "time"], category: .objects),
        EmojiEntry("🔔", "bell", keywords: ["notification", "alert", "ring"], category: .objects),
        EmojiEntry("🔕", "no_bell", aliases: ["mute"], keywords: ["silent", "quiet"], category: .objects),
        EmojiEntry("📣", "mega", aliases: ["megaphone"], keywords: ["announce", "news", "shout"], category: .objects),
        EmojiEntry("📢", "loudspeaker", keywords: ["announce", "broadcast"], category: .objects),
        EmojiEntry("🗑️", "wastebasket", aliases: ["trash"], keywords: ["delete", "garbage", "bin"], category: .objects),
        EmojiEntry("🛒", "shopping_trolley", aliases: ["shopping_cart", "cart"], keywords: ["buy", "groceries", "store"], category: .objects),
        EmojiEntry("🕶️", "dark_sunglasses", keywords: ["cool", "shades"], category: .objects),
        EmojiEntry("👑", "crown", keywords: ["king", "queen", "boss", "royal"], category: .objects),
        EmojiEntry("🎩", "tophat", keywords: ["fancy", "magic"], category: .objects),
        EmojiEntry("🧢", "billed_cap", aliases: ["cap"], keywords: ["hat", "no_cap"], category: .objects),
        EmojiEntry("👟", "athletic_shoe", aliases: ["sneaker"], keywords: ["run", "shoe"], category: .objects),
        EmojiEntry("☂️", "umbrella", keywords: ["rain", "weather"], category: .objects),

        // SYMBOLS
        EmojiEntry("✅", "white_check_mark", aliases: ["check", "checkmark", "done"], keywords: ["yes", "ok", "complete", "green"], category: .symbols),
        EmojiEntry("☑️", "ballot_box_with_check", keywords: ["check", "done", "vote"], category: .symbols),
        EmojiEntry("✔️", "heavy_check_mark", keywords: ["check", "yes", "ok"], category: .symbols),
        EmojiEntry("❌", "x", aliases: ["cross_mark", "no"], keywords: ["cancel", "wrong", "delete", "error"], category: .symbols),
        EmojiEntry("❎", "negative_squared_cross_mark", keywords: ["no", "cancel"], category: .symbols),
        EmojiEntry("➕", "heavy_plus_sign", aliases: ["plus"], keywords: ["add", "more"], category: .symbols),
        EmojiEntry("➖", "heavy_minus_sign", aliases: ["minus"], keywords: ["subtract", "remove"], category: .symbols),
        EmojiEntry("❓", "question", keywords: ["what", "confused", "ask"], category: .symbols),
        EmojiEntry("❔", "grey_question", keywords: ["what", "ask"], category: .symbols),
        EmojiEntry("❗", "exclamation", aliases: ["heavy_exclamation_mark"], keywords: ["important", "alert", "bang"], category: .symbols),
        EmojiEntry("‼️", "bangbang", keywords: ["important", "urgent", "wow"], category: .symbols),
        EmojiEntry("⁉️", "interrobang", keywords: ["what", "surprise"], category: .symbols),
        EmojiEntry("⚠️", "warning", keywords: ["caution", "alert", "danger"], category: .symbols),
        EmojiEntry("🚫", "no_entry_sign", aliases: ["prohibited", "nope"], keywords: ["stop", "forbidden", "ban"], category: .symbols),
        EmojiEntry("⛔", "no_entry", keywords: ["stop", "blocked"], category: .symbols),
        EmojiEntry("🛑", "octagonal_sign", aliases: ["stop_sign", "stop"], keywords: ["halt"], category: .symbols),
        EmojiEntry("🆘", "sos", keywords: ["help", "emergency"], category: .symbols),
        EmojiEntry("🆕", "new", keywords: ["fresh", "launch"], category: .symbols),
        EmojiEntry("🆓", "free", keywords: ["gratis"], category: .symbols),
        EmojiEntry("🆗", "ok_button", keywords: ["yes", "agree"], category: .symbols),
        EmojiEntry("🆙", "up", keywords: ["level_up"], category: .symbols),
        EmojiEntry("🆒", "cool_button", keywords: ["awesome"], category: .symbols),
        EmojiEntry("🔄", "arrows_counterclockwise", aliases: ["refresh", "sync"], keywords: ["reload", "repeat"], category: .symbols),
        EmojiEntry("♻️", "recycle", keywords: ["green", "eco", "reuse"], category: .symbols),
        EmojiEntry("♾️", "infinity", keywords: ["forever", "loop"], category: .symbols),
        EmojiEntry("➡️", "arrow_right", keywords: ["next", "direction"], category: .symbols),
        EmojiEntry("⬅️", "arrow_left", keywords: ["back", "direction"], category: .symbols),
        EmojiEntry("⬆️", "arrow_up", keywords: ["up", "direction"], category: .symbols),
        EmojiEntry("⬇️", "arrow_down", keywords: ["down", "direction"], category: .symbols),
        EmojiEntry("↗️", "arrow_upper_right", keywords: ["up", "growth"], category: .symbols),
        EmojiEntry("🔴", "red_circle", keywords: ["dot", "red", "live"], category: .symbols),
        EmojiEntry("🟠", "large_orange_circle", aliases: ["orange_circle"], keywords: ["dot", "orange"], category: .symbols),
        EmojiEntry("🟡", "large_yellow_circle", aliases: ["yellow_circle"], keywords: ["dot", "yellow"], category: .symbols),
        EmojiEntry("🟢", "large_green_circle", aliases: ["green_circle"], keywords: ["dot", "green", "online"], category: .symbols),
        EmojiEntry("🔵", "large_blue_circle", aliases: ["blue_circle"], keywords: ["dot", "blue"], category: .symbols),
        EmojiEntry("🟣", "large_purple_circle", aliases: ["purple_circle"], keywords: ["dot", "purple"], category: .symbols),
        EmojiEntry("⚫", "black_circle", keywords: ["dot", "black"], category: .symbols),
        EmojiEntry("⚪", "white_circle", keywords: ["dot", "white"], category: .symbols),
        EmojiEntry("🔊", "loud_sound", keywords: ["volume", "audio"], category: .symbols),
        EmojiEntry("🔇", "mute_speaker", keywords: ["silent", "quiet"], category: .symbols),
        EmojiEntry("▶️", "arrow_forward", aliases: ["play"], keywords: ["start", "video"], category: .symbols),
        EmojiEntry("⏸️", "double_vertical_bar", aliases: ["pause"], keywords: ["hold"], category: .symbols),
        EmojiEntry("#️⃣", "hash", keywords: ["number", "pound"], category: .symbols),
        EmojiEntry("1️⃣", "one", keywords: ["1", "number"], category: .symbols),
        EmojiEntry("2️⃣", "two", keywords: ["2", "number"], category: .symbols),
        EmojiEntry("3️⃣", "three", keywords: ["3", "number"], category: .symbols),

        // FLAGS
        EmojiEntry("🏁", "checkered_flag", keywords: ["finish", "race", "done"], category: .flags),
        EmojiEntry("🚩", "triangular_flag_on_post", aliases: ["red_flag"], keywords: ["warning", "milestone"], category: .flags),
        EmojiEntry("🏳️", "waving_white_flag", aliases: ["white_flag"], keywords: ["surrender", "peace"], category: .flags),
        EmojiEntry("🏳️‍🌈", "rainbow-flag", aliases: ["rainbow_flag", "pride"], keywords: ["lgbtq"], category: .flags),
        EmojiEntry("🏴‍☠️", "pirate_flag", keywords: ["pirate", "skull"], category: .flags),
        EmojiEntry("🇺🇸", "us", aliases: ["flag-us", "usa"], keywords: ["america", "united_states"], category: .flags),
        EmojiEntry("🇨🇦", "flag-ca", aliases: ["canada"], keywords: ["north_america"], category: .flags),
        EmojiEntry("🇲🇽", "flag-mx", aliases: ["mexico"], keywords: ["north_america"], category: .flags),
        EmojiEntry("🇬🇧", "uk", aliases: ["gb", "flag-gb"], keywords: ["britain", "england"], category: .flags),
        EmojiEntry("🇫🇷", "fr", aliases: ["flag-fr", "france"], keywords: ["europe", "paris"], category: .flags),
        EmojiEntry("🇩🇪", "de", aliases: ["flag-de", "germany"], keywords: ["europe"], category: .flags),
        EmojiEntry("🇮🇹", "it", aliases: ["flag-it", "italy"], keywords: ["europe"], category: .flags),
        EmojiEntry("🇪🇸", "es", aliases: ["flag-es", "spain"], keywords: ["europe"], category: .flags),
        EmojiEntry("🇯🇵", "jp", aliases: ["flag-jp", "japan"], keywords: ["asia"], category: .flags),
        EmojiEntry("🇰🇷", "kr", aliases: ["flag-kr", "korea"], keywords: ["asia"], category: .flags),
        EmojiEntry("🇦🇺", "flag-au", aliases: ["australia"], keywords: ["oceania"], category: .flags),
        EmojiEntry("🇧🇷", "flag-br", aliases: ["brazil"], keywords: ["south_america"], category: .flags),
        EmojiEntry("🇮🇳", "flag-in", aliases: ["india"], keywords: ["asia"], category: .flags),
        EmojiEntry("🇨🇳", "cn", aliases: ["flag-cn", "china"], keywords: ["asia"], category: .flags),
    ]
}
