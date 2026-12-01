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
Potřebuješ Mac s Xcode 26 nebo novějším a [Homebrew](https://brew.sh).

```bash
git clone https://github.com/AnrielK/Fuze.git
cd Fuze
./scripts/mac-setup.sh
```

Skript nainstaluje XcodeGen, vytvoří `Config/Local.xcconfig`, vygeneruje `Fuze.xcodeproj` a otevře ho.

1. Do `Config/Local.xcconfig` doplň `DEVELOPMENT_TEAM` (Team ID z Xcode → Settings → Accounts) a vlastní `PRODUCT_BUNDLE_IDENTIFIER`. S bezplatným Apple ID musí být bundle ID unikátní.
2. Spusť znovu `xcodegen generate` (nebo `./scripts/mac-setup.sh`), aby se nastavení načetlo.
3. V Xcode vyber iPhone (připojený kabelem, nebo simulátor) a dej Run (⌘R). Při prvním otevření Xcode stáhne balíček MPVKit, chvíli to trvá.
4. Na iPhonu povol vývojářský režim (Nastavení → Soukromí a zabezpečení → Režim pro vývojáře) a důvěřuj svému certifikátu (Nastavení → Obecné → Správa VPN a zařízení).

Projekt `Fuze.xcodeproj` se generuje z `project.yml` a necommituje se. Po přidání nebo přejmenování souborů spusť `xcodegen generate`.
S bezplatným Apple ID platí podpis 7 dní, pak appku z Xcode nainstaluj znovu.
