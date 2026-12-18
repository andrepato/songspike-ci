import Foundation

// Host-side tests for SongParser + GemmaPersona (Build 9).
//
// Run from the repo root:
//   swiftc Sources/SongSpikeApp/SongParser.swift Tests/SongParserTests/main.swift -o /tmp/songparser-tests && /tmp/songparser-tests
//
// SongParser.swift is pure Foundation, so the exact shipping parser
// is exercised here — no device, no model, no MLX.

var failures = 0
func check(_ name: String, _ condition: Bool) {
    if condition {
        print("PASS \(name)")
    } else {
        print("FAIL \(name)")
        failures += 1
    }
}

let goodLyrics = """
    [Intro]
    Cold wind over the water
    [Verse]
    I was raised where the pine trees bend,
    Where the winter writes its name in stone,
    Every scar is a map, every storm is a friend,
    And I learned how to sing alone.
    [Chorus]
    Raise the hammer, raise the storm,
    I was born where the cold winds form,
    Sing for the fallen, sing for the free,
    Valhalla is calling me.
    """

// 1. Canonical output parses, fields exact.
let canonical = """
    TITLE: Storm Daughter
    STYLE: female vocals, gritty alto, symphonic heavy metal, double-kick drums, 150 bpm, D minor
    LYRICS:
    \(goodLyrics)
    """
let parsed = SongParser.parse(canonical)
check("canonical parses", parsed != nil)
check("canonical title", parsed?.title == "Storm Daughter")
check("canonical caption", parsed?.caption.hasPrefix("female vocals") == true)
check("canonical lyrics keep markers", parsed?.lyrics.contains("[Chorus]") == true)

// 2. Markdown drift: bold labels, a preamble, code fences.
let messy = """
    Here is your song!

    ```
    **TITLE:** "Raven Post"
    **Style:** female vocals, clean soprano, heavy metal, cinematic, anthemic, 148 bpm, D minor
    **Lyrics:**
    \(goodLyrics)
    ```
    """
let messyParsed = SongParser.parse(messy)
check("markdown-drift parses", messyParsed != nil)
check("markdown-drift title unquoted", messyParsed?.title == "Raven Post")

// 3. "Caption:" alias for STYLE.
let aliased = """
    Title: Wolf at the Gate
    Caption: female vocals, raspy mezzo, pop metal, punchy drums, thick guitars, 140 bpm, A minor
    Lyrics:
    \(goodLyrics)
    """
check("caption alias parses", SongParser.parse(aliased)?.title == "Wolf at the Gate")

// 4. Missing style → reject.
let noStyle = """
    TITLE: No Style Here
    LYRICS:
    \(goodLyrics)
    """
check("missing style rejected", SongParser.parse(noStyle) == nil)

// 5. Lyrics without section markers → reject.
let noMarkers = """
    TITLE: Markerless
    STYLE: female vocals, heavy metal, loud guitars, big drums, 150 bpm, D minor
    LYRICS:
    Just a wall of lyric text with no structure at all, line after line after line.
    """
check("markerless lyrics rejected", SongParser.parse(noMarkers) == nil)

// 6. Stub lyrics (too short) → reject.
let stub = """
    TITLE: Stub
    STYLE: female vocals, heavy metal, loud guitars, big drums, 150 bpm, D minor
    LYRICS:
    [Verse]
    Hi.
    """
check("stub lyrics rejected", SongParser.parse(stub) == nil)

// 7. Total garbage / refusal → reject.
check("garbage rejected", SongParser.parse("I can't help with that.") == nil)
check("empty rejected", SongParser.parse("") == nil)

// 8. Persona prompt rotates: consecutive variations differ, and
//    the prompt carries the exact format block the parser expects.
let prompt0 = GemmaPersona.prompt(variation: 0)
let prompt1 = GemmaPersona.prompt(variation: 1)
check("persona prompts vary", prompt0 != prompt1)
check("persona prompt has format", prompt0.contains("TITLE:") && prompt0.contains("STYLE:") && prompt0.contains("LYRICS:"))
check("repair prompt enforces format", GemmaPersona.repairPrompt.contains("TITLE:"))

