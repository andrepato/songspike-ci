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

    var id: String { name }

    static let vikingMetal = SongStyle(
        name: "Viking Metal",
        captionTags: "female-fronted symphonic heavy metal, gritty alto vocals, war drums, choirs, distorted guitars",
        register: "Norse storms, the sea, ravens, hammers, winter and honour",
        themes: GemmaPersona.themes)

    static let all: [SongStyle] = [
        vikingMetal,
        SongStyle(
            name: "Rock",
            captionTags: "classic rock, electric guitar, live drums, powerful female vocals",
            register: "open roads, loud nights, freedom and defiance",
            themes: ["a last road trip before the town changes forever",
                     "the singer who quit her job on stage",
                     "two friends racing the sunrise in an old car",
                     "a small-town band's one big night"]),
        SongStyle(
            name: "Pop",
            captionTags: "catchy pop, bright synths, dance beat, clear female vocals",
            register: "bright, playful and instantly singable",
            themes: ["a crush who works at the corner café",
                     "dancing in the kitchen at midnight",
                     "the best summer of our lives",
                     "a text message that changed everything"]),
        SongStyle(
            name: "Folk Ballad",
            captionTags: "acoustic folk ballad, fingerpicked guitar, soft female vocals, harmonica",
            register: "storytelling, tender and plain-spoken",
            themes: ["a grandmother's letter found in an attic",
                     "the ferryman who rows the same river every dawn",
                     "a village that plants a tree for every child",
                     "coming home after ten years away"]),
        SongStyle(
            name: "Electronic",
            captionTags: "electronic dance, pulsing synths, four-on-the-floor beat, processed female vocals",
            register: "neon nights, machines with feelings, euphoric",
            themes: ["a city that only wakes up at 3 a.m.",
                     "falling in love with a voice on the radio",
                     "the last train made of light",
                     "a robot learning to dance"]),
        SongStyle(
            name: "Hip-Hop",
            captionTags: "hip-hop, deep bass, crisp drums, confident female rap verses and a sung hook",
            register: "sharp wordplay, pride and hustle",
            themes: ["building something from nothing on her own block",
                     "the underdog who kept every receipt",
                     "a grandmother's advice turned into a motto",
                     "winning quietly while they talked loudly"]),
        SongStyle(
            name: "Jazz",
            captionTags: "smoky jazz, brushed drums, double bass, piano, sultry female vocals",
            register: "late-night, witty and bittersweet",
            themes: ["the pianist who plays one song for one stranger nightly",
                     "rain on a hotel window in a strange city",
                     "a love affair conducted entirely in glances",
                     "the last set before the club closes forever"]),
        SongStyle(
            name: "Blues",
            captionTags: "electric blues, slide guitar, harmonica, raw female vocals",
            register: "hard luck told with a grin",
            themes: ["the train that left without her, and why she's glad",
                     "a landlord, a leaky roof and one good guitar",
                     "the river took the road but not the song",
                     "loving a gambler with open eyes"]),
        SongStyle(
            name: "Country",
            captionTags: "modern country, acoustic guitar, fiddle, warm female vocals",
            register: "front porches, small towns, plain truths",
            themes: ["her father's truck and the roads it taught her",
                     "a county fair first kiss",
                     "the dog who waited at the gate every day",
                     "leaving town with the radio loud"]),
        SongStyle(
            name: "Cinematic",
            captionTags: "cinematic orchestral, sweeping strings, piano, ethereal female vocals",
            register: "vast, emotional, like a film's final scene",
            themes: ["a lighthouse keeper watching the storm of the century",
                     "two climbers and one rope on a white mountain",
                     "the letter delivered fifty years late",
                     "a city rising from the sea at dawn"]),
        SongStyle(
            name: "Punk",
            captionTags: "punk rock, fast guitars, shouted female vocals, raw drums",
            register: "loud, fast, funny and furious",
            themes: ["a rent strike with a house band",
                     "the principal's office all-star team",
                     "cutting her hair in the bathroom mirror",
                     "the neighbourhood vs the motorway plan"]),
        SongStyle(
            name: "Reggae",
            captionTags: "reggae, offbeat guitar, deep bassline, relaxed female vocals",
            register: "sunny, unhurried and quietly wise",
            themes: ["a fisherman who sings the tide in",
                     "the mango tree that feeds the whole street",
                     "rain coming as a blessing after drought",
                     "an old radio that only plays good news"]),
        SongStyle(
            name: "Metal",
            captionTags: "heavy metal, double-kick drums, shredding guitars, fierce female vocals",
            register: "dark, powerful and relentless",
            themes: ["a forge that burns at the centre of the earth",
                     "the last dragon and the knight who sang to it",
                     "a city of iron waking up",
                     "the storm that answers back"]),
        SongStyle(
            name: "Acoustic",
            captionTags: "intimate acoustic, one guitar, close-miked female vocals",
            register: "quiet, honest, one room and one listener",
            themes: ["the song she only sings to the house plants",
                     "an apology left on a kitchen table",
                     "winter light through a small window",
                     "the walk home they took the long way"]),
        SongStyle(
            name: "Synthwave",
            captionTags: "synthwave, retro arpeggios, gated drums, dreamy female vocals",
            register: "midnight drives, chrome and longing",
            themes: ["a getaway driver who falls for the passenger",
                     "the arcade that appears once a year",
                     "a voicemail from 1986",
                     "racing the grid of a sleeping city"]),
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
        let mood = moods[abs(variation) % moods.count]
        let theme = style.themes[abs(variation * 5 + 3) % style.themes.count]
        return """
            Write ONE brand-new \(style.name) song.
            Mood: \(mood).
            Theme: \(theme).
            The song is performed at 60 seconds, so keep the lyrics tight: \
            an intro line, two short verses and a big repeatable chorus, \
            plus a short bridge if it fits.

            Output EXACTLY this format and nothing else:

            TITLE: <a short, striking song title>
            STYLE: <comma-separated style tags for the music engine, \
            built around: \(style.captionTags), plus tempo like 120 bpm \
            and a key like A minor>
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
}
