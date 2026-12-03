# Fuze

Mediální klient pro iOS 26 (SwiftUI) pracující s addony kompatibilními s protokolem Stremio.
Vlastní implementace; neobsahuje kód ani grafiku jiné aplikace.

## Stav
- přidání a odebrání addonu přes adresu manifestu
- katalogy, vyhledávání, detail titulu, série a epizody
- seznam zdrojů, předání do Infuse / VLC
- přehrávač na libmpv (MPVKit, LGPL varianta): výběr zvuku a titulků, titulky z addonů, rychlost
- pokračování ve sledování, označení zhlédnutých dílů (i ručně přejetím)
- další epizoda: tlačítko a automatické spuštění, pokud addon posílá `bingeGroup`
- adresy addonů v Keychainu
- WebDAV (Basic ověření), včetně titulků ležících vedle videa
- metadata z TMDB s vlastním API klíčem (Nastavení)
- záložky Domů, Knihovna (Můj seznam, rozkoukané, WebDAV), Nastavení (addony, servery, TMDB)
- domovská obrazovka z widgetů: 7 stylů (banner, výběr, filmový pás, široké karty, klasická řada, žebříček, balíček karet), zdroje z katalogů addonů, Můj seznam, rozkoukané; editor s přetahováním, exportem a importem
- detail: trailery, obsazení, informace, kde sledovat (JustWatch přes TMDB), recenze a podobné tituly
- obraz v obraze, HDR passthrough, Trakt (scrobble, rozkoukané), synchronizace přes iCloud
- překlad titulků: Google, DeepL, překladač v iOS a offline model OPUS-MT (viz níže)

## Zatím chybí
- torrentové zdroje (pouze `infoHash`) se nezobrazují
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

## Build

### GitHub Actions
Workflow `Build unsigned IPA` vytvoří artefakt `Fuze-unsigned-ipa` (nepodepsaná IPA k vlastnímu podepsání).

### Mac a Xcode
Potřebuješ Mac s Xcode 26 nebo novějším. Projekt je v repozitáři hotový, nic se negeneruje.

```bash
git clone https://github.com/AnrielK/Fuze.git
cd Fuze
cp Config/Local.xcconfig.example Config/Local.xcconfig
open Fuze.xcodeproj
```

1. Do `Config/Local.xcconfig` doplň `DEVELOPMENT_TEAM` (Team ID z Xcode → Settings → Accounts) a vlastní `PRODUCT_BUNDLE_IDENTIFIER`. S bezplatným Apple ID musí být bundle ID unikátní. Soubor se necommituje.
2. V Xcode vyber schéma **Fuze**, iPhone (kabelem, nebo simulátor) a dej Run (⌘R). Při prvním otevření Xcode stáhne balíček MPVKit.
3. Na iPhonu zapni Režim pro vývojáře (Nastavení → Soukromí a zabezpečení) a povol svůj certifikát (Nastavení → Obecné → Správa VPN a zařízení).

Nové soubory přidávej přímo v Xcode do skupiny `Fuze`, aby se dostaly do projektu.
S bezplatným Apple ID platí podpis 7 dní, pak appku z Xcode nainstaluj znovu.