// 9. Build 10 styles: the catalogue carries André's set, the
//    Viking Metal style prompt IS the original Astrid prompt, and
//    every other style's prompt names the style, carries its
//    caption tags and the exact format block.
check("style catalogue has 15 styles", SongStyle.all.count == 15)
check("first style is Viking Metal", SongStyle.all.first?.name == "Viking Metal")
check("style names unique", Set(SongStyle.all.map(\.name)).count == SongStyle.all.count)
check("viking prompt is the astrid prompt",
      GemmaPersona.prompt(style: .vikingMetal, variation: 3) == GemmaPersona.prompt(variation: 3))
check("viking instructions are the astrid preset",
      GemmaPersona.instructions(for: .vikingMetal) == GemmaPersona.instructions)
for style in SongStyle.all where style.name != "Viking Metal" {
    let p = GemmaPersona.prompt(style: style, variation: 0)
    check("prompt names style \(style.name)", p.contains(style.name))
    check("prompt carries tags \(style.name)", p.contains(style.captionTags))
    check("prompt has format \(style.name)",
          p.contains("TITLE:") && p.contains("STYLE:") && p.contains("LYRICS:"))
    check("instructions yield persona \(style.name)",
          GemmaPersona.instructions(for: style).contains(style.name))
    check("style themes rotate \(style.name)",
          GemmaPersona.prompt(style: style, variation: 0)
            != GemmaPersona.prompt(style: style, variation: 1))
}


// MARK: - Build 12: per-style moods (P1 variety pack)

for style in SongStyle.all {
    check("style has own moods \(style.name)", style.moods.count >= 3)
    let p = GemmaPersona.prompt(style: style, variation: 0)
    check("prompt mood comes from the style's set \(style.name)",
          style.moods.contains { p.contains($0) })
}
let rock = SongStyle.all.first { $0.name == "Rock" }!
let jazz = SongStyle.all.first { $0.name == "Jazz" }!
check("per-style mood sets actually differ", rock.moods != jazz.moods
      && rock.moods != SongStyle.vikingMetal.moods)

// MARK: - Build 12: shortened lyric template (Claude P4)

for style in SongStyle.all {
    let p = GemmaPersona.prompt(style: style, variation: 0)
    check("template asks for ~14 lines \(style.name)", p.contains("about 14 sung lines"))
    check("template has no bridge \(style.name)", !p.contains("[Bridge]"))
}

// MARK: - Build 12: lyric hygiene (P1.13)

let messyHygiene = """
    TITLE: Marker Mess
    STYLE: rock, electric guitar, female vocals, 120 bpm
    LYRICS:
    **[Intro]**
    **Cold** wind rising
    [Chorus]
    [Chorus]
    Sing it **loud** tonight
    - with a list dash
    Verse 2
    Second verse line
    ---
    [Outro]
    One last line
    """
if let song = SongParser.parse(messyHygiene) {
    check("hygiene: markdown bold stripped from lines",
          !song.lyrics.contains("**"))
    check("hygiene: intro marker canonicalised",
          song.lyrics.contains("[Intro]"))
    check("hygiene: consecutive duplicate chorus collapsed",
          song.lyrics.components(separatedBy: "[Chorus]").count == 2)
    check("hygiene: bare 'Verse 2' becomes [Verse 2]",
          song.lyrics.contains("[Verse 2]"))
    check("hygiene: separator line dropped",
          !song.lyrics.contains("---"))
    check("hygiene: list dash stripped",
          song.lyrics.contains("with a list dash"))
} else {
    check("hygiene: messy output still parses", false)
}

// Over-length output is capped at 24 sung lines (60 s cannot
// sing more), cut at a section boundary.
var longRaw = "TITLE: Long\nSTYLE: pop, bright synths, female vocals, 120 bpm\nLYRICS:\n[Verse]\n"
for i in 1...40 { longRaw += "sung line number \(i)\n" }
longRaw += "[Chorus]\nlate chorus line\n"
if let song = SongParser.parse(longRaw) {
    let sung = song.lyrics.components(separatedBy: "\n")
        .filter { !$0.hasPrefix("[") }
    check("hygiene: sung lines capped at 24", sung.count == 24)
    check("hygiene: late section beyond the cap is gone",
          !song.lyrics.contains("late chorus line"))
} else {
    check("hygiene: long output still parses", false)
}

