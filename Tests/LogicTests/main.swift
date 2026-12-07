// Testy logiky titulků a offline překladu, které nepotřebují UIKit ani Core ML.
// CI je zkompiluje spolu se soubory aplikace (viz .github/workflows/build.yml):
//   swiftc -o logic-tests Fuze/Player/SubtitleText.swift Fuze/Player/SubtitleFile.swift Fuze/Player/SpeakerHints.swift Fuze/Player/NameDeclension.swift Fuze/Player/GenderAgreement.swift \
//     Fuze/Services/TarReader.swift Fuze/Services/SentencePiece.swift Fuze/Services/AddressPrompt.swift Tests/LogicTests/main.swift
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

// MARK: Tar

func tarHeader(_ name: String, size: Int, type: UInt8) -> Data {
    var header = Data(count: 512)
    header.replaceSubrange(0..<name.utf8.count, with: Array(name.utf8))
    let sizeField = Array(String(format: "%011o", size).utf8) + [0]
    header.replaceSubrange(124..<136, with: sizeField)
    header[156] = type
    header.replaceSubrange(257..<263, with: Array("ustar\0".utf8))
    return header
}

do {
    let root = FileManager.default.temporaryDirectory.appending(path: "fuze-tar-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let big = Data((0..<(TarReader.chunkSize * 2 + 123)).map { UInt8($0 % 251) })
    var archive = Data()
    archive += tarHeader("Model.mlmodelc/", size: 0, type: UInt8(ascii: "5"))
    archive += tarHeader("Model.mlmodelc/weight.bin", size: big.count, type: UInt8(ascii: "0"))
    archive += big + Data(count: (512 - big.count % 512) % 512)
    archive += tarHeader("../evil.txt", size: 4, type: UInt8(ascii: "0")) + Data("evil".utf8) + Data(count: 508)
    archive += tarHeader("tokenizer.json", size: 2, type: UInt8(ascii: "0")) + Data("{}".utf8) + Data(count: 510)
    archive += Data(count: 1024)
    let file = root.appending(path: "model.tar")
    try archive.write(to: file)
    let out = root.appending(path: "out")
    try TarReader.extract(file, to: out)
    check(try Data(contentsOf: out.appending(path: "Model.mlmodelc/weight.bin")), big, "tar: velký soubor po blocích")
    check(try String(contentsOf: out.appending(path: "tokenizer.json"), encoding: .utf8), "{}", "tar: soubor za velkým")
    check(FileManager.default.fileExists(atPath: root.appending(path: "evil.txt").path), false, "tar: cesta mimo cíl")
    // Uříznutý archiv musí skončit chybou, ne tichým neúplným modelem.
    try archive.prefix(512 * 3).write(to: file)
    var threw = false
    do { try TarReader.extract(file, to: root.appending(path: "out2")) } catch { threw = true }
    check(threw, true, "tar: uříznutý archiv")
    try? FileManager.default.removeItem(at: root)
} catch {
    failures += 1
    print("✗ tar: \(error)")
}

// MARK: SentencePiece a oslovení

let sp = SentencePiece(scores: ["▁Hello": -1, "▁he": -2, "llo": -2, "▁": -3, "H": -5, "e": -5, "l": -5, "o": -5,
                                ",": -4, "▁world": -1],
                       vocab: ["▁Hello": 10, "▁he": 11, "llo": 12, "▁": 13, ",": 14, "▁world": 15, "H": 16],
                       pad: 0, eos: 1, unk: 2)
check(sp.encode("Hello, world", prefix: 99, maxLength: 64), [99, 10, 14, 15, 1], "Viterbi + značka jazyka + EOS")
check(sp.encode("Hello, world", prefix: 99, extra: [7, 8], maxLength: 64), [99, 7, 8, 10, 14, 15, 1], "značky rodu za značkou jazyka")
check(sp.encode("Hello   world", maxLength: 64), [10, 15, 1], "víc mezer")
check(sp.encode("Hello Ž", maxLength: 64), [10, 13, 2, 1], "neznámý znak = unk")
check(sp.encode("Hello world Hello world", maxLength: 4), [10, 15, 10, 1], "oříznutí na délku")
check(sp.decode([10, 14, 15, 1, 0]), "Hello, world", "dekódování")

check(Formality.of("Kde jsi byl?"), -1, "tykání")
check(Formality.of("Kde jste byl?"), 1, "vykání")
check(Formality.of("Dej mi ty věci."), 0, "„ty“ jako ukazovací zájmeno se nepočítá")
check(Formality.choose(["Pojď sem, ať tě vidím.", "Pojďte sem, ať vás vidím."], scores: [-0.5, -0.6], scene: 2),
      "Pojďte sem, ať vás vidím.", "scéna s vykáním vybere vykání")
check(Formality.choose(["Pojď sem, ať tě vidím.", "Pojďte sem, ať vás vidím."], scores: [-0.5, -0.6], scene: 1),
      "Pojď sem, ať tě vidím.", "nejasná scéna nechá nejlepší")
check(Formality.choose(["Pojď sem, ať tě vidím.", "Pojďte sem, ať vás vidím."], scores: [-0.5, -0.9], scene: 3),
      "Pojď sem, ať tě vidím.", "o moc horší varianta se nevybere")

// MARK: Rod mluvčího a oslovených

check(CastGenders.tokens(of: "Helen of Troy"), ["helen", "troy"], "jméno postavy")
check(CastGenders.tokens(of: "Jack 'Bud' Smith (voice)"), ["jack", "bud", "smith"], "přezdívka a poznámka")
check(CastGenders.tokens(of: "King Priam"), ["priam"], "titul se vynechá")
let ambiguousCast = CastGenders(characters: [("Alex Smith", .male), ("Alex Brown", .female)])
check(ambiguousCast.gender(of: "alex"), nil, "jméno obou rodů se nepoužije")
check(ambiguousCast.gender(of: "brown"), .female, "příjmení zůstane")

let troy = CastGenders(characters: [("Helen", .female), ("Paris", .male), ("Hector", .male), ("King Priam", .male)])
let tracker = SpeakerTracker(cast: troy)
check(tracker.vocatives(in: "Helen, come with me.").gender, .female, "oslovení jménem")
check(tracker.vocatives(in: "Come here, Paris!").gender, .male, "oslovení na konci")
check(tracker.vocatives(in: "Hector, Paris, young princes, come.").gender, nil, "víc oslovených = bez nápovědy")
check(tracker.vocatives(in: "Excuse me, sir, is this your car?").gender, .male, "sir")
check(tracker.vocatives(in: "Yes, my lady.").gender, .female, "my lady")
check(tracker.vocatives(in: "Yes, sir. Thank you, sir.").gender, .male, "opakované oslovení")
check(tracker.vocatives(in: "Mr. Smith is here.").gender, nil, "Mr. v běžné větě")
check(tracker.vocatives(in: "Where is Helen?").gender, nil, "jméno, ale ne oslovení")
check(tracker.label(in: "HELEN: Wait!"), .female, "popisek postavy")
check(tracker.label(in: "MAN 2: Run!"), .male, "obecný popisek")
check(tracker.label(in: "Note: this"), nil, "malá písmena nejsou popisek")

var scene = SpeakerTracker(cast: troy)
let helen = scene.hint(for: [SubtitleCue(text: "Helen, come with me.", start: 0, end: 2)])
check([helen.speaker, helen.addressee], [nil, .female], "oslovená Helen")
check(helen.addresseeCertain, true, "oslovení je jisté")
let reply = scene.hint(for: [SubtitleCue(text: "I'm ready.", start: 2.5, end: 3.5)])
check([reply.speaker, reply.addressee], [.female, nil], "odpovídá oslovená")
check(reply.speakerCertain, false, "odpověď je jen odhad")
check(scene.speakerSource, .reply, "zdroj odhadu: odpověď")
var heardScene = SpeakerTracker(cast: troy)
_ = heardScene.hint(for: [SubtitleCue(text: "I came alone.", start: 0, end: 1)], voice: .female)
check(heardScene.speakerSource, .voice, "zdroj odhadu: hlas")
let back = scene.hint(for: [SubtitleCue(text: "Then let's go, Paris.", start: 4, end: 5)])
check(back.addressee, .male, "další oslovení")
let late = scene.hint(for: [SubtitleCue(text: "I came alone.", start: 30, end: 31)])
check(late.isEmpty, true, "po pauze bez odhadu")
let dialog = scene.hint(for: [SubtitleCue(text: "- Hi.\n- Hello.", start: 31.5, end: 33)])
check(dialog.isEmpty, true, "dialog v jednom titulku bez odhadu")
let both = GenderHint(speaker: .female, addressee: .male)
check(both.prime(for: "I was so worried about you."), "I am a woman.", "o sobě: rod mluvčího")
check(both.prime(for: "Were you there alone?"), "You are a man.", "oslovení: rod oslovovaného")
check(both.prime(for: "It's raining."), "", "bez já a ty bez nápovědy")
check(GenderHint(speaker: nil, addressee: .female).prime(for: "I'm ready."), "", "neznámý mluvčí")
check(GenderHint().prime(for: "I came alone."), "", "bez nápovědy")

// MARK: Skloňování jmen

typealias Pád = NameDeclension.Case
func forms(_ name: String, _ gender: Gender) -> [String] {
    [Pád.genitive, .dative, .vocative, .instrumental, .possessive("ův")].map {
        NameDeclension.form(of: name, gender: gender, case: gender == .female && $0 == .possessive("ův") ? .possessive("in") : $0)
    }
}
check(forms("Paris", .male), ["Parise", "Parisovi", "Parisi", "Parisem", "Parisův"], "Paris")
check(forms("Hector", .male), ["Hectora", "Hectorovi", "Hectore", "Hectorem", "Hectorův"], "Hector")
check(forms("Jack", .male), ["Jacka", "Jackovi", "Jacku", "Jackem", "Jackův"], "Jack")
check(forms("Odysseus", .male), ["Odyssea", "Odysseovi", "Odyssee", "Odysseem", "Odysseův"], "Odysseus")
check(NameDeclension.form(of: "Menelaus", gender: .male, case: .nominative), "Menelaus", "1. pád jména na -us")
check(forms("Achilles", .male), ["Achilla", "Achillovi", "Achille", "Achillem", "Achillův"], "Achilles")
check(forms("Charles", .male), ["Charlese", "Charlesovi", "Charlesi", "Charlesem", "Charlesův"], "Charles není řecké")
check(forms("Bruno", .male), ["Bruna", "Brunovi", "Bruno", "Brunem", "Brunův"], "Bruno")
check(forms("Harry", .male), ["Harryho", "Harrymu", "Harry", "Harrym", "Harryho"], "Harry")
check(forms("Mike", .male), ["Mika", "Mikovi", "Miku", "Mikem", "Mikův"], "Mike")
check(forms("Michael", .male), ["Michaela", "Michaelovi", "Michaeli", "Michaelem", "Michaelův"], "Michael")
check(forms("Anna", .female), ["Anny", "Anně", "Anno", "Annou", "Annin"], "Anna")
check(forms("Sára", .female), ["Sáry", "Sáře", "Sáro", "Sárou", "Sářin"], "Sára")
check(forms("Erika", .female), ["Eriky", "Erice", "Eriko", "Erikou", "Eričin"], "Erika")
check(forms("Julia", .female), ["Julie", "Julii", "Julie", "Julií", "Juliin"], "Julia")
check(forms("Briseis", .female), ["Briseis", "Briseis", "Briseis", "Briseis", "Briseisin"], "Briseis se neskloňuje")
check(forms("Helen", .female), ["Helen", "Helen", "Helen", "Helen", "Helenin"], "Helen")

let troyNames: [String: Gender] = ["paris": .male, "hector": .male, "helen": .female, "briseis": .female, "will": .male]
let swap = NameDeclension.substitute("Paris, I went there with Hector and Helen.", names: troyNames)
check(swap.text, "Boris, I went there with Igor and Anna.", "zástupná jména")
check(NameDeclension.restore("Borisi, šel jsem tam s Igorem a Annou.", swap), "Parisi, šel jsem tam s Hectorem a Helen.",
      "zpětné dosazení pádů")
let female = NameDeclension.substitute("Briseis was tired. This is Briseis's room.", names: troyNames)
check(NameDeclension.restore("Anna byla unavená. Tohle je Annin pokoj.", female), "Briseis byla unavená. Tohle je Briseisin pokoj.",
      "ženské jméno a přivlastnění")
check(NameDeclension.restore("Byla unavená.", female) == nil, true, "chybějící zástupné jméno = přeložit bez nahrazení")
check(NameDeclension.substitute("Will you come?", names: troyNames).isEmpty, true, "běžné slovo na začátku věty")
check(NameDeclension.substitute("Ask Boris and Paris.", names: troyNames).text, "Ask Boris and Igor.",
      "zástupné jméno, které už ve větě je, se přeskočí")
check(NameDeclension.restore("Dal jsem meč Borisovi. Borisův dům.", NameDeclension.substitute("I gave Paris a sword. Paris's house.", names: troyNames)),
      "Dal jsem meč Parisovi. Parisův dům.", "3. pád a přivlastnění")
check(CastGenders(characters: [("Helen of Troy", .female), ("Paris", .male)]).givenNames, ["helen": .female, "paris": .male],
      "křestní jména bez míst")

// MARK: Oprava rodu

func agree(_ text: String, _ speaker: Gender?, _ addressee: Gender?) -> String {
    GenderAgreement.apply(text, speaker: speaker, addressee: addressee, protected: ["paris"])
}
check(agree("Šel jsem, jedl a plaval jsem v moři...", .female, nil), "Šla jsem, jedla a plavala jsem v moři...", "příčestí mluvčí ženy")
check(agree("Chceš, abych šla?", .male, nil), "Chceš, abych šel?", "abych + mužský rod")
check(agree("Tento týden jsem udělal spoustu chyb.", .female, nil), "Tento týden jsem udělala spoustu chyb.", "udělala")
check(agree("Neměla bys tu být.", .female, .male), "Neměl bys tu být.", "oslovený muž")
check(agree("Myslel jsem, že jsi odešel.", .female, .female), "Myslela jsem, že jsi odešla.", "dvě věty, dva rody")
check(agree("Řekl jsem mu, že on přišel.", .female, nil), "Řekla jsem mu, že on přišel.", "třetí osoba se nemění")
check(agree("Jsem unavený a rád tě vidím.", .female, nil), "Jsem unavená a ráda tě vidím.", "přídavné jméno a rád")
check(agree("Jsi připravená?", nil, .male), "Jsi připravený?", "oslovený muž, přídavné jméno")
check(agree("Mám rád velký dům, jsem doma.", .female, nil), "Mám ráda velký dům, jsem doma.", "přívlastek se nemění")
check(agree("Byl jsem v hotelu a šel jsem dál.", .female, nil), "Byla jsem v hotelu a šla jsem dál.", "dál není příčestí")
check(agree("Byla to síla, kterou jsem měla.", .male, nil), "Byla to síla, kterou jsem měl.", "síla zůstane, věta bez jsem taky")
check(agree("Viděl jsem Paris.", .female, nil), "Viděla jsem Paris.", "jméno se nemění")
check(agree("Šel jsem domů.", nil, .female), "Šel jsem domů.", "bez rodu mluvčího beze změny")
check(agree("Než jsi přišel do Sparty, byl jsem duch.", .female, nil), "Než jsi přišel do Sparty, byla jsem duch.",
      "obě osoby: rozdělení po čárce")
check(agree("Než jsi přišel do Sparty, byl jsem duch.", .female, .male), "Než jsi přišel do Sparty, byla jsem duch.",
      "obě osoby, oba rody")

var duo = SpeakerTracker(cast: troy)
_ = duo.hint(for: [SubtitleCue(text: "Where are you going?", start: 0, end: 1)], voice: .male)
let helenFirst = duo.hint(for: [SubtitleCue(text: "Away.", start: 1.5, end: 2)], voice: .female)
check([helenFirst.addressee], [.male], "odpověď muži")
check(helenFirst.addresseeCertain, true, "obojí z hlasu = jisté")
let helenAgain = duo.hint(for: [SubtitleCue(text: "Far away.", start: 2.5, end: 3)], voice: .female)
check([helenAgain.addressee], [.male], "stejná mluvčí oslovuje stále muže")
var later = SpeakerTracker(cast: troy)
_ = later.hint(for: [SubtitleCue(text: "Last night was a mistake.", start: 0, end: 2)], voice: .female)
let paris = later.hint(for: [SubtitleCue(text: "That's what you said last night.", start: 6, end: 8)], voice: .male)
check([paris.addressee], [.female], "hlasy se střídají i po pauze 4 s")
var opening = SpeakerTracker(cast: troy)
let first = opening.hint(for: [SubtitleCue(text: "You shouldn't be here.", start: 0, end: 2)], voice: .female, next: .male)
check([first.addressee], [.male], "oslovený podle toho, kdo hned odpoví")
check(first.addresseeCertain, true, "odpovídající hlas je jistý")

// Otisk hlasu: dva muži v rozhovoru.
func voicePrint(_ angle: Float) -> [Float] { [cos(angle), sin(angle), 0] }
var men = SpeakerTracker(cast: troy)
_ = men.hint(for: [SubtitleCue(text: "You think you know something about love.", start: 0, end: 2)],
             voice: .male, voicePrint: voicePrint(0))
let hector = men.hint(for: [SubtitleCue(text: "You spat on him when you brought her on this ship!", start: 2.5, end: 5)],
                      voice: .male, voicePrint: voicePrint(1.5))
check([hector.addressee], [.male], "jiný muž odpovídá muži")
check(hector.addresseeCertain, true, "podle otisku jisté")
let hectorAgain = men.hint(for: [SubtitleCue(text: "You'd let Troy burn for this woman?", start: 5.5, end: 7)],
                           voice: .male, voicePrint: voicePrint(1.4))
check([hectorAgain.addressee], [.male], "týž muž dál oslovuje muže")
var monologue = SpeakerTracker(cast: troy)
_ = monologue.hint(for: [SubtitleCue(text: "I came for you.", start: 0, end: 2)], voice: .male, voicePrint: voicePrint(0))
let same = monologue.hint(for: [SubtitleCue(text: "Were you afraid?", start: 2.5, end: 4)], voice: .male,
                          voicePrint: voicePrint(0.2))
check(same.addressee, nil, "týž muž, oslovený neznámý")
var uncertain = SpeakerTracker(cast: troy)
_ = uncertain.hint(for: [SubtitleCue(text: "I came for you.", start: 0, end: 2)], voice: .male, voicePrint: voicePrint(0))
let unsure = uncertain.hint(for: [SubtitleCue(text: "Were you afraid?", start: 2.5, end: 4)], voice: .male,
                            voicePrint: voicePrint(1.0))
check(unsure.addressee, nil, "nejistá shoda hlasu nic neurčí")
var asks = SpeakerTracker(cast: troy)
let question = asks.hint(for: [SubtitleCue(text: "Would you let Troy burn?", start: 0, end: 2)], voice: .male,
                         voicePrint: voicePrint(0), next: .male, nextPrint: voicePrint(1.6))
check([question.addressee], [.male], "odpoví jiný muž = oslovený muž")
check(asks.speakerSource, .voice, "zdroj mluvčího u otisku")
// Film: dva muži mají podobnost i 0,6; rozhodne srovnání s dřívější replikou téhož muže.
func unit(_ v: [Float]) -> [Float] { let l = v.reduce(0) { $0 + $1 * $1 }.squareRoot(); return v.map { $0 / l } }
let hectorPrint = unit([1, 0, 1.2]), parisPrint = unit([0, 1, 1.2])
check(SpeakerTracker.person(hectorPrint, parisPrint) == nil, true, "0,6 samo nic neurčí")
check(SpeakerTracker.person(unit([1, 0.1, 1.2]), parisPrint, earlier: [hectorPrint]) == .different, true,
      "hlas se víc podobá dřívější replice jiného muže")
check(SpeakerTracker.person([0.8, 0.6, 0], [0.74, 0.08, 0.6676], earlier: [[1, 0, 0]]) == .different, false,
      "tři repliky téhož muže nejsou jiný člověk")
var boat = SpeakerTracker(cast: troy)
_ = boat.hint(for: [SubtitleCue(text: "You roam from town to town.", start: 0, end: 2)], voice: .male, voicePrint: hectorPrint)
_ = boat.hint(for: [SubtitleCue(text: "You think you know something about love.", start: 2.5, end: 4)], voice: .male,
              voicePrint: parisPrint)
let spat = boat.hint(for: [SubtitleCue(text: "You spat on him!", start: 4.5, end: 6)], voice: .male,
                     voicePrint: unit([1, 0.1, 1.2]))
check([spat.addressee], [.male], "loď: Hektor odpovídá Parisovi")
// Šepot téže ženy vychází „jiný hlas“ jen podle srovnání s dřívější replikou: rod osloveného nejistý.
var whisper = SpeakerTracker(cast: troy)
_ = whisper.hint(for: [SubtitleCue(text: "I'm afraid of tomorrow.", start: 0, end: 2)], voice: .female,
                 voicePrint: unit([1, 0, 1.2]))
_ = whisper.hint(for: [SubtitleCue(text: "I'm afraid of watching you sail away.", start: 3, end: 5)], voice: .female,
                 voicePrint: unit([0, 1, 1.2]))
let ghost = whisper.hint(for: [SubtitleCue(text: "Before you came to Sparta, I was a ghost.", start: 6, end: 8)],
                         voice: .female, voicePrint: unit([1, 0.1, 1.2]))
check(ghost.addresseeCertain, false, "šepot téže ženy: oslovená žena není jistá")
check(AddressPrompt.note("TMM Agamemnon>Achilles"), AddressNote(address: .informal, speaker: .male, addressee: .male), "kód s jmény")
check(AddressPrompt.note("VMM Boy>Achilles"), AddressNote(address: .formal, speaker: .male, addressee: .male), "vykání")
check(AddressPrompt.note("PM- Priam>princes"), AddressNote(address: .plural, speaker: .male, addressee: nil), "skupina")
check(AddressPrompt.note("-F- ?"), AddressNote(address: nil, speaker: .female, addressee: nil), "bez oslovení")
check(AddressPrompt.note("T, F, M"), AddressNote(address: .informal, speaker: .female, addressee: .male), "s čárkami")
check(AddressPrompt.note("nonsense"), AddressNote(), "nesmysl")
check(AddressPrompt.parse("```json\n{\"lines\": [\"TMM a>b\", \"--- ?\"]}\n```", count: 2) ?? [], ["TMM a>b", "--- ?"], "odpověď v bloku")
check(AddressPrompt.parse("{\"lines\": [\"TMM\"]}", count: 2) == nil, true, "nesedí počet")
let heardMale = GenderHint(speaker: .male, addressee: .female, speakerCertain: true, addresseeCertain: false)
let mergedHint = heardMale.merged(with: AddressNote(address: .formal, speaker: .female, addressee: .male))
check([mergedHint.speaker, mergedHint.addressee], [.female, .male], "rod mluvčího i osloveného podle AI (hlas u dětí chybuje)")
let heardOnly = heardMale.merged(with: AddressNote(address: .informal, speaker: nil, addressee: nil))
check(heardOnly.speaker, .male, "bez rodu od AI zůstává hlas")
check(mergedHint.address, .formal, "oslovení podle AI")
check(AddressNote.merged([nil, AddressNote(speaker: .male), AddressNote(address: .plural)]),
      AddressNote(address: .plural, speaker: .male), "poznámka pro skupinu titulků")
check(SubtitleText.sentenceCount("Hector, Paris, young princes, come. Stand."), 2, "dvě věty")
check(SubtitleText.sentenceCount("...he's the biggest man I've ever seen. I wouldn't want to fight him."), 2, "výpustka na začátku se nepočítá")
check(SubtitleText.sentenceCount("Princes of Troy, on our last night together..."), 1, "výpustka na konci")
check(SubtitleText.fixSpacing("Hectore,Paříži,mladí princové,přistupte."), "Hectore, Paříži, mladí princové, přistupte.", "mezera za čárkou")
check(SubtitleText.fixSpacing("Stojí 3,5 milionu."), "Stojí 3,5 milionu.", "desetinná čárka zůstane")
check(SubtitleText.addressesGroup("Princes of Troy, on our last night together..."), true, "oslovení skupiny na začátku")
check(SubtitleText.addressesGroup("Hector, Paris, young princes, come."), true, "oslovení skupiny za čárkou")
check(SubtitleText.addressesGroup("I'll see you two later."), true, "you two")
check(SubtitleText.addressesGroup("Look at the men's faces."), false, "muži jako předmět")
check(SubtitleText.addressesGroup("Queen Helen and I salute you."), false, "samotné you")
check(SubtitleText.leaksContext("... Ona... připravte mou loď.", source: "Get my ship ready."), true,
      "zbytek předchozí repliky")
check(SubtitleText.leaksContext("...a pak odešel.", source: "...and then he left."), false, "výpustka i v originálu")
check(SubtitleText.leaksContext("Připravte mou loď.", source: "Get my ship ready."), false, "bez výpustky")
check(Formality.choose(["Chápete to?", "Chápeš to?"], scores: [-1.0, -1.5], scene: -3, margin: 0.6,
                       verbs: true), "Chápeš to?",
      "raději tykat")
check(Formality.choose(["Chápete to?", "Chápeš to?"], scores: [-1.0, -1.5], scene: -3), "Chápete to?",
      "podle scény jen o málo horší varianta")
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
// Kdy se rod projeví v češtině (značky pro dotrénovaný model).
for (text, speaker, addressee) in [
    ("I walked, and I ate, and I swam in the sea.", true, false),
    ("I've made many mistakes this week.", true, false),
    ("I'm so tired.", true, false),
    ("I need help.", false, false),
    ("I'm going home.", false, false),
    ("Do you want me to go?", false, false),
    ("And you understand that Menelaus is a very powerful man.", false, false),
    ("What you're saying is true. I've wronged you.", true, false),
    ("You shouldn't be here.", false, true),
    ("That's what you said last night.", false, true),
    ("Would you let Troy burn for this woman?", false, true),
    ("You're beautiful.", false, true),
    ("Did you see it, sir?", false, true),
    ("I'd love to.", true, false),
] {
    check(GenderCue.speaker(text), speaker, "rod mluvčího: \(text)")
    check(GenderCue.addressee(text), addressee, "rod osloveného: \(text)")
}
let memory = SpeakerMemory()
var injected = SpeakerTracker(cast: troy)
injected.previous = SpeakerTracker.Previous(end: 2, speaker: .female, addressee: nil, addresseeName: nil,
                                            speakerCertain: true, addresseeCertain: false)
let paris2 = injected.hint(for: [SubtitleCue(text: "That's what you said last night.", start: 3, end: 5)], voice: .male)
check([paris2.addressee], [.female], "předchozí replika z jiné smyčky")
if let record = injected.previous { memory.store(record, text: "That's what you said last night.") }
check(memory.record(text: "That's what you said\nlast night.", near: 5.4)?.speaker, .male, "paměť replik podle textu")
check(memory.record(text: "That's what you said last night.", near: 20)?.speaker, nil, "jiná replika se stejným textem")
check(GenderAgreement.apply("A co o lásce ke své zemi? Nechala bys Troye shořet pro tuto ženu?", speaker: .male,
                            addressee: .male), "A co o lásce ke své zemi? Nechal bys Troye shořet pro tuto ženu?",
      "oslovený muž: nechal bys")
check(GenderAgreement.apply("Plivla jsi na něj, když jsi ji přivedla na tuto loď!", speaker: .male, addressee: .male),
      "Plivl jsi na něj, když jsi ji přivedl na tuto loď!", "oslovený muž ve dvou úsecích")
check(GenderAgreement.apply("Než jsi přišel do Sparty, byl jsem duch.", speaker: .female, addressee: .male),
      "Než jsi přišel do Sparty, byla jsem duch.", "obě osoby v jedné větě")

// MARK: Hy-MT3

check(HyMTPrompt.user(text: "Hello.", target: "cs", previous: [], notes: []),
      "Translate the following segment into Czech, without additional explanation.\n\nHello.", "výchozí zadání Hy-MT")
let hyPrompt = HyMTPrompt.user(text: "I was there.", target: "cs", previous: ["Where were you?"],
                               notes: HyMTPrompt.notes(hint: GenderHint(speaker: .female, addressee: .male,
                                                                         speakerCertain: true, addresseeCertain: true),
                                                       formality: -1, group: false))
check(hyPrompt.contains("- Where were you?") && hyPrompt.contains("The speaker is a woman.")
      && hyPrompt.contains("informally") && hyPrompt.hasSuffix("\n\nI was there."), true, "kontext a poznámky v zadání")
check(HyMTPrompt.notes(hint: GenderHint(speaker: .male, addressee: .female, speakerCertain: false, addresseeCertain: true),
                       formality: 0, group: true), ["The speaker is talking to several people."],
      "nejistý mluvčí se nepíše, skupina místo osloveného")
check(HyMTPrompt.clean("„Byla jsem tam.“\nVysvětlení: …", source: "I was there."), "Byla jsem tam.", "úklid odpovědi")
check(HyMTPrompt.clean("Byla jsem tam,\nale ty ne.", source: "I was there,\nbut you weren't."), "Byla jsem tam, ale ty ne.",
      "dva řádky originálu")
check(HyMTPrompt.clean("Kde jsi byl?\nByla jsem tam.", source: "I was there.", previousTranslations: ["Kde jsi byl?"],
                       previousSources: ["Where were you?"]), "Byla jsem tam.", "zopakovaný překlad předchozí repliky")
check(HyMTPrompt.clean("Kde jsi byl? Byla jsem tam.", source: "I was there.", previousTranslations: ["Kde jsi byl?"]),
      "Byla jsem tam.", "předchozí replika na začátku řádku")
check(HyMTPrompt.clean("- Where were you?\nByla jsem tam.", source: "I was there.", previousSources: ["Where were you?"]),
      "Byla jsem tam.", "zopakovaný originál kontextu")

print(failures == 0 ? "✓ všech \(passed) testů prošlo" : "✗ \(failures) selhalo, \(passed) prošlo")
exit(failures == 0 ? 0 : 1)
