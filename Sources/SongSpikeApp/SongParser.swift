import Foundation

/// Build 9: the song Gemma writes, parsed out of its raw text output.
/// Pure value type — the parser below is unit-tested on the host
/// (Tests/SongParserTests.swift) because Gemma's formatting discipline
/// is the one part of the writing step that can be verified without a
/// device.
struct WrittenSong: Sendable, Equatable {
    var title: String
    /// ACE-Step style caption / tags (the field generation consumes).
    var caption: String
    /// Lyrics in ACE-Step format with [Section] markers.
    var lyrics: String
}

/// Defensive parser for Gemma's structured song output.
///
/// The prompt asks for exactly:
///
///     TITLE: <title>
///     STYLE: <comma-separated style tags>
///     LYRICS:
///     [Intro]
///     ...
///
/// Real model output drifts: markdown bold around the labels, code
/// fences, a preamble sentence, "Caption:" instead of "Style:",
/// lowercase labels. All of that is tolerated by the strict pass.
/// What the strict pass does NOT tolerate is a missing piece — a
/// song without a title, without a style, or whose lyrics carry
/// no [Section] marker is rejected (nil), so the caller can retry
/// once with a repair prompt instead of feeding garbage to
/// ACE-Step.
///
/// Build 19: a SALVAGE pass runs when the strict pass rejects.
/// André's first 270M run (Build 18, 2026-12-12) died exactly
/// here — the model loaded and generated fine, then its answer
/// "could not be read as a song": a 270M rarely holds the full
/// TITLE:/STYLE:/LYRICS: contract (labels drift or vanish, the
/// LYRICS: header goes missing, sections arrive unmarked). The
/// salvage pass accepts the looser shapes a small model actually
/// emits — more label spellings and separators, a title on its
/// own first line, lyrics with no LYRICS: header and no section
/// markers — and falls back to the picked style's own caption
/// tags when no STYLE line survives. It still refuses output
/// with no findable title or too little lyric text: genuinely
/// empty or song-free output fails, with the raw text preserved
/// by the caller as the evidence.
/// End-of-turn stop guard for the writing tier.
///
/// Gemma 3's chat template ends the model's turn with
/// `<end_of_turn>` (token 106), but the tokenizer registers only
/// `<eos>` (token 1) as its default stop, and the downloaded
/// bundle carries no generation_config.json to add 106 — so
/// nothing in the stack stops generation at the end of the
/// song. Observed 2026-12-17 (Build 30 diagnostics): after
/// "[Outro]" the model emitted `<end_of_turn>` and then junk
/// tokens and hundreds of further `<end_of_turn>`s until the
/// 900-token cap. That tail is not just cosmetic — it is
/// minutes of full-load GPU work heating the phone before the
/// engine phase even starts.
///
/// The songwriter checks the accumulated stream against these
/// markers after every chunk and breaks out (breaking cancels
/// the generation task in mlx-swift-lm's ChatSession), and the
/// parser truncates at the same markers as a second line of
/// defence. Checking the ACCUMULATED text, not the chunk, means
/// a marker split across chunk boundaries is still caught the
/// moment it completes. Deliberately NOT fixed by adding
/// generation_config.json to the download catalogue: that is a
/// catalogue change on existing installs for a problem a
/// stream guard solves with no download-state risk.
enum WritingStopGuard {

    /// Turn-boundary markers that can never legitimately appear
    /// inside a song. Earliest occurrence wins.
    static let markers = ["<end_of_turn>", "<start_of_turn>", "<eos>"]

    /// The text up to the first stop marker, and whether one
    /// was found. No marker: the input, unchanged.
    static func truncated(_ text: String) -> (text: String, stopped: Bool) {
        var cut: String.Index?
        for marker in markers {
            if let range = text.range(of: marker),
               cut == nil || range.lowerBound < cut! {
                cut = range.lowerBound
            }
        }
        guard let cut else { return (text, false) }
        return (String(text[..<cut]), true)
    }
}

enum SongParser {

    static func parse(_ raw: String, fallbackCaption: String? = nil) -> WrittenSong? {
        // Anything from the first turn-boundary marker on is
        // post-song garbage (see WritingStopGuard) — it must
        // never reach the lyrics, even if the stream guard was
        // bypassed.
        let raw = WritingStopGuard.truncated(raw).text
        if let strict = parseStrict(raw) { return strict }
        return salvage(raw, fallbackCaption: fallbackCaption)
    }

