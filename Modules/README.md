# Modules

Knihovny aplikace na jednom místě: přehrávače, FFmpeg a torrentový engine.

| Složka | Co to je | Jak se dostane do projektu |
| --- | --- | --- |
| `MPVKit/` | mpv (přehrávač Fuze) s výstupem `vo_avfoundation` pro PiP – obal forku Streamyfin `Alexk2309/MPVKit` 0.41.0-av5 | lokální Swift balíček; zkompilovaná knihovna (libmpv + FFmpeg n8.1) se stahuje z vydání `mpv-ios/MPVKit` |
| `FFmpeg/` | hlavičky FFmpeg n8.1 (stejná verze jako v MPVKit) pro VoiceGender, FrameGrabber a SubtitleCacheReader | `Config/Base.xcconfig` (SWIFT_INCLUDE_PATHS) |
| `VLCKit/` | VLCKit 4 (přehrávač VLC v aplikaci) | `scripts/fetch-vlckit.sh` stáhne xcframework sem |
| `TorrentEngine/` | vestavěný torrentový engine (Go, anacrolix/torrent) jako statická knihovna `libtorrentengine.a` | `build-ios.sh` (potřebuje Go) ho sestaví do `TorrentEngine/build/`; linkuje se přes `Config/Base.xcconfig`, jen pro zařízení |
| `AetherBridge/` | most k AetherEngine (vlastní FFmpeg n9.1); engine se importuje jen interně, aby se jeho hlavičky netloukly s `FFmpeg/` | lokální Swift balíček |

VLC a AetherEngine jsou v sestavení volitelné: `scripts/select-players.py [--vlc] [--aether]`
(CI je bez nich, zapínají se při ručním spuštění workflow).
