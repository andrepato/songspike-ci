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

if failures > 0 {
    print("\(failures) FAILURE(S)")
    exit(1)
}
print("ALL PASS")
