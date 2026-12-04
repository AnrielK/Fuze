// Testy logiky titulků a překladu, které nepotřebují UIKit.
// CI je zkompiluje spolu se soubory aplikace (viz .github/workflows/build.yml):
//   swiftc -o logic-tests Fuze/Player/SubtitleText.swift Fuze/Player/SubtitleFile.swift Fuze/Player/Cast.swift \
//     Fuze/Services/Glossary.swift Fuze/Services/LLMPrompt.swift Tests/LogicTests/main.swift
import Foundation

var failures = 0
var passed = 0

func check<T: Equatable>(_ actual: T, _ expected: T, _ name: String, line: Int = #line) {
    if actual == expected {
        passed += 1
    } else {
        failures += 1
        print("✗ \(name) (řádek \(line))\n    čekáno: \(expected)\n    je:     \(actual)")
    }
}

/// Přeloží plán „překladačem“, který jen označí text.
func fake(_ plan: SubtitleText.Plan) -> String { plan.assemble(plan.sources.map { "<\($0)>" }) }

// MARK: Normalizace

check(SubtitleText.normalize("<i>Hello</i>  there\r\n  <b>you</b> "), "Hello there\nyou", "HTML značky a mezery")
check(SubtitleText.normalize("{\\an8}Top\\Nline"), "Top\nline", "ASS styly a \\N")
check(SubtitleText.normalize("Tom &amp; Jerry&nbsp;!"), "Tom & Jerry !", "entity")
check(SubtitleText.normalize("\n\nHi\n\n"), "Hi", "prázdné řádky")
check(SubtitleText.normalize(SubtitleText.normalize("<i>A</i>\nB")), SubtitleText.normalize("<i>A</i>\nB"), "idempotentní")

// MARK: Plán překladu

check(fake(SubtitleText.plan("Where are you going?\nI don't know.")), "<Where are you going? I don't know.>",
      "dva řádky jedné repliky se spojí")
check(fake(SubtitleText.plan("- Where are you?\n- At home.")), "- <Where are you?>\n- <At home.>",
      "dialog se překládá po replikách")
check(fake(SubtitleText.plan("What?\n- Nothing.")), "<What?>\n- <Nothing.>", "dialog bez pomlčky u prvního")
check(fake(SubtitleText.plan("-Hey!\n-What?")), "-<Hey!>\n-<What?>", "pomlčka bez mezery")
check(fake(SubtitleText.plan("It was -5 degrees\n-- and cold")), "<It was -5 degrees -- and cold>", "není dialog")
check(fake(SubtitleText.plan("[door slams]")), "[<door slams>]", "zvuk v závorkách")
check(fake(SubtitleText.plan("(sighs) Fine, let's go.")), "(<sighs>) <Fine, let's go.>", "zvuk a text")
check(fake(SubtitleText.plan("JOHN: Get down!")), "JOHN: <Get down!>", "jméno mluvčího")
check(fake(SubtitleText.plan("Mr. Smith: hello")), "<Mr. Smith: hello>", "malá písmena nejsou jméno")
check(fake(SubtitleText.plan("♪ Never gonna stop ♪")), "♪ <Never gonna stop> ♪", "hudba")
check(fake(SubtitleText.plan("♪♪")), "♪♪", "jen noty")
check(SubtitleText.plan("♪♪").sources, [], "jen noty se nepřekládají")
check(SubtitleText.plan("1984").sources, [], "jen čísla")
check(fake(SubtitleText.plan("I CAN'T BELIEVE IT! WHERE IS HE?")), "<I can't believe it! Where is he?>", "verzálky")
check(fake(SubtitleText.plan("[GUNSHOT]")), "[<Gunshot>]", "verzálky v závorce")
check(SubtitleText.plan("OK").sources, ["Ok"], "krátké verzálky")
check(SubtitleText.plan("Hello there.").isPlain, true, "obyčejná věta")
check(SubtitleText.plan("- Hi.\n- Hello.").isPlain, false, "dialog není obyčejný")
check(SubtitleText.sentenceCase("WHAT DID I SAY? i'M FINE."), "What did I say? I'm fine.", "velké I")

check(SubtitleText.matchCapitalization("odpustíte mi?", to: "Will you forgive me?"), "Odpustíte mi?", "velké písmeno podle originálu")
check(SubtitleText.matchCapitalization("„ano,“ řekl.", to: "\"Yes,\" he said."), "„Ano,“ řekl.", "velké písmeno za uvozovkou")
check(SubtitleText.matchCapitalization("...a pak odešel.", to: "...and then he left."), "...a pak odešel.", "malé zůstane malé")

