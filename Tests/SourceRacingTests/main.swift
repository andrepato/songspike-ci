import Foundation

// Host-side tests for DownloadSource / SourceRacer (Build 10).
//
// Run from the repo root:
//   swiftc Sources/SongSpikeApp/DownloadSource.swift Tests/SourceRacingTests/main.swift -o /tmp/source-racing-tests && /tmp/source-racing-tests
//
// DownloadSource.swift is pure Foundation, so the exact shipping
// URL construction and winner/resume decision logic are exercised
// here — no device, no network (the probe itself is not run; only
// the pure decisions around it).

var failures = 0
func check(_ name: String, _ condition: Bool) {
    if condition {
        print("PASS \(name)")
    } else {
        print("FAIL \(name)")
        failures += 1
    }
}

let repo = "mlx-community/ACE-Step-1.5-turbo-bf16"
let rev = "017ae1ba083087d8ac3770d0b7d9e30fe9fc1081"
let file = "model.safetensors"

// 1. File URL construction, both sources, exact strings.
check("hf file url",
      DownloadSource.huggingFace.fileURL(repoID: repo, revision: rev, file: file)?.absoluteString
        == "https://huggingface.co/mlx-community/ACE-Step-1.5-turbo-bf16/resolve/017ae1ba083087d8ac3770d0b7d9e30fe9fc1081/model.safetensors")
check("mirror file url",
      DownloadSource.hfMirror.fileURL(repoID: repo, revision: rev, file: file)?.absoluteString
        == "https://hf-mirror.com/mlx-community/ACE-Step-1.5-turbo-bf16/resolve/017ae1ba083087d8ac3770d0b7d9e30fe9fc1081/model.safetensors")

// 2. Plan URL construction, both sources, exact strings.
check("hf plan url",
      DownloadSource.huggingFace.planURL(repoID: repo, revision: rev)?.absoluteString
        == "https://huggingface.co/api/models/mlx-community/ACE-Step-1.5-turbo-bf16/revision/017ae1ba083087d8ac3770d0b7d9e30fe9fc1081?blobs=true")
check("mirror plan url",
      DownloadSource.hfMirror.planURL(repoID: repo, revision: rev)?.absoluteString
        == "https://hf-mirror.com/api/models/mlx-community/ACE-Step-1.5-turbo-bf16/revision/017ae1ba083087d8ac3770d0b7d9e30fe9fc1081?blobs=true")

// 3. Crash hardening: a file name a raw URL string cannot hold
//    must produce a (percent-encoded) URL, never a trap.
let oddURL = DownloadSource.huggingFace.fileURL(repoID: repo, revision: rev, file: "my file.safetensors")
check("space in file name encodes, no trap",
      oddURL != nil && oddURL!.absoluteString.contains("%20"))

// 4. Source recognition from a URL (relaunch adoption).
check("source(for:) hf",
      DownloadSource.source(for: DownloadSource.huggingFace.fileURL(repoID: repo, revision: rev, file: file)) == .huggingFace)
check("source(for:) mirror",
      DownloadSource.source(for: DownloadSource.hfMirror.fileURL(repoID: repo, revision: rev, file: file)) == .hfMirror)
check("source(for:) foreign",
      DownloadSource.source(for: URL(string: "https://example.com/x")) == nil)
check("source(for:) nil", DownloadSource.source(for: nil) == nil)

// 5. Winner selection from measured samples.
check("mirror faster wins",
      SourceRacer.pickWinner([.huggingFace: 5_000_000, .hfMirror: 9_000_000]) == .hfMirror)
check("hf faster wins",
      SourceRacer.pickWinner([.huggingFace: 9_000_000, .hfMirror: 5_000_000]) == .huggingFace)
check("both failed keeps hf default",
      SourceRacer.pickWinner([.huggingFace: -1, .hfMirror: -1]) == .huggingFace)
check("hf failed, mirror wins by measurement",
      SourceRacer.pickWinner([.huggingFace: -1, .hfMirror: 3_000_000]) == .hfMirror)
check("mirror failed, hf wins",
      SourceRacer.pickWinner([.huggingFace: 3_000_000, .hfMirror: -1]) == .huggingFace)
check("tie keeps hf",
      SourceRacer.pickWinner([.huggingFace: 4_000_000, .hfMirror: 4_000_000]) == .huggingFace)
