// swift-tools-version:6.0
import PackageDescription
import Foundation

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let ffmpeg = ProcessInfo.processInfo.environment["FFMPEG_PREFIX"] ?? "/opt/homebrew/opt/ffmpeg"
let jpeg = ProcessInfo.processInfo.environment["JPEG_PREFIX"] ?? "/opt/homebrew/opt/jpeg-turbo"
let jpegAvailable = FileManager.default.fileExists(atPath: jpeg + "/include/turbojpeg.h")
let jpegC: [CSetting] = jpegAvailable ? [.define("FM_TURBOJPEG"), .unsafeFlags(["-I", jpeg + "/include"])] : []
let jpegLink: [LinkerSetting] = jpegAvailable ? [.unsafeFlags(["-L", jpeg + "/lib"]), .linkedLibrary("turbojpeg")] : []
let package = Package(
    name: "FastMotion",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "CMovie", path: "Sources/CMovie", exclude: ["movie.c"],
                cSettings: jpegC + [.unsafeFlags(["-I", ffmpeg + "/include"])],
                linkerSettings: jpegLink + [.unsafeFlags(["-L", ffmpeg + "/lib"]), .linkedLibrary("avcodec"),
                                 .linkedLibrary("avformat"), .linkedLibrary("avutil"), .linkedLibrary("swscale")]),
        .systemLibrary(name: "CQueue", path: "Sources/CQueue"),
        .target(name: "CYoga", path: ".work/reference/Sources/CYoga", sources: ["yoga"],
                publicHeadersPath: ".", cxxSettings: [.headerSearchPath("."), .unsafeFlags(["-O3"])]),
        .executableTarget(name: "fastmotion", dependencies: ["CYoga", "CQueue", "CMovie"],
                          path: ".work/engine", resources: [.copy("Resources")],
                          linkerSettings: [.unsafeFlags([root.appendingPathComponent("target/release/libfastmotion_queue.a").path])])
    ],
    swiftLanguageModes: [.v5], cxxLanguageStandard: .cxx20
)