    private static func parseStrict(_ raw: String) -> WrittenSong? {
        // Strip code fences and normalise line endings.
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        text = text.replacingOccurrences(of: "```", with: "")

        var title: String?
        var caption: String?
        var lyricsLines: [String] = []
        var inLyrics = false

        for rawLine in text.components(separatedBy: "\n") {
            // Labels may arrive as "**TITLE:**", "## Title —", etc.
            let cleaned = rawLine
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "__", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "#> \t"))
            let lower = cleaned.lowercased()

            if inLyrics {
                lyricsLines.append(rawLine)
                continue
            }
            if lower.hasPrefix("lyrics:") || lower == "lyrics" {
                inLyrics = true
                // Lyrics may start on the same line after the label.
                let rest = String(cleaned.dropFirst("lyrics:".count))
                    .trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty { lyricsLines.append(rest) }
                continue
            }
            if title == nil, let value = labelledValue(cleaned, labels: ["title"]) {
                title = value
                continue
            }
            if caption == nil,
               let value = labelledValue(cleaned, labels: ["style", "caption", "tags", "style/tags", "style / tags"]) {
                caption = value
                continue
            }
        }

        guard let rawTitle = title, let rawCaption = caption else { return nil }
        let cleanTitle = rawTitle
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“” "))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCaption = rawCaption.trimmingCharacters(in: .whitespacesAndNewlines)
        let lyrics = lyricsLines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !cleanTitle.isEmpty, cleanTitle.count <= 120 else { return nil }
        guard cleanCaption.count >= 10 else { return nil }
        // Build 12 (P1 lyric hygiene): the lyrics are cleaned
        // BEFORE the guards, so what is measured is what is sung —
        // markdown artefacts stripped, section markers
        // canonicalised, duplicates collapsed, length capped at
        // what 60 s can actually sing (Claude P4).
        let cleanedLyrics = Self.cleanLyrics(lyrics)
        // Lyrics must carry at least one [Section] marker and be more
        // than a stub — ACE-Step sings what it is given.
        guard cleanedLyrics.count >= 40,
              cleanedLyrics.range(of: #"\[.+?\]"#, options: .regularExpression) != nil
        else { return nil }

        return WrittenSong(
            title: cleanTitle,
            caption: cleanCaption,
            lyrics: cleanedLyrics)
    }

    // MARK: - Salvage pass (Build 19)

    /// The looser second pass for small-model output. Every rule
    /// here answers a concrete 270M drift shape; the guards at
    /// the end are what keep "salvage" from becoming "accept
    /// anything": a findable title and at least three real lyric
    /// lines totalling ≥ 40 cleaned characters are still
    /// required, so an apology, an empty answer or a format
    /// lecture still fails — and the caller keeps the raw text
    /// as the failure's evidence.
    private static func salvage(_ raw: String, fallbackCaption: String?) -> WrittenSong? {
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        text = text.replacingOccurrences(of: "```", with: "")
        let lines = text.components(separatedBy: "\n")

        // The same label cleaning the strict pass applies.
        func cleaned(_ line: String) -> String {
            line.replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "__", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "#> \t"))
        }

        var title: String?
        var titleIndex: Int?
        var caption: String?
        var captionIndex: Int?
        var lyricsIndex: Int?

        for (index, rawLine) in lines.enumerated() {
            let line = cleaned(rawLine)
            let lower = line.lowercased()
            if lyricsIndex == nil,
               lower.hasPrefix("lyrics:") || lower == "lyrics" {
                lyricsIndex = index
                continue
            }
            if title == nil,
               let value = labelledValueLoose(line, labels: ["title", "song title"]) {
                title = value
                titleIndex = index
                continue
            }
            // "TITLE:" alone on its line, value on the next
            // non-empty line — a small-model habit.
            if title == nil,
               ["title:", "title", "song title:", "song title"].contains(lower) {
                if let nextIndex = lines[(index + 1)...].firstIndex(where: {
                    !cleaned($0).isEmpty
                }) {
                    title = cleaned(lines[nextIndex])
                    titleIndex = nextIndex
                }
                continue
            }
            if caption == nil,
               let value = labelledValue(line, labels: [
                   "style", "caption", "tags", "style/tags", "style / tags",
                   "genre", "style tags",
               ]) {
                caption = value
                captionIndex = index
                continue
            }
            if caption == nil,
               ["style:", "style", "caption:", "caption",
                "genre:", "genre", "tags:", "tags"].contains(lower) {
                if let nextIndex = lines[(index + 1)...].firstIndex(where: {
                    !cleaned($0).isEmpty
                }) {
                    caption = cleaned(lines[nextIndex])
                    captionIndex = nextIndex
                }
                continue
            }
        }

        // Title, second chance: a markdown heading, or the first
        // content line standing alone as the title (no label at
        // all — the commonest 270M shape).
        if title == nil {
            for (index, rawLine) in lines.enumerated() {
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                // A chatty preamble line ("Here is your song!")
                // is not a title — keep looking past it.
                let lowered = trimmed.lowercased()
                if lowered.hasPrefix("here is") || lowered.hasPrefix("here's")
                    || lowered.hasPrefix("this is") {
                    continue
                }
                if trimmed.hasPrefix("#") {
                    let heading = trimmed.trimmingCharacters(
                        in: CharacterSet(charactersIn: "# \t"))
                    if !heading.isEmpty, heading.count <= 80 {
                        title = heading
                        titleIndex = index
                    }
                } else if trimmed.count <= 80,
                          !trimmed.hasSuffix(":"),
                          canonicalMarker(trimmed) == nil,
                          !trimmed.hasPrefix("[") {
                    let following = lines[(index + 1)...].filter {
                        !cleaned($0).isEmpty
                    }
                    if following.count >= 3 {
                        title = trimmed
                        titleIndex = index
                    }
                }
                break
            }
        }

        guard let foundTitle = title else { return nil }
        let cleanTitle = foundTitle
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“” "))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, cleanTitle.count <= 120 else { return nil }

        // Caption: a surviving STYLE-ish line, else the picked
        // style's own tags (the songwriter passes them) — the
        // caption ACE-Step performs is then the style the user
        // actually chose, never an invention.
        let cleanCaption: String
        if let caption, caption.trimmingCharacters(in: .whitespaces).count >= 10 {
            cleanCaption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let fallbackCaption,
                  !fallbackCaption.trimmingCharacters(in: .whitespaces).isEmpty {
            cleanCaption = fallbackCaption.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            return nil
        }

        // Lyrics body: after the LYRICS: header when there is
        // one; otherwise everything after the later of the title
        // / caption lines (the header block), so a preamble or
        // the labels themselves are never sung.
        let bodyLines: [String]
        if let lyricsIndex {
            bodyLines = Array(lines[(lyricsIndex + 1)...])
        } else {
            let headerEnd = max(titleIndex ?? -1, captionIndex ?? -1)
            bodyLines = headerEnd >= 0
                ? Array(lines[(headerEnd + 1)...])
                : lines
        }
        var cleanedLyrics = Self.cleanLyrics(bodyLines.joined(separator: "\n"))
        // No section markers survived (or none were written):
        // the lines still sing — ACE-Step takes a single Verse.
        if cleanedLyrics.range(of: #"\[.+?\]"#, options: .regularExpression) == nil {
            cleanedLyrics = "[Verse]\n" + cleanedLyrics
        }
        let lyricLineCount = cleanedLyrics.components(separatedBy: "\n")
            .filter { canonicalMarker($0) == nil && !$0.isEmpty }
            .count
        guard cleanedLyrics.count >= 40, lyricLineCount >= 3 else { return nil }

        return WrittenSong(
            title: cleanTitle,
            caption: cleanCaption,
            lyrics: cleanedLyrics)
    }

    /// `labelledValue` with the separators a small model drifts
    /// to: "Title — X", "Title – X", "Title - X", "Title = X"
    /// alongside the colon form.
    private static func labelledValueLoose(_ line: String, labels: [String]) -> String? {
        if let value = labelledValue(line, labels: labels) { return value }
        let lower = line.lowercased()
        for label in labels {
            for separator in [" — ", " – ", " - ", " = "] {
                if lower.hasPrefix(label + separator) {
                    let value = String(line.dropFirst(label.count + separator.count))
                        .trimmingCharacters(in: .whitespaces)
                    return value.isEmpty ? nil : value
                }
            }
        }
        return nil
    }

    // MARK: - Lyric hygiene (Build 12)

    /// Canonical spellings for the section markers ACE-Step
    /// understands; anything else in brackets is left alone.
    private static let sectionNames: [String: String] = [
        "intro": "Intro", "verse": "Verse", "chorus": "Chorus",
        "bridge": "Bridge", "outro": "Outro", "hook": "Hook",
        "refrain": "Refrain", "pre-chorus": "Pre-Chorus",
        "prechorus": "Pre-Chorus",
    ]

    /// Cleans raw lyric lines for performance and display:
    /// - strips markdown emphasis (`**`, `__`), heading/quote/
    ///   list prefixes and separator lines — Gemma's markdown
    ///   habits must not be SUNG (Claude P4 / synthesis P1.13);
    /// - canonicalises section markers: `Verse 2`, `(Chorus)`,
    ///   `**[Chorus]**` all become `[Chorus]` / `[Verse 2]`;
    /// - collapses CONSECUTIVE duplicate markers (a doubled
    ///   `[Chorus]` header is a common 1B artefact);
    /// - caps the result at 24 sung lines, cutting at a section
    ///   boundary — the prompt template now asks for ~14 lines,
    ///   and this is the safety net when the model writes long.
    static func cleanLyrics(_ raw: String) -> String {
        var out: [String] = []
        var lastMarker: String?
        var sungLines = 0
        for rawLine in raw.components(separatedBy: "\n") {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            line = line.replacingOccurrences(of: "**", with: "")
            line = line.replacingOccurrences(of: "__", with: "")
            // Separator / rule lines carry no lyric.
            if line.isEmpty || line.allSatisfy({ "-=*_~ ".contains($0) }) {
                continue
            }
            if let marker = canonicalMarker(line) {
                if marker == lastMarker { continue }
                lastMarker = marker
                out.append(marker)
                continue
            }
            // Heading / quote / list prefixes on lyric lines.
            line = line.trimmingCharacters(in: CharacterSet(charactersIn: "#> \t"))
            if line.hasPrefix("- ") || line.hasPrefix("• ") {
                line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            if line.isEmpty { continue }
            sungLines += 1
            if sungLines > 24 {
                // Past the cap: drop this line and any later
                // section that would start a new block — the cut
                // lands on the section boundary already emitted.
                continue
            }
            lastMarker = nil
            out.append(line)
        }
        // A trailing marker with nothing under it sings nothing.
        while let last = out.last, canonicalMarker(last) != nil, out.count > 1 {
            out.removeLast()
        }
        return out.joined(separator: "\n")
    }

    /// "[chorus]", "Verse 2", "(Bridge)", "CHORUS:" → the
    /// canonical "[Chorus]" form; nil when the line is not a
    /// bare section marker.
    private static func canonicalMarker(_ line: String) -> String? {
        var text = line.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]():. \t"))
        var number = ""
        if let match = text.range(of: #"\s+(\d+)$"#, options: .regularExpression) {
            number = " " + text[match].trimmingCharacters(in: .whitespaces)
            text = String(text[..<match.lowerBound])
        }
        guard let name = sectionNames[text] else { return nil }
        return "[\(name)\(number)]"
    }

    /// "Title: Storm Daughter" → "Storm Daughter" when the line's
    /// label matches one of `labels` (case-insensitive). A trailing
    /// colon inside the label itself ("Style / tags:") is handled by
    /// the caller passing both spellings.
    private static func labelledValue(_ line: String, labels: [String]) -> String? {
        let lower = line.lowercased()
        for label in labels {
            if lower.hasPrefix(label + ":") {
                let value = String(line.dropFirst(label.count + 1))
                    .trimmingCharacters(in: .whitespaces)
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }
}

/// Build 9: the fixed internal writing brief. The persona preset is
/// Astrid Storm's Viking rock register (the FIRST-RUN sheet's world);
/// per-tap variation comes from a rotating mood + theme seed and the
/// sampling temperature, never from anything the user types or picks.
enum GemmaPersona {

    static let instructions = """
        You are the songwriter for Astrid Storm, a fictional Viking rock \
        artist: female-fronted symphonic heavy metal, gritty alto vocals, \
        Norse storms, the sea, ravens, hammers, winter and honour. Every \
        song you write is performed by a music engine that reads a style \
        caption and structured lyrics — write ONLY in the exact output \
        format you are asked for, with no explanations and no extra text.
        """

    static let moods = [
        "triumphant and anthemic", "stormy and defiant", "melancholic and wintry",
        "wild and joyful", "dark and ominous", "tender, then explosive",
        "vengeful and proud", "hopeful after a long defeat",
    ]

    static let themes = [
        "a shieldmaiden sailing into a storm to rescue her brother",
        "the last lighthouse keeper on a frozen coast",
        "a raven that carries messages between two lovers at war",
        "an exiled queen forging a new crown from her old one",
        "sailors singing a drowned king back from the deep",
        "a blacksmith's daughter who out-sings the thunder",
        "the night before a battle nobody wanted",
        "a wolf that guards the village that once hunted it",
        "a storm that falls in love with a mountain",
        "sisters divided by two kingdoms, reunited by one song",
        "an old warrior teaching her granddaughter the war songs",
        "the first thaw after a hundred-year winter",
    ]

    /// Builds the user prompt for one tap. `variation` rotates the
    /// mood/theme pairing so consecutive taps write different songs.
    static func prompt(variation: Int) -> String {
        let mood = moods[abs(variation) % moods.count]
        let theme = themes[abs(variation * 5 + 3) % themes.count]
        return """
            Write ONE brand-new song for Astrid Storm.
            Mood: \(mood).
            Theme: \(theme).
            The song is performed at 60 seconds, so the lyrics must be \
            SHORT — about 14 sung lines in total. Every line gets sung, \
            so make each one count; a longer lyric is rushed or cut off.

            Output EXACTLY this format and nothing else:

            TITLE: <a short, striking song title>
            STYLE: <comma-separated style tags for the music engine: vocal \
            type, genre, instruments, mood, tempo like 148 bpm, key like D minor>
            LYRICS:
            [Intro]
            <one short line>
            [Verse]
            <four short lines>
            [Chorus]
            <four short lines, anthemic and repeatable>
            [Verse]
            <four short lines>
            [Chorus]
            <the chorus again>
            [Outro]
            <one closing line>
            """
    }

    /// The one repair attempt: same song request, format enforced.
    static let repairPrompt = """
        Your previous answer could not be read by the music engine. \
        Answer again with ONLY the exact format — no explanations, no \
        markdown, no text before TITLE: — like this:

        TITLE: <title>
        STYLE: <comma-separated style tags>
        LYRICS:
        [Intro]
        <lines>
        [Verse]
        <lines>
        [Chorus]
        <lines>
        """

    // Build 20: Build 19's small-tier contract (simpleInstructions /
    // simpleRepairPrompt, for the 270M) was removed with the 270M —
    // every device writes with the 1B against the contract above.
}

/// Build 10: the ONE choice Create-a-Song asks for. Tapping a style
/// runs the whole chain (write → unload → perform → play) with no
/// further questions. "Viking Metal" is the original Astrid Storm
/// preset verbatim; every other style yields the persona to the
/// style — its caption tags and lyric register steer the prompt.
struct SongStyle: Sendable, Equatable, Identifiable {
    var name: String
    /// ACE-Step style tags the STYLE line is built around.
    var captionTags: String
    /// Lyric register guidance for the writing prompt.
    var register: String
    /// Rotating themes for this style.
    var themes: [String]
    /// Build 12 (P1 variety pack): this style's OWN mood set.
    /// Builds ≤ 11 drew every style's mood from the one global
    /// GemmaPersona rotation, so a Jazz tap could be steered by
    /// "vengeful and proud" — moods now fit the style picked.
    var moods: [String]

    var id: String { name }

    static let vikingMetal = SongStyle(
        name: "Viking Metal",
        captionTags: "female-fronted symphonic heavy metal, gritty alto vocals, war drums, choirs, distorted guitars",
        register: "Norse storms, the sea, ravens, hammers, winter and honour",
        themes: GemmaPersona.themes,
        moods: GemmaPersona.moods)

    static let all: [SongStyle] = [
        vikingMetal,
        SongStyle(
            name: "Rock",
            captionTags: "classic rock, electric guitar, live drums, powerful female vocals",
            register: "open roads, loud nights, freedom and defiance",
            themes: ["a last road trip before the town changes forever",
                     "the singer who quit her job on stage",
                     "two friends racing the sunrise in an old car",
                     "a small-town band's one big night"],
            moods: ["defiant and loud", "nostalgic and free", "reckless and joyful", "proud and anthemic"]),
        SongStyle(
            name: "Pop",
            captionTags: "catchy pop, bright synths, dance beat, clear female vocals",
            register: "bright, playful and instantly singable",
            themes: ["a crush who works at the corner café",
                     "dancing in the kitchen at midnight",
                     "the best summer of our lives",
                     "a text message that changed everything"],
            moods: ["bright and giddy", "playful and teasing", "heartfelt and sunny", "bittersweet and catchy"]),
        SongStyle(
            name: "Folk Ballad",
            captionTags: "acoustic folk ballad, fingerpicked guitar, soft female vocals, harmonica",
            register: "storytelling, tender and plain-spoken",
            themes: ["a grandmother's letter found in an attic",
                     "the ferryman who rows the same river every dawn",
                     "a village that plants a tree for every child",
                     "coming home after ten years away"],
            moods: ["tender and reflective", "wistful and warm", "quietly hopeful", "bittersweet and plain-spoken"]),
        SongStyle(
            name: "Electronic",
            captionTags: "electronic dance, pulsing synths, four-on-the-floor beat, processed female vocals",
            register: "neon nights, machines with feelings, euphoric",
            themes: ["a city that only wakes up at 3 a.m.",
                     "falling in love with a voice on the radio",
                     "the last train made of light",
                     "a robot learning to dance"],
            moods: ["euphoric and pulsing", "dreamy and neon-lit", "playful and futuristic", "melancholic at 3 a.m."]),
        SongStyle(
            name: "Hip-Hop",
            captionTags: "hip-hop, deep bass, crisp drums, confident female rap verses and a sung hook",
            register: "sharp wordplay, pride and hustle",
            themes: ["building something from nothing on her own block",
                     "the underdog who kept every receipt",
                     "a grandmother's advice turned into a motto",
                     "winning quietly while they talked loudly"],
            moods: ["confident and cool", "sharp and playful", "triumphant and understated", "hungry and focused"]),
        SongStyle(
            name: "Jazz",
            captionTags: "smoky jazz, brushed drums, double bass, piano, sultry female vocals",
            register: "late-night, witty and bittersweet",
            themes: ["the pianist who plays one song for one stranger nightly",
                     "rain on a hotel window in a strange city",
                     "a love affair conducted entirely in glances",
                     "the last set before the club closes forever"],
            moods: ["smoky and wistful", "witty and bittersweet", "sultry and slow", "warm and nostalgic"]),
        SongStyle(
            name: "Blues",
            captionTags: "electric blues, slide guitar, harmonica, raw female vocals",
            register: "hard luck told with a grin",
            themes: ["the train that left without her, and why she's glad",
                     "a landlord, a leaky roof and one good guitar",
                     "the river took the road but not the song",
                     "loving a gambler with open eyes"],
            moods: ["raw and wry", "weary and warm", "defiant and tender", "rueful and grinning"]),
        SongStyle(
            name: "Country",
            captionTags: "modern country, acoustic guitar, fiddle, warm female vocals",
            register: "front porches, small towns, plain truths",
            themes: ["her father's truck and the roads it taught her",
                     "a county fair first kiss",
                     "the dog who waited at the gate every day",
                     "leaving town with the radio loud"],
            moods: ["warm and hopeful", "nostalgic and sunlit", "proud and tender", "bittersweet and free"]),
        SongStyle(
            name: "Cinematic",
            captionTags: "cinematic orchestral, sweeping strings, piano, ethereal female vocals",
            register: "vast, emotional, like a film's final scene",
            themes: ["a lighthouse keeper watching the storm of the century",
                     "two climbers and one rope on a white mountain",
                     "the letter delivered fifty years late",
                     "a city rising from the sea at dawn"],
            moods: ["vast and emotional", "hopeful and soaring", "solemn and beautiful", "quiet, then overwhelming"]),
        SongStyle(
            name: "Punk",
            captionTags: "punk rock, fast guitars, shouted female vocals, raw drums",
            register: "loud, fast, funny and furious",
            themes: ["a rent strike with a house band",
                     "the principal's office all-star team",
                     "cutting her hair in the bathroom mirror",
                     "the neighbourhood vs the motorway plan"],
            moods: ["furious and funny", "loud and defiant", "joyful and chaotic", "proud and scrappy"]),
        SongStyle(
            name: "Reggae",
            captionTags: "reggae, offbeat guitar, deep bassline, relaxed female vocals",
            register: "sunny, unhurried and quietly wise",
            themes: ["a fisherman who sings the tide in",
                     "the mango tree that feeds the whole street",
                     "rain coming as a blessing after drought",
                     "an old radio that only plays good news"],
            moods: ["sunny and unhurried", "wise and gentle", "playful and warm", "grateful and calm"]),
        SongStyle(
            name: "Metal",
            captionTags: "heavy metal, double-kick drums, shredding guitars, fierce female vocals",
            register: "dark, powerful and relentless",
            themes: ["a forge that burns at the centre of the earth",
                     "the last dragon and the knight who sang to it",
                     "a city of iron waking up",
                     "the storm that answers back"],
            moods: ["dark and relentless", "powerful and defiant", "ominous and epic", "triumphant and fierce"]),
        SongStyle(
            name: "Acoustic",
            captionTags: "intimate acoustic, one guitar, close-miked female vocals",
            register: "quiet, honest, one room and one listener",
            themes: ["the song she only sings to the house plants",
                     "an apology left on a kitchen table",
                     "winter light through a small window",
                     "the walk home they took the long way"],
            moods: ["quiet and honest", "tender and close", "wistful and warm", "hopeful in a small way"]),
        SongStyle(
            name: "Synthwave",
            captionTags: "synthwave, retro arpeggios, gated drums, dreamy female vocals",
            register: "midnight drives, chrome and longing",
            themes: ["a getaway driver who falls for the passenger",
                     "the arcade that appears once a year",
                     "a voicemail from 1986",
                     "racing the grid of a sleeping city"],
            moods: ["dreamy and yearning", "electric and romantic", "melancholic and neon", "free and nocturnal"]),
    ]
}

extension GemmaPersona {

    /// System instructions for a style: the Astrid preset for
    /// Viking Metal; for every other style the persona yields to
    /// the chosen style (André's rule: the style is the user's one
    /// choice).
    static func instructions(for style: SongStyle) -> String {
        if style.name == SongStyle.vikingMetal.name { return instructions }
        return """
            You are a songwriter writing in the \(style.name) style: \
            \(style.register). Every song you write is performed by a \
            music engine that reads a style caption and structured \
            lyrics — write ONLY in the exact output format you are \
            asked for, with no explanations and no extra text.
            """
    }

    /// The writing prompt for a style. Viking Metal delegates to
    /// the original Astrid prompt verbatim; other styles rotate
    /// their own themes with the same variation scheme.
    static func prompt(style: SongStyle, variation: Int) -> String {
        if style.name == SongStyle.vikingMetal.name {
            return prompt(variation: variation)
        }
        // Build 12 (P1): the mood comes from the STYLE's own set,
        // not the global rotation.
        let mood = style.moods[abs(variation) % style.moods.count]
        let theme = style.themes[abs(variation * 5 + 3) % style.themes.count]
        return """
            Write ONE brand-new \(style.name) song.
            Mood: \(mood).
            Theme: \(theme).
            The song is performed at 60 seconds, so the lyrics must be \
            SHORT — about 14 sung lines in total. Every line gets sung, \
            so make each one count; a longer lyric is rushed or cut off.

            Output EXACTLY this format and nothing else:

            TITLE: <a short, striking song title>
            STYLE: <comma-separated style tags for the music engine, \
            built around: \(style.captionTags), plus tempo like 120 bpm \
            and a key like A minor>
            LYRICS:
            [Intro]
            <one short line>
            [Verse]
            <four short lines>
            [Chorus]
            <four short lines, anthemic and repeatable>
            [Verse]
            <four short lines>
            [Chorus]
            <the chorus again>
            [Outro]
            <one closing line>
            """
    }
}