check(SubtitleText.looksBroken(". . . . . . . . . .", source: "Oh."), true, "zacyklené tečky")
check(SubtitleText.looksBroken("Ne, ne, ne!", source: "No, no, no!"), false, "opakování z originálu je v pořádku")
check(SubtitleText.looksBroken("ne ne ne ne ne", source: "No."), true, "opakované slovo")
check(SubtitleText.looksBroken("...", source: "..."), false, "originál bez písmen")
check(SubtitleText.looksBroken("Ach jo.", source: "Oh."), false, "krátký překlad")

check(SubtitleText.collapseEcho("Ano, ano.", source: "Yes."), "Ano.", "zdvojené Ano")
check(SubtitleText.collapseEcho("Ano, ano.", source: "Yes!"), "Ano!", "interpunkce z originálu")
check(SubtitleText.collapseEcho("Ne, ne.", source: "No, no."), "Ne, ne.", "zdvojení v originálu zůstane")
check(SubtitleText.collapseEcho("Ano, jistě.", source: "Yes."), "Ano, jistě.", "různá slova zůstanou")
check(SubtitleText.collapseEcho("Bye-bye.", source: "Byebye."), "Bye-bye.", "bez mezery nic")

// MARK: Skládání vět

let cues = [
    SubtitleCue(text: "I told you that", start: 0, end: 1.5),
    SubtitleCue(text: "we should go.", start: 1.6, end: 3),
    SubtitleCue(text: "- Why?\n- Because.", start: 3.2, end: 5),
    SubtitleCue(text: "And then", start: 5.1, end: 6),
]
check(SubtitleGrouping.nextGroup(cues, time: 0, isDone: { _ in false })?.map(\.text),
      ["I told you that", "we should go."], "věta přes dva titulky")
check(SubtitleGrouping.nextGroup(cues, time: 0, isDone: { $0.hasPrefix("I") || $0.hasPrefix("we") })?.map(\.text),
      ["- Why?\n- Because."], "dialog se nespojuje")
check(SubtitleGrouping.nextGroup(cues, time: 0, isDone: { !$0.hasPrefix("And") }) == nil, true,
      "nedokončená věta na konci čeká na další titulek")
check(SubtitleGrouping.nextGroup(cues, time: 0, isDone: { !$0.hasPrefix("And") }, complete: true)?.map(\.text),
      ["And then"], "celý soubor nečeká")
check(SubtitleGrouping.nextGroup(cues, time: 5, isDone: { _ in false }, complete: true, from: 5)?.map(\.text),
      ["- Why?\n- Because."], "předpřeklad začíná u aktuálního času")
check(SubtitleGrouping.nextGroup(cues, time: 5.5, isDone: { $0.hasPrefix("And") }, complete: true, from: 5.5)?.map(\.text),
      ["I told you that", "we should go."], "po konci pokračuje od začátku")
check(SubtitleGrouping.split("Řekl jsem ti, že bychom měli jít.", like: ["I told you that", "we should go."]),
      ["Řekl jsem ti,", "že bychom měli jít."], "rozdělení podle čárky")

let semaphore = DispatchSemaphore(value: 0)
// Odpojená úloha: top-level kód může běžet na hlavním vlákně, které čeká na semafor.
Task.detached {
    let dialog = await SubtitleGrouping.translate([cues[2]]) { "[\($0)]" }
    check(dialog, ["- [Why?]\n- [Because.]"], "překlad dialogu")
    let failed = await SubtitleGrouping.translate([cues[2]]) { _ in throw CocoaError(.featureUnsupported) }
    check(failed == nil, true, "chyba překladu vrátí nil")
    let notes = await SubtitleGrouping.translate([SubtitleCue(text: "♪", start: 0, end: 1)]) { _ in "x" }
    check(notes, ["♪"], "nic k překladu")
    semaphore.signal()
}
semaphore.wait()

// MARK: Soubory titulků

let srt = """
1
00:00:01,000 --> 00:00:02,500
<i>Hello</i> there.

2
00:00:03,000 --> 00:00:04,000 X1:0
- Hi.
- Bye.

3
00:01:00,000 --> 00:01:01,000

"""
let parsedSRT = SubtitleFile.parse(Data(srt.utf8), fileExtension: "srt")
check(parsedSRT.map(\.text), ["Hello there.", "- Hi.\n- Bye."], "SRT text")
check(parsedSRT.map(\.start), [1, 3], "SRT začátky")
check(parsedSRT.first?.end, 2.5, "SRT konec")

let vtt = "WEBVTT\n\nNOTE komentář\n\n00:01.000 --> 00:02.000 align:start\nFirst\n\nid2\n01:00:00.500 --> 01:00:01.000\nSecond\n"
check(SubtitleFile.parse(Data(vtt.utf8), fileExtension: "vtt").map(\.start), [1, 3600.5], "WebVTT časy")

