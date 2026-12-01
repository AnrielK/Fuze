# Fuze

Mediální klient pro iOS 26 (SwiftUI) pracující s addony kompatibilními s protokolem Stremio.
Vlastní implementace; neobsahuje kód ani grafiku jiné aplikace.

## Stav (etapy 1 a 2)
- přidání a odebrání addonu přes adresu manifestu
- katalogy, vyhledávání, detail titulu, série a epizody
- seznam zdrojů, předání do Infuse / VLC
- přehrávač na libmpv (MPVKit, LGPL varianta): výběr zvuku a titulků, titulky z addonů, rychlost
- pokračování ve sledování, označení zhlédnutých dílů (i ručně přejetím)
- další epizoda: tlačítko a automatické spuštění, pokud addon posílá `bingeGroup`
- adresy addonů v Keychainu

## Zatím chybí
- HDR passthrough, Picture-in-Picture
- Trakt, WebDAV, synchronizace
- torrentové zdroje (pouze `infoHash`) se nezobrazují

## Build
GitHub Actions (`Build unsigned IPA`) vytvoří artefakt `Fuze-unsigned-ipa`.

Lokálně na Macu: `brew install xcodegen && xcodegen generate && open Fuze.xcodeproj`