// MARK: - Build 19 salvage pass (270M-shaped output)
//
// The fixtures below are the shapes a 270M actually emits when
// it cannot hold the full TITLE:/STYLE:/LYRICS: contract — the
// failure André's Build 18 run surfaced (stage writing, sub-step
// parse). Each must now produce a song via the salvage pass;
// genuinely song-free output must still fail.

let fallbackTags = "female-fronted symphonic heavy metal, gritty alto vocals, war drums"

// S1. No labels at all: title alone on the first line, verse /
// chorus words as bare headings, no STYLE line (the picked
// style's tags step in), no LYRICS header.
let looseFreeform = """
    Storm Daughter

    Verse
    I was raised where the pine trees bend,
    Where the winter writes its name in stone,
    Every scar is a map, every storm is a friend,
    And I learned how to sing alone.

    Chorus
    Raise the hammer, raise the storm,
    I was born where the cold winds form,
    Sing for the fallen, sing for the free,
    Valhalla is calling me.
    """
if let song = SongParser.parse(looseFreeform, fallbackCaption: fallbackTags) {
    check("salvage S1: unlabelled free-form parses", true)
    check("salvage S1: first line is the title", song.title == "Storm Daughter")
    check("salvage S1: caption falls back to the style tags", song.caption == fallbackTags)
    check("salvage S1: bare headings canonicalised",
          song.lyrics.contains("[Verse]") && song.lyrics.contains("[Chorus]"))
    check("salvage S1: title not sung as a lyric",
          !song.lyrics.contains("Storm Daughter"))
} else {
    check("salvage S1: unlabelled free-form parses", false)
}

// S2. Labels drifted: "Song Title:" and a "Genre:" line, lyrics
// with NO section markers at all (wrapped in a single [Verse]).
let looseLabels = """
    Song Title: Raven Post
    Genre: heavy metal, female vocals, anthemic, fast drums, dark mood

    Cold wind over the water tonight,
    Ravens circle the harbour light,
    I carry letters for the dead,
    And sing the words they never said.
    """
if let song = SongParser.parse(looseLabels, fallbackCaption: fallbackTags) {
    check("salvage S2: drifted labels parse", true)
    check("salvage S2: title from 'Song Title:'", song.title == "Raven Post")
    check("salvage S2: caption from 'Genre:'", song.caption.hasPrefix("heavy metal"))
    check("salvage S2: markerless lyrics wrapped in [Verse]",
          song.lyrics.hasPrefix("[Verse]"))
} else {
    check("salvage S2: drifted labels parse", false)
}

// S3. Em-dash title separator + fenced, preamble first.
let looseDash = """
    Here is the song you asked for:

    ```
    Title — Hammer of Dawn
    Style: symphonic metal, female vocals, choirs, war drums, 150 bpm
    Lyrics:
    [Verse]
    Sparks fly where the anvil sings,
    Dawn breaks over iron wings,
    I forge my name in fire and stone,
    And rise to claim the throne.
    ```
    """
if let song = SongParser.parse(looseDash, fallbackCaption: fallbackTags) {
    check("salvage S3: em-dash title parses", true)
    check("salvage S3: title value clean", song.title == "Hammer of Dawn")
} else {
    check("salvage S3: em-dash title parses", false)
}

// S4. Label alone on its line, value on the next line.
let looseSplitLabel = """
    TITLE:
    Winter's Crown
    STYLE:
    folk metal, female vocals, acoustic guitar, slow and heavy, 90 bpm
    LYRICS:
    [Verse]
    Snow on the mountain, snow on the sea,
    A crown of ice is waiting for me,
    I walk the white road all alone,
    To take my seat on the frozen throne.
    """
