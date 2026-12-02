import Foundation

public enum BundledResources {
    public static let vadFileName = "silero_vad_16k.safetensors"

    /// The Silero VAD weights: the app bundle's Resources first, then
    /// $LIVE_DICTATE_VAD, then the copy scripts/build-audiocpp.sh leaves in
    /// .build-deps/silero_vad (for the probe and `swift run`).
    public static func vadPath() -> String? {
        var candidates: [URL] = []
        if let res = Bundle.main.resourceURL { candidates.append(res.appendingPathComponent(vadFileName)) }
        if let env = ProcessInfo.processInfo.environment["LIVE_DICTATE_VAD"] {
            candidates.append(URL(fileURLWithPath: env))
        }
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        var dir = exe
        for _ in 0..<5 {  // .build/<triple>/<config>/exe → package root
            candidates.append(dir.appendingPathComponent(".build-deps/silero_vad/\(vadFileName)"))
            dir = dir.deletingLastPathComponent()
        }
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build-deps/silero_vad/\(vadFileName)"))
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }?.path
    }
}
