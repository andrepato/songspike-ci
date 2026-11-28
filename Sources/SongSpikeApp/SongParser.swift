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
/// lowercase labels. All of that is tolerated. What is NOT tolerated
/// is a missing piece — a song without a title, without a style, or
/// whose lyrics carry no [Section] marker is rejected (nil), so the
/// caller can retry once with a repair prompt instead of feeding
/// garbage to ACE-Step.
enum SongParser {

    static func parse(_ raw: String) -> WrittenSong? {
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
        // Lyrics must carry at least one [Section] marker and be more
        // than a stub — ACE-Step sings what it is given.
        guard lyrics.count >= 40,
              lyrics.range(of: #"\[.+?\]"#, options: .regularExpression) != nil
        else { return nil }

        return WrittenSong(
            title: cleanTitle,
            caption: cleanCaption,
            lyrics: lyrics)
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
            The song is performed at 60 seconds, so keep the lyrics tight: \
            an intro line, two short verses and a big repeatable chorus, \
            plus a short bridge if it fits.

            Output EXACTLY this format and nothing else:

            TITLE: <a short, striking song title>
            STYLE: <comma-separated style tags for the music engine: vocal \
            type, genre, instruments, mood, tempo like 148 bpm, key like D minor>
            LYRICS:
            [Intro]
            <one or two short lines>
            [Verse]
            <four short lines>
            [Chorus]
            <four short lines, anthemic and repeatable>
            [Verse]
            <four short lines>
            [Chorus]
            <the chorus again>
            [Bridge]
            <two short lines>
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
}
