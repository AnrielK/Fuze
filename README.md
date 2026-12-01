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

## Zatím chybí
- HDR passthrough, Picture-in-Picture
- Trakt, synchronizace
- torrentové zdroje (pouze `infoHash`) se nezobrazují

## Build

### GitHub Actions
Workflow `Build unsigned IPA` vytvoří artefakt `Fuze-unsigned-ipa` (nepodepsaná IPA k vlastnímu podepsání).

### Mac a Xcode
Potřebuješ Mac s Xcode 26 nebo novějším. Projekt je v repozitáři hotový, nic se negeneruje.

```bash
git clone https://github.com/AnrielK/Fuze.git
cd Fuze
cp Config/Local.xcconfig.example Config/Local.xcconfig
open ios-scc.xcodeproj
```

1. Do `Config/Local.xcconfig` doplň `DEVELOPMENT_TEAM` (Team ID z Xcode → Settings → Accounts) a vlastní `PRODUCT_BUNDLE_IDENTIFIER`. S bezplatným Apple ID musí být bundle ID unikátní. Soubor se necommituje.
2. V Xcode vyber schéma **Fuze**, iPhone (kabelem, nebo simulátor) a dej Run (⌘R). Při prvním otevření Xcode stáhne balíček MPVKit.
3. Na iPhonu zapni Režim pro vývojáře (Nastavení → Soukromí a zabezpečení) a povol svůj certifikát (Nastavení → Obecné → Správa VPN a zařízení).

Nové soubory přidávej přímo v Xcode do skupiny `Fuze`, aby se dostaly do projektu.
S bezplatným Apple ID platí podpis 7 dní, pak appku z Xcode nainstaluj znovu.
