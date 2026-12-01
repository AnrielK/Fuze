# Fuze

Mediální klient pro iOS 26 (SwiftUI) pracující s addony kompatibilními s protokolem Stremio.
Vlastní implementace; neobsahuje kód ani grafiku jiné aplikace.

## Stav (etapa 1)
- přidání a odebrání addonu přes adresu manifestu
- katalogy, vyhledávání, detail titulu, série a epizody
- seznam zdrojů, přehrávání přes AVPlayer, předání do Infuse / VLC

## Zatím chybí
- přehrávač na libmpv (MKV a další formáty), titulky
- historie a pokračování ve sledování, Trakt, WebDAV, synchronizace
- torrentové zdroje (pouze `infoHash`) se nezobrazují

## Build
GitHub Actions (`Build unsigned IPA`) vytvoří artefakt `Fuze-unsigned-ipa`.

Lokálně na Macu: `brew install xcodegen && xcodegen generate && open Fuze.xcodeproj`
