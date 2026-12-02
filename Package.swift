// swift-tools-version: 5.10
//
// live-dictate — streaming local dictation (GigaAM-v4 / Multilingual-v2 through the audio.cpp C API).
//
// AudioCpp is a static-library XCFramework assembled by scripts/build-audiocpp.sh
// (no Xcode needed). Run that script once before `swift build`.
//
// LiveDictateLogic is pure Swift (Foundation only): what to type, the phrase
// ledger and its correction plans, the hotkey gesture. It has no C API and no
// Apple-only frameworks, so its tests also run on Linux (`swift test` there
// sees only the Logic targets).
import PackageDescription

var targets: [Target] = [
    .target(name: "LiveDictateLogic"),
    .testTarget(name: "LiveDictateLogicTests", dependencies: ["LiveDictateLogic"]),
]
var products: [Product] = []

#if os(macOS)
products += [
    .executable(name: "live-dictate", targets: ["LiveDictate"]),
    .executable(name: "live-dictate-probe", targets: ["LiveDictateProbe"]),
]
targets += [
    .binaryTarget(name: "AudioCpp", path: ".build-deps/AudioCpp.xcframework"),
    // Everything that touches the C API, audio decoding and the model file.
    // Shared verbatim by the app and the headless probe. Re-exports LiveDictateLogic.
    .target(
        name: "LiveDictateCore",
        dependencies: ["AudioCpp", "LiveDictateLogic"],
        linkerSettings: [
            .linkedLibrary("c++"),
            .linkedFramework("Accelerate"),
            .linkedFramework("Foundation"),
            .linkedFramework("Metal"),
            .linkedFramework("MetalKit"),
        ]
    ),
    // UI strings: Resources/{en,ru}.lproj/Localizable.strings (build.sh copies the
    // .lproj folders into the .app's Contents/Resources, where Bundle.main finds them).
    .executableTarget(name: "LiveDictate", dependencies: ["LiveDictateCore"], resources: [.process("Resources")]),
    .executableTarget(name: "LiveDictateProbe", dependencies: ["LiveDictateCore"]),
    .testTarget(name: "LiveDictateCoreTests", dependencies: ["LiveDictateCore"]),
]
#endif

let package = Package(
    name: "live-dictate",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: products,
    targets: targets,
    swiftLanguageVersions: [.v5]
)