check("empty measurements keep hf",
      SourceRacer.pickWinner([:]) == .huggingFace)

// 6. Resume-data source binding (source-switch state handling).
check("legacy resume (nil) usable on hf",
      SourceRacer.canUseResume(resumeSourceRaw: nil, current: .huggingFace))
check("legacy resume (nil) NOT usable on mirror",
      !SourceRacer.canUseResume(resumeSourceRaw: nil, current: .hfMirror))
check("hf resume usable on hf",
      SourceRacer.canUseResume(resumeSourceRaw: "huggingFace", current: .huggingFace))
check("hf resume NOT usable on mirror",
      !SourceRacer.canUseResume(resumeSourceRaw: "huggingFace", current: .hfMirror))
check("mirror resume usable on mirror",
      SourceRacer.canUseResume(resumeSourceRaw: "hfMirror", current: .hfMirror))
check("mirror resume NOT usable on hf",
      !SourceRacer.canUseResume(resumeSourceRaw: "hfMirror", current: .huggingFace))
check("unknown provenance treated as hf",
      SourceRacer.canUseResume(resumeSourceRaw: "somethingElse", current: .huggingFace))

// 7. Probe sample selection: the largest candidate; nil when none.
let small = SourceRacer.SampleFile(repoID: repo, revision: rev, name: "config.json", size: 928)
let big = SourceRacer.SampleFile(repoID: repo, revision: rev, name: "model.safetensors", size: 4_790_000_000)
let mid = SourceRacer.SampleFile(repoID: repo, revision: rev, name: "tokenizer.json", size: 33_000_000)
check("probe sample is largest",
      SourceRacer.probeSample(from: [small, big, mid]) == big)
check("probe sample single",
      SourceRacer.probeSample(from: [small]) == small)
check("probe sample empty is nil",
      SourceRacer.probeSample(from: []) == nil)

// 8. Speed formatting for the UI.
check("speed formats MB/s",
      SourceRaceResult.formatSpeed(12_300_000) == "12.3 MB/s")
check("speed zero is empty", SourceRaceResult.formatSpeed(0) == "")
check("speed unmeasured is empty", SourceRaceResult.formatSpeed(-1) == "")

// 9. Preference mapping: Auto races, the others pin.
check("auto forces nothing", DownloadSourcePreference.auto.forcedSource == nil)
check("hf preference pins hf",
      DownloadSourcePreference.huggingFace.forcedSource == .huggingFace)
check("mirror preference pins mirror",
      DownloadSourcePreference.hfMirror.forcedSource == .hfMirror)
check("preference labels",
      DownloadSourcePreference.auto.label == "Auto (fastest)"
        && DownloadSourcePreference.huggingFace.label == "Hugging Face"
        && DownloadSourcePreference.hfMirror.label == "Mirror (hf-mirror.com)")

// 10. Gemma bundle URL via the same construction (its downloader's
//     entry point): exact mirror string for the weights file.
check("gemma weights mirror url",
      DownloadSource.hfMirror.fileURL(
        repoID: "mlx-community/gemma-3-1b-it-4bit",
        revision: "2d44e83dc9e80843d22fb941d3d699a0b1351aa6",
        file: "model.safetensors")?.absoluteString
        == "https://hf-mirror.com/mlx-community/gemma-3-1b-it-4bit/resolve/2d44e83dc9e80843d22fb941d3d699a0b1351aa6/model.safetensors")

// 11. Build 10 (download detail): a race persists BOTH sources'
//     probe speeds for the side-by-side display.
// The accessors round-trip through UserDefaults directly (the
// race itself needs a live network and is not exercised here).
UserDefaults.standard.set(4_000_000.0, forKey: SourceRacer.probeSpeedKey(for: .huggingFace))
UserDefaults.standard.set(9_000_000.0, forKey: SourceRacer.probeSpeedKey(for: .hfMirror))
let speeds = SourceRacer.probeSpeeds()
check("probe speeds persist per source", speeds.hf == 4_000_000 && speeds.mirror == 9_000_000)
check("probe speed keys differ per source",
      SourceRacer.probeSpeedKey(for: .huggingFace) != SourceRacer.probeSpeedKey(for: .hfMirror))

if failures > 0 {
    print("\(failures) FAILURE(S)")
    exit(1)
}
print("ALL PASS")