let ass = """
[Script Info]
Title: test

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,{\\i1}Hello, world{\\i0}\\Nsecond line
Dialogue: 0,0:00:03.50,0:00:04.00,Default,,0,0,0,,{\\p1}m 0 0 l 100 0
"""
let parsedASS = SubtitleFile.parse(Data(ass.utf8), fileExtension: "ass")
check(parsedASS.map(\.text), ["Hello, world\nsecond line"], "ASS text s čárkou, bez kreslení")

check(SubtitleFile.decode(Data([0xEF, 0xBB, 0xBF] + Array("Ahoj".utf8))), "Ahoj", "UTF-8 s BOM")
check(SubtitleFile.decode(Data([0x43, 0x61, 0x66, 0xE9])), "Café", "Windows-1252")
check(abs((SubtitleFile.time("01:02:03,450") ?? 0) - 3723.45) < 1e-9, true, "čas SRT")

// MARK: Překlad

check(SubtitleText.leaksContext("... Ona... připravte mou loď.", source: "Get my ship ready."), true,
      "zbytek předchozí repliky")
check(SubtitleText.leaksContext("...a pak odešel.", source: "...and then he left."), false, "výpustka i v originálu")
check(SubtitleText.leaksContext("Připravte mou loď.", source: "Get my ship ready."), false, "bez výpustky")
check(SubtitleText.trimLeakedStart("... Ona... připravte mou loď.", source: "Get my ship ready."),
      "Připravte mou loď.", "zbytek předchozí repliky se ořízne")
check(SubtitleText.trimLeakedStart("…a pak odešel.", source: "…and then he left."), "…a pak odešel.", "výpustka v originálu zůstane")
let glossary = Glossary(entries: [GlossaryEntry(find: "šla jsem, jedla", replace: "chodila jsem, jedla"),
                                  GlossaryEntry(find: "Troye", replace: "Tróju"),
                                  GlossaryEntry(find: "  ", replace: "nic")])
check(glossary.apply("Šla jsem, jedla a plavala."), "Chodila jsem, jedla a plavala.", "náhrada s velkým písmenem")
check(glossary.apply("Pak šla jsem,\njedla"), "Pak chodila jsem, jedla", "náhrada přes zalomení řádku")
check(glossary.apply("Nechal bys Troye shořet?"), "Nechal bys Tróju shořet?", "náhrada slova")
check(glossary.apply("Troyeville"), "Troyeville", "jen celá slova")
check(glossary.entries.count, 3, "prázdná náhrada se nepoužije, ale zůstane v seznamu")
// Jazykový model: zadání a čtení odpovědi.
let userJSON = LLMPrompt.user(lines: ["Do you love me, brother?", "- Yes.\n- No."],
                              previous: [("Drop sail!", "Spusťte plachtu!")],
                              characters: [("Helen", .female), ("Paris", .male)])
check(userJSON.contains("\"gender\":\"female\""), true, "postavy v zadání")
check(userJSON.contains("Spusťte plachtu!"), true, "předchozí překlad v zadání")
check(LLMPrompt.parse("{\"lines\": [\"Miluješ mě, bratře?\", \"- Ano.\\n- Ne.\"]}", count: 2) ?? [],
      ["Miluješ mě, bratře?", "- Ano.\n- Ne."], "odpověď JSON")
check(LLMPrompt.parse("```json\n[\"Ano.\"]\n```", count: 1) ?? [], ["Ano."], "odpověď v bloku kódu")
check(LLMPrompt.parse("{\"lines\": [\"Ano.\"]}", count: 2) == nil, true, "nesedí počet řádků")
check(LLMPrompt.parse("{\"lines\": [{\"id\": 1, \"text\": \"Ano.\"}]}", count: 1) ?? [], ["Ano."], "řádky jako objekty")
check(LLMPrompt.system(target: "cs").contains("Czech"), true, "cílový jazyk v zadání")
check(SubtitleText.packetText("0,0,Default,,0,0,0,,{\\i1}Do you love me,\\Nbrother?{\\i0}", ass: true),
      "Do you love me,\nbrother?", "text paketu ASS")
check(SubtitleText.packetText("<i>Drop sail!</i>", ass: false), "Drop sail!", "text paketu SRT")
check(SubtitleText.looseKey("- Yes.\n- No!"), SubtitleText.looseKey("-Yes. -No"), "volné porovnání")
print(failures == 0 ? "✓ všech \(passed) testů prošlo" : "✗ \(failures) selhalo, \(passed) prošlo")
exit(failures == 0 ? 0 : 1)
