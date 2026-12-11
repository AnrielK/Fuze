# Modules

Knihovny aplikace na jednom místě: přehrávače a torrentový engine.

| Složka | Co to je | Jak se dostane do projektu |
| --- | --- | --- |
| `MPVKit/` | mpv (přehrávač Fuze) – **vlastní sestavení**: `vo_avfoundation` (PiP), HDR10/HLG přes EDR, Dolby Vision 5/8.1/8.4 (7 → 8.1) přes VideoToolbox, průchod AC-3/E-AC-3 s Atmosem do systému, od iOS 26 TrueHD Atmos a DTS:X jako prostorový zvuk. Skripty a patche z `edde746/mpv-build` (verze v `upstream.env`), vlastní patche do `patches/mpv` a `patches/ffmpeg`. Obsahuje i FFmpeg (moduly `Libavcodec`, `Libavformat`…) pro VoiceGender, FrameGrabber a SubtitleCacheReader. | workflow **Build MPVKit** (spustí se po změně `upstream.env`, `patches/` nebo `scripts/`) zkompiluje libmpv a FFmpeg, všechno nahraje do vydání `mpvkit-*` a commitne vygenerovaný `Package.swift`; lokální Swift balíček |
| `VLCKit/` | VLCKit 4 (přehrávač VLC v aplikaci) | `scripts/fetch-vlckit.sh` stáhne xcframework sem |
| `TorrentEngine/` | vestavěný torrentový engine (Go, anacrolix/torrent) jako statická knihovna `libtorrentengine.a` | `build-ios.sh` (potřebuje Go) ho sestaví do `TorrentEngine/build/`; linkuje se přes `Config/Base.xcconfig`, jen pro zařízení |
| `AetherBridge/` | most k AetherEngine (vlastní FFmpeg n9.1); engine se importuje jen interně, aby se jeho hlavičky netloukly s FFmpeg z MPVKit | lokální Swift balíček |

VLC a AetherEngine jsou v sestavení volitelné: `scripts/select-players.py [--vlc] [--aether]`
(CI je bez nich, zapínají se při ručním spuštění workflow).
