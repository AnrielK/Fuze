// swift-tools-version: 6.1
// Most mezi aplikací a AetherEngine. Aplikace má vlastní hlavičky FFmpeg n8.1 (moduly Libavcodec…
// pro mpv) a AetherEngine nese FFmpeg n9.1 (moduly AetherLibavcodec…): v jednom Swift modulu se
// jejich C typy (AVPixelFormat…) tlučou. AetherEngine se proto importuje jen tady a jen interně,
// takže se jeho moduly do aplikace vůbec nenačtou; ven jde API bez typů enginu.
import PackageDescription

let package = Package(
    name: "AetherBridge",
    platforms: [.iOS("17.4")],
    products: [.library(name: "AetherBridge", targets: ["AetherBridge"])],
    dependencies: [
        .package(url: "https://github.com/superuser404notfound/AetherEngine", exact: "7.81.0"),
    ],
    targets: [
        .target(
            name: "AetherBridge",
            dependencies: [.product(name: "AetherEngine", package: "AetherEngine")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
