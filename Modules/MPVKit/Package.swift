// swift-tools-version:5.9
// VYGENEROVÁNO workflow „Build MPVKit“ (Modules/MPVKit/scripts/render-package.py) – needitovat ručně.
// libmpv a FFmpeg zkompilované z edde746/mpv-build 4e239b8eadf5 (+ patche Modules/MPVKit/patches),
// ostatní knihovny převzaté z jeho vydání; všechno leží ve vydání mpvkit-1-4e239b8 repa Fuze.

import PackageDescription

let package = Package(
    name: "MPVKit",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "MPVKit-GPL", targets: ["MPVKit"]),
    ],
    targets: [
        .target(
            name: "MPVKit",
            dependencies: [
                "Libmpv", "_FFmpeg", "Libuchardet", "Libbluray",
            ],
            path: "Sources/MPVKit",
            // The licence texts of every component the package links (scripts/licenses.py apple). Every app that
            // links MPVKit embeds them in MPVKit__MPVKit.bundle under licenses/<component>/.
            resources: [.copy("licenses")],
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("AppKit", .when(platforms: [.macOS])),
                .linkedFramework("UIKit", .when(platforms: [.iOS, .tvOS])),
                .linkedFramework("CoreAudio"),
            ]
        ),
        .target(
            name: "_FFmpeg",
            dependencies: [
                "Libavcodec", "Libavdevice", "Libavfilter", "Libavformat", "Libavutil", "Libswresample", "Libswscale",
                "Libssl", "Libcrypto", "Libass", "Libfreetype", "Libfribidi", "Libharfbuzz",
                "MoltenVK", "Libshaderc_combined", "lcms2", "Libplacebo", "Libdovi", "Libunibreak",
                "Libdav1d", "Libuavs3d"
            ],
            path: "Sources/_FFmpeg",
            linkerSettings: [
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreText"),
                .linkedFramework("Metal"),
                .linkedFramework("Security"),
                .linkedFramework("VideoToolbox"),
                .linkedLibrary("bz2"),
                .linkedLibrary("iconv"),
                .linkedLibrary("expat"),
                .linkedLibrary("resolv"),
                .linkedLibrary("xml2"),
                .linkedLibrary("z"),
                .linkedLibrary("c++"),
            ]
        ),

        .binaryTarget(
            name: "Libunibreak",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libunibreak.xcframework.zip",
            checksum: "001087c0e927ae00f604422b539898b81eb77230ea7700597b70393cd51e946c"
        ),
        .binaryTarget(
            name: "Libfreetype",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libfreetype.xcframework.zip",
            checksum: "f2840aba1ce35e51c0595557eee82c908dac8e32108ecc0661301c06061e051c"
        ),
        .binaryTarget(
            name: "Libfribidi",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libfribidi.xcframework.zip",
            checksum: "4a55513792ef7a17893875f74cc84c56f3657e8768c07a7a96f563a11dc4b743"
        ),
        .binaryTarget(
            name: "Libharfbuzz",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libharfbuzz.xcframework.zip",
            checksum: "91558d8497d9d97bc11eeef8b744d104315893bfee8f17483d8002e14565f84b"
        ),
        .binaryTarget(
            name: "Libass",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libass.xcframework.zip",
            checksum: "b3573eaf3e3c4c979d57cd0da79e3fd0ef18cce32eeffab0748b4993d0c88b71"
        ),
        .binaryTarget(
            name: "Libbluray",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libbluray.xcframework.zip",
            checksum: "bc037d34e2b0b5ab7f202fb371f5fb298136cc66fdf406c2172185d06f53f18d"
        ),
        .binaryTarget(
            name: "Libcrypto",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libcrypto.xcframework.zip",
            checksum: "b1147e8ef1ce59b1cc2ff1096cec9228d74f26dc7b32d99f09e0444fd801211c"
        ),
        .binaryTarget(
            name: "Libssl",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libssl.xcframework.zip",
            checksum: "a99b6c21e941b960e3de4008ed105319257634060996f362779ad7ecec5b0a72"
        ),
        .binaryTarget(
            name: "Libuavs3d",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libuavs3d.xcframework.zip",
            checksum: "bd5256081486d16c51c868d755bf70266c424b54c895269580de44ec6707f789"
        ),
        .binaryTarget(
            name: "Libdovi",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libdovi.xcframework.zip",
            checksum: "e693e239808350868e79c5448ef9f02e2716bc822dd8632a41a368a1eae5ca7d"
        ),
        .binaryTarget(
            name: "MoltenVK",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/MoltenVK.xcframework.zip",
            checksum: "9bd1ca1e4563bacd25d6e55d37b10341d50b2601bc2684bc332188e79daa2b79"
        ),
        .binaryTarget(
            name: "Libshaderc_combined",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libshaderc_combined.xcframework.zip",
            checksum: "758047b615708575b580eb960a2d083f760a29dc462d6eaa360416c946ce433b"
        ),
        .binaryTarget(
            name: "lcms2",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/lcms2.xcframework.zip",
            checksum: "dc0dce0606f6ab6841a8ec5a6bd4448e2f3ef00661a050460f806c9393dc6982"
        ),
        .binaryTarget(
            name: "Libplacebo",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libplacebo.xcframework.zip",
            checksum: "3b2bd57b82549566963effadf0891a141448d9f89c7d48fca0b8f823b854bac6"
        ),
        .binaryTarget(
            name: "Libdav1d",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libdav1d.xcframework.zip",
            checksum: "7965ecf274af5448fa830bc1fec4e78257cf1d7509ed1cd95e32023b7bdff965"
        ),
        .binaryTarget(
            name: "Libavcodec",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libavcodec.xcframework.zip",
            checksum: "e0681af663c11c5f2395b548b8608460dd8db7549b35d9a091158ffb3f3b1b7f"
        ),
        .binaryTarget(
            name: "Libavdevice",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libavdevice.xcframework.zip",
            checksum: "ab5fac68782341ebf81960829b8a1f7bfdd6f084973b35be96bec3b66d58d103"
        ),
        .binaryTarget(
            name: "Libavformat",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libavformat.xcframework.zip",
            checksum: "89a94b28da9641ccef7f4d9694666b486a0a433a7365a1bfbc9d73c5835b453b"
        ),
        .binaryTarget(
            name: "Libavfilter",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libavfilter.xcframework.zip",
            checksum: "e87465bccc23f31d9702bd72fcfcdd15b817fc1bbc08984d1da7d5c8152a6f5a"
        ),
        .binaryTarget(
            name: "Libavutil",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libavutil.xcframework.zip",
            checksum: "4e31e8e287fef61d0db303dc39609a40437c9f50d13e1ef2b3a664a48edb5e21"
        ),
        .binaryTarget(
            name: "Libswresample",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libswresample.xcframework.zip",
            checksum: "8f59d5a78e9f1035acc2e815d0ff46219ce8370aa5bb1a239205e5670068e270"
        ),
        .binaryTarget(
            name: "Libswscale",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libswscale.xcframework.zip",
            checksum: "aefa91552b52fe6411f625abed316f6eb383e80933b747750559731833553eaf"
        ),
        .binaryTarget(
            name: "Libuchardet",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libuchardet.xcframework.zip",
            checksum: "503202caa0dafb6996b2443f53408a713b49f6c2d4a26d7856fd6143513a50d7"
        ),
        .binaryTarget(
            name: "Libmpv",
            url: "https://github.com/AnrielK/Fuze/releases/download/mpvkit-1-4e239b8/Libmpv.xcframework.zip",
            checksum: "24d6d44e6987ec2fbc721e7ed29e396458f62ad1ac9aeae29fa771401124a013"
        ),
    ]
)
