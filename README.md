# Fuze

Mediální klient pro iOS 26 (SwiftUI) pracující s addony kompatibilními s protokolem Stremio.
Vlastní implementace; neobsahuje kód ani grafiku jiné aplikace.

## Stav
- přidání a odebrání addonu přes adresu manifestu
- katalogy, vyhledávání, detail titulu, série a epizody
- seznam zdrojů, předání do aplikací Infuse a VLC
- přehrávač Fuze na libmpv (vlastní sestavení MPVKit, `Modules/MPVKit`): HDR10/HLG, Dolby Vision 5/8 (7 jako 8.1), Dolby Atmos (E-AC-3 do systému; od iOS 26 i TrueHD Atmos a DTS:X jako prostorový zvuk), výběr zvuku a titulků, titulky z addonů, rychlost, obraz v obraze bez přepínání výstupu
- volitelně další přehrávače v aplikaci: VLC (VLCKit 4) a AetherEngine (zkušebně; MKV přes AVPlayer, Dolby Vision, PGS)
- torrenty: vestavěný engine (`Modules/TorrentEngine`) a TorBox
- pokračování ve sledování, označení zhlédnutých dílů (i ručně přejetím)
- další epizoda: tlačítko a automatické spuštění, pokud addon posílá `bingeGroup`
- adresy addonů v Keychainu
- WebDAV (Basic ověření), včetně titulků ležících vedle videa
- metadata z TMDB s vlastním API klíčem (Nastavení)
- záložky Domů, Knihovna (Můj seznam, rozkoukané, WebDAV), Nastavení (addony, servery, TMDB)
- domovská obrazovka z widgetů: 7 stylů (banner, výběr, filmový pás, široké karty, klasická řada, žebříček, balíček karet), zdroje z katalogů addonů, Můj seznam, rozkoukané; editor s přetahováním, exportem a importem
- detail: trailery, obsazení, informace, kde sledovat (JustWatch přes TMDB), recenze a podobné tituly
- obraz v obraze (i automaticky při odchodu na plochu, s titulky), přehrávání jen na šířku, HDR passthrough, Trakt (scrobble, rozkoukané), synchronizace přes iCloud
- překlad titulků: Google, DeepL, překladač v iOS a offline model OPUS-MT (viz níže)

## Zatím chybí
- předpřeklad celého souboru u titulků vložených ve videu (MKV); ty se překládají s 8s předstihem

## Offline překlad titulků
Model OPUS-MT (Helsinki-NLP, CC BY 4.0) převedený do Core ML běží celý v telefonu.
Externí titulky (addon, WebDAV) se přeloží celé dopředu od aktuální pozice, vložené titulky
s předstihem. Repliky dialogu, popisy zvuků, jména mluvčích a hudba se překládají zvlášť,
VERZÁLKY se před překladem převedou na běžný text.

Balíček formátu 3 má dekodér s KV cache a výběr nejlepších tokenů přímo v modelu
(`scripts/convert_opus_mt.py`). Aplikace umí i starší formát 2, jen je pomalejší.

### Vydání modelů
Workflow **Offline translation model** (ruční spuštění) převede model a nahraje ho do vydání
spolu s `model.tar.sha256`, podle kterého aplikace stažený soubor ověří. Model i přesnost se
vybírají ze seznamu; když necháš značku prázdnou, doplní se podle tabulky:

| Varianta v aplikaci | model | tag | precision |
|---|---|---|---|
| Malý | `Helsinki-NLP/opus-mt-en-cs` | `opus-mt-en-cs-v3` | `int8` |
| Malý přesnější | `Helsinki-NLP/opus-mt-en-cs` | `opus-mt-en-cs-v3-fp16` | `fp16` |
| Velký | `Helsinki-NLP/opus-mt-tc-big-en-ces_slk` | `opus-mt-tc-big-en-ces-slk-v3` | `int8` |
| Velký úsporný | `Helsinki-NLP/opus-mt-tc-big-en-ces_slk` | `opus-mt-tc-big-en-ces-slk-v3-p6` | `palette6` |
| Velký přesnější | `Helsinki-NLP/opus-mt-tc-big-en-ces_slk` | `opus-mt-tc-big-en-ces-slk-v3-fp16` | `fp16` |

