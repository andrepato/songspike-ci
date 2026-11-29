import Foundation

/// Build 10 (synthesis fix 11): the download-phase counterpart of
/// Build 7's generation breadcrumb. `Documents/download-inprogress.json`
/// is written at run start and on each file begin (stage, file,
/// bytes so far, memory footprint, thermal state, whether a hash
/// is running), and deleted on every orderly stop. Left behind at
/// launch, it proves the previous process died DURING a download
/// and names where — the evidence André's silent-crash report has
/// been missing (Build 7's RunInProgress arms only for generation,
/// which is why a download death left no trace).
enum DownloadBreadcrumb {

    struct Crumb: Codable {
        var downloader: String
        var stage: String
        var fileName: String?
        var bytes: Int64
        var footprintMB: Int
        var thermal: String
        var hashActive: Bool
        var updatedAt: String
    }

    private static var fileURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("download-inprogress.json")
    }

    static func write(
        downloader: String, stage: String, fileName: String?, bytes: Int64,
        hashActive: Bool = false
    ) {
        guard let url = fileURL else { return }
        let footprint = MemorySampler.footprintBytes()
            .map { Int(MemorySampler.megabytes($0).rounded()) } ?? -1
        #if canImport(Darwin)
        let thermal = DeviceInfo.thermalStateName(ProcessInfo.processInfo.thermalState)
        #else
        let thermal = "unknown"
        #endif
        let crumb = Crumb(
            downloader: downloader,
            stage: stage,
            fileName: fileName,
            bytes: bytes,
            footprintMB: footprint,
            thermal: thermal,
            hashActive: hashActive,
            updatedAt: ISO8601DateFormatter().string(from: Date()))
        guard let data = try? JSONEncoder().encode(crumb) else { return }
        try? data.write(to: url, options: [.atomic])
    }

    static func read() -> Crumb? {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Crumb.self, from: data)
    }

    static func clear() {
        guard let url = fileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
