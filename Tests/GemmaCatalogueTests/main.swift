import Foundation

// Build 20 host tests for the Gemma writing-model catalogue.
//
// Build 17 made the catalogue per-device (270M on iPhones, 1B on
// iPads); Build 19 added the small-tier prompt branch on top.
// Build 20 reverts BOTH: André's "Go" to the revert after the
// 270M's raw output (seen in full via Build 19's "What the model
// wrote" view) showed it echoing the prompt's placeholders
// instead of writing lyrics. These checks pin the revert at the
// catalogue itself — the one spec every device uses is the 1B,
// the 270M is not selectable, and the forwarded accessors every
// call site reads (downloader, songwriter, view model, views,
// diagnostics inventory) all describe the 1B.
//
// Compiled on the host against the exact shipping catalogue:
// GemmaBundle.swift (extracted from GemmaDownloader.swift in
// Build 20 for exactly this) + DownloadSource.swift, plus a
// test-only ModelBundles stand-in for the one member the
// catalogue touches (see ModelBundlesStandIn.swift — the real
// ModelBundles lives in ModelDownloader.swift, whose URLSession
// machinery does not compile on the Linux host).
// Run: swiftc Sources/SongSpikeApp/GemmaBundle.swift \
//        Sources/SongSpikeApp/DownloadSource.swift \
//        Tests/GemmaCatalogueTests/ModelBundlesStandIn.swift \
//        Tests/GemmaCatalogueTests/main.swift -o /tmp/gemma-catalogue-tests \
//        && /tmp/gemma-catalogue-tests

var failures = 0
func check(_ condition: Bool, _ label: String) {
    if condition {
        print("PASS: \(label)")
    } else {
        print("FAIL: \(label)")
        failures += 1
    }
}

// The active spec IS the 1B — repo, folder, names, state file.
check(GemmaBundle.current.repoID == "mlx-community/gemma-3-1b-it-4bit",
      "catalogue: current repo is the 1B")
check(GemmaBundle.current.folderName == "gemma-3-1b-it-4bit",
      "catalogue: current folder is the 1B's")
check(GemmaBundle.current.displayName == "Gemma 3 1B IT (MLX 4-bit)",
      "catalogue: current display name is the 1B's")
check(GemmaBundle.current.stateFileName == "gemma-download-state.json",
      "catalogue: state file is the 1B's historical name (existing devices untouched)")

// The forwarded accessors — what every call site actually reads.
check(GemmaBundle.repoID == "mlx-community/gemma-3-1b-it-4bit",
      "catalogue: forwarded repoID is the 1B")
check(GemmaBundle.displayName.contains("1B") && !GemmaBundle.displayName.contains("270M"),
      "catalogue: forwarded display name names the 1B, never the 270M")
check(GemmaBundle.sizeLabel == "about 0.8 GB" && GemmaBundle.sizeShortLabel == "≈ 0.8 GB",
      "catalogue: size labels are the 1B's (Models button, parked-song copy)")
check(GemmaBundle.directory.lastPathComponent == "gemma-3-1b-it-4bit",
      "catalogue: download directory is the 1B folder — an orphaned 270M folder is never the target")

// The 1B file list is the verified Build 10 catalogue: 8 files,
// weights pinned by SHA-256, ~772 MB total.
check(GemmaBundle.files.count == 8,
      "catalogue: 1B file list has 8 files")
check(GemmaBundle.files.first(where: { $0.name == "model.safetensors" })?.size == 732_577_304
      && GemmaBundle.files.first(where: { $0.name == "model.safetensors" })?.sha256
        == "229f1dfe07d60d4af01e7b2e356b3d33f00c2c1c1b02394d7b3a70e6700405de",
      "catalogue: 1B weights size + SHA-256 are the verified pins")
check(GemmaBundle.totalBytes == 771_860_282,
      "catalogue: 1B total is 771,860,282 bytes (~0.8 GB)")

// No 270M file rides along (its chat_template.jinja was the tell).
check(!GemmaBundle.files.contains(where: { $0.name == "chat_template.jinja" }),
      "catalogue: no 270M-only file (chat_template.jinja) in the active list")

// Build 28: the settled-claim trust check behind the writing-model
// Download fix. The state file is shared across catalogue
// generations and Build 9's 4B catalogue used these same eight
// names — a claim is trustworthy only at the CURRENT pinned size
// in the CURRENT folder. The 4B weights (2,560,876,251 B, from
// Build 9's catalogue) must NOT settle the 1B weights; a missing
// file must not settle anything; the genuinely identical
// tokenizer.json (same size + hash in both catalogues) must.
let weightsSpec = GemmaBundle.files.first(where: { $0.name == "model.safetensors" })!
check(!GemmaBundle.settledEntryIsTrustworthy(diskSize: 2_560_876_251, file: weightsSpec),
      "trust: the 4B weights' size does not settle the 1B weights (the iPad stale-state case)")
check(!GemmaBundle.settledEntryIsTrustworthy(diskSize: nil, file: weightsSpec),
      "trust: a missing file settles nothing")
check(GemmaBundle.settledEntryIsTrustworthy(diskSize: 732_577_304, file: weightsSpec),
      "trust: the 1B weights at their pinned size are trustworthy")
let tokenizerSpec = GemmaBundle.files.first(where: { $0.name == "tokenizer.json" })!
check(GemmaBundle.settledEntryIsTrustworthy(diskSize: 33_384_568, file: tokenizerSpec),
      "trust: tokenizer.json (identical across catalogues) is trustworthy at its size")
check(!GemmaBundle.settledEntryIsTrustworthy(diskSize: 928, file: GemmaBundle.files.first(where: { $0.name == "config.json" })!),
      "trust: the 4B config's size (928) does not settle the 1B config (1,098)")

if failures > 0 {
    print("GemmaCatalogueTests: \(failures) FAIL")
    exit(1)
}
print("GemmaCatalogueTests: ALL PASS")