Dokud vydání v3 neexistuje, aplikace stáhne starší formát (kromě úsporné varianty).
Workflow **Offline translation export selftest** ověří skript na náhodném modelu bez stahování
(dekodér s cache = transformers, beam search = `generate()`, převod do Core ML).

### Testy
Logika titulků (normalizace, plán překladu, skládání vět, parser SRT/VTT/ASS), tar a tokenizér
se testují bez Xcode projektu:

```bash
xcrun swiftc -o logic-tests Fuze/Player/SubtitleText.swift Fuze/Player/SubtitleFile.swift Fuze/Player/SpeakerHints.swift Fuze/Player/NameDeclension.swift Fuze/Player/GenderAgreement.swift \
  Fuze/Services/TarReader.swift Fuze/Services/SentencePiece.swift Tests/LogicTests/main.swift && ./logic-tests
```

## Struktura
- `Fuze/` – aplikace (SwiftUI)
- `Modules/` – knihovny: MPVKit (vlastní sestavení mpv + FFmpeg), VLCKit, AetherBridge (AetherEngine), TorrentEngine; podrobnosti v [`Modules/README.md`](Modules/README.md)
- `Config/` – nastavení buildu (`Base.xcconfig`, místní `Local.xcconfig`)
- `scripts/` – stažení VLCKit, výběr přehrávačů do sestavení, převod modelů pro překlad
- `Tests/` – testy logiky titulků bez Xcode projektu

## Build

### GitHub Actions
Workflow `Build unsigned IPA` vytvoří artefakt `Fuze-unsigned-ipa` (nepodepsaná IPA k vlastnímu podepsání).

- Běžný build (každý push) obsahuje jen přehrávač Fuze (mpv), běží na Xcode 26 a trvá asi 6 minut.
- VLC a AetherEngine se přidají ručně: Actions → **Build unsigned IPA** → **Run workflow**, vyber větev a zaškrtni **vlc** / **aether**. S AetherEngine build běží na Xcode 27 (vyžaduje Swift 6.4) a trvá déle.
- O vynechání přehrávačů se stará `scripts/select-players.py [--vlc] [--aether]`, který před buildem vyjme jejich odkazy z projektu; kód je za `#if canImport(...)` a v Nastavení se pak nenabízejí.

### Mac a Xcode
Potřebuješ Mac s Xcode 26 nebo novějším (s AetherEngine Xcode 27). Projekt je v repozitáři hotový, nic se negeneruje.

```bash
git clone https://github.com/AnrielK/Fuze.git
cd Fuze
cp Config/Local.xcconfig.example Config/Local.xcconfig
Modules/TorrentEngine/build-ios.sh   # torrentový engine (potřebuje Go), jen pro build na iPhone
scripts/fetch-vlckit.sh              # VLCKit pro přehrávač VLC
open Fuze.xcodeproj
```

Bez Xcode 27 nebo bez VLCKit spusť před buildem `python3 scripts/select-players.py` (jen mpv), případně s `--vlc` / `--aether`.
Skript mění `Fuze.xcodeproj` v pracovní kopii, tu změnu necommituj.

1. Do `Config/Local.xcconfig` doplň `DEVELOPMENT_TEAM` (Team ID z Xcode → Settings → Accounts) a vlastní `PRODUCT_BUNDLE_IDENTIFIER`. S bezplatným Apple ID musí být bundle ID unikátní. Soubor se necommituje.
2. V Xcode vyber schéma **Fuze**, iPhone (kabelem, nebo simulátor) a dej Run (⌘R). Při prvním otevření Xcode stáhne zkompilované MPVKit (`Modules/MPVKit`) a balíčky AetherEngine.
3. Na iPhonu zapni Režim pro vývojáře (Nastavení → Soukromí a zabezpečení) a povol svůj certifikát (Nastavení → Obecné → Správa VPN a zařízení).

Nové soubory přidávej přímo v Xcode do skupiny `Fuze`, aby se dostaly do projektu.
S bezplatným Apple ID platí podpis 7 dní, pak appku z Xcode nainstaluj znovu.