if let song = SongParser.parse(looseSplitLabel, fallbackCaption: fallbackTags) {
    check("salvage S4: split label/value parses", true)
    check("salvage S4: title from the next line", song.title == "Winter's Crown")
    check("salvage S4: title not sung",
          !song.lyrics.contains("Winter's Crown"))
} else {
    check("salvage S4: split label/value parses", false)
}

// S5. A chatty preamble must not become the title when a real
// (unlabelled) title line follows it.
let loosePreamble = """
    Here is your song!

    Ashes and Oaths

    [Verse]
    We swore by ashes, we swore by flame,
    The mountain echoes every name,
    No king can buy what blood has sealed,
    Our oath outlives the battlefield.
    [Chorus]
    Raise the banner, sound the horn,
    We are the storm before the morn.
    """
if let song = SongParser.parse(loosePreamble, fallbackCaption: fallbackTags) {
    check("salvage S5: preamble skipped, real title found",
          song.title == "Ashes and Oaths")
} else {
    check("salvage S5: preamble output parses", false)
}

// S6. Without a fallback caption, a STYLE-less answer still
// fails — salvage never invents a caption out of nothing.
check("salvage S6: no caption anywhere + no fallback = nil",
      SongParser.parse(looseFreeform) == nil)

// S7. Genuinely song-free output still fails, fallback or not.
check("salvage S7: empty output fails",
      SongParser.parse("", fallbackCaption: fallbackTags) == nil)
check("salvage S7: refusal fails",
      SongParser.parse("Sorry, I cannot write a song about that.",
                       fallbackCaption: fallbackTags) == nil)
check("salvage S7: two stray lines fail",
      SongParser.parse("Storm Daughter\none lonely line that trails off",
                       fallbackCaption: fallbackTags) == nil)
check("salvage S7: title + labels but no lyrics fails",
      SongParser.parse("TITLE: Nothing\nSTYLE: \(fallbackTags)\nLYRICS:\n",
                       fallbackCaption: fallbackTags) == nil)

// G. WritingStopGuard — the 2026-12-17 Build 30 tail: a good
// song, then <end_of_turn> and junk to the token cap, because
// the bundle has no stop token for token 106.
let cleanSong = canonical + "\n[Outro]\n"
let tailed = cleanSong
    + "<end_of_turn>alleluia.<end_of_turn>people.<end_of_turn>"
    + String(repeating: "<end_of_turn>", count: 50)
let guardedTail = WritingStopGuard.truncated(tailed)
check("guard G1: end_of_turn tail cut", guardedTail.stopped)
check("guard G1: text before marker kept exact",
      guardedTail.text == cleanSong)
check("guard G2: no marker = unchanged, not stopped",
      WritingStopGuard.truncated(cleanSong).text == cleanSong
      && !WritingStopGuard.truncated(cleanSong).stopped)
check("guard G3: start_of_turn also stops",
      WritingStopGuard.truncated("abc<start_of_turn>user\njunk").text == "abc")
check("guard G4: eos also stops",
      WritingStopGuard.truncated("abc<eos>junk").text == "abc")
check("guard G5: earliest marker wins",
      WritingStopGuard.truncated("a<eos>b<end_of_turn>c").text == "a")
check("guard G6: marker at position zero = empty",
      WritingStopGuard.truncated("<end_of_turn>junk").text == "")
// A marker split across stream chunks is caught once the
// accumulated text completes it (the songwriter checks the
// accumulated text, never the chunk alone).
var accumulated = cleanSong + "<end_of_"
check("guard G7: partial marker does not stop early",
      !WritingStopGuard.truncated(accumulated).stopped)
accumulated += "turn>junk"
check("guard G7: completed split marker stops",
      WritingStopGuard.truncated(accumulated).text == cleanSong)
// The parser itself never lets the tail into the lyrics, even
// if raw tailed text reaches it directly.
if let song = SongParser.parse(tailed) {
    check("guard G8: tailed output parses to the clean song",
          song.title == "Storm Daughter"
          && !song.lyrics.contains("end_of_turn")
          && !song.lyrics.contains("alleluia"))
} else {
    check("guard G8: tailed output parses", false)
}

if failures > 0 {
    print("\(failures) FAILURE(S)")
    exit(1)
}
print("ALL PASS")
