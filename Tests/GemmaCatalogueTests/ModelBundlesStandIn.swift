import Foundation

// Test-only stand-in for the ONE ModelBundles member GemmaBundle
// touches: `modelsDirectory`. When this suite was written the
// real ModelBundles lived in ModelDownloader.swift, whose
// URLSession machinery cannot compile on the Linux host, so this
// suite compiles GemmaBundle.swift against this replica instead.
// (Build 24 extracted ModelBundles into Foundation-only
// ModelBundles.swift, which the TierMemory suite compiles for
// real; this suite keeps its replica so its compile set — and
// what it proves — is unchanged.) The formula below is the real
// one's, verbatim (Build 10 crash hardening included):
// Application Support with a temporary-directory fallback, plus
// "Models". If the real formula ever changes, this replica must
// change with it — the catalogue checks that matter here (which
// folder the writing model resolves to) are on the path's last
// components, which this replica produces identically.
enum ModelBundles {
    static var modelsDirectory: URL {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Models", isDirectory: true)
    }
}
