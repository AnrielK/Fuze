"""Příprava dat pro dotrénování OPUS-MT (en → cs) na značky rodu a oslovení.

Z párů titulků OpenSubtitles (OPUS, en–cs) se z české strany automaticky pozná:
  * rod mluvčího: „šla jsem“, „byla bych“, „jsem ráda“  → <mluví:žena>, „šel jsem“ → <mluví:muž>,
  * rod osloveného: „šla jsi“, „byl bys“, „byla jste“   → <k:žena> / <k:muž>,
  * tykání / vykání: „jsi“, „tě“, „chceš“ → <tykání>; „byl jste“, „byla byste“ → <vykání>
    (jen jednoznačné vykání jednomu člověku: „jste“ s příčestím v jednotném čísle; samotné
    „vy“, „vás“, „jste“ může být i množné číslo, takové věty značku vykání nedostanou),
  * oslovení skupiny: „byli jste“, „udělali jste“, nebo „you guys / all of you“ a vy-tvary → <skupina>.

Značka se dá, jen když ji podporuje i angličtina (mluvčí: I/me/my…, oslovený: you…) a když
si znaky v české větě neodporují. Páry se pročistí (duplicity, hudba, verzálky, angličtina na české
straně). Výstup:
  * data.tsv.gz  – značky \\t angličtina \\t čeština \\t předchozí angličtina \\t předchozí čeština
    (předchozí replika ze stejného souboru titulků, nebo prázdné; i věty bez značek drží kvalitu),
  * stats.md     – kolik vět dostalo kterou značku,
  * sample.md    – náhodné ukázky ke kontrole značek okem.

Použití:
  python scripts/prepare_tagged_data.py --selftest
  python scripts/prepare_tagged_data.py --zip cs-en.txt.zip --max-pairs 3000000 --out out-data
Zdroj: https://object.pouta.csc.fi/OPUS-OpenSubtitles/v2018/moses/cs-en.txt.zip
(P. Lison a J. Tiedemann, OpenSubtitles2018; data z opensubtitles.org).
"""
import argparse
import gzip
import io
import os
import random
import re
import sys
import zipfile
from collections import Counter

# MARK: Česká strana

FIRST = {"jsem", "bych", "abych", "kdybych"}
SECOND = {"jsi", "bys", "abys", "kdybys", "ses", "sis", "jseš", "seš"}
FORMAL = {"jste", "byste", "abyste", "kdybyste"}
INFORMAL_WORDS = {"tě", "tebe", "tobě", "tebou", "tvůj", "tvoje", "tvá", "tvé", "tvého", "tvému", "tvým",
                  "tvými", "tvých", "tvou", "tvoji", "ti"}
# Slova na -l / -la, která nejsou příčestí (stejný seznam jako v aplikaci, GenderAgreement, a navíc).
NOT_PARTICIPLES = {
    "dál", "cíl", "stůl", "anděl", "hotel", "model", "díl", "sál", "styl", "kostel", "král", "generál", "admirál",
    "manžel", "kanál", "signál", "ideál", "festival", "materiál", "orel", "popel", "kotel", "pytel", "úhel", "uhel",
    "sval", "vůl", "pól", "bůh", "mol", "šál", "fotbal", "ples", "apel", "hel", "nul", "pul", "el", "il", "al",
    "síla", "škola", "hala", "vila", "pila", "mula", "cela", "kola", "aula", "skála", "chvíla", "bula", "mola",
    "tabula", "gala", "fala", "lala", "cola", "gorila", "parabola", "pravidla", "sila", "zla", "čela", "kla",
    "pal", "mal", "hl", "tel", "cel", "bal", "val", "sel", "pravidel", "jedel", "čísel", "kapel", "postel",
    "neděl", "učitel", "přítel", "nepřítel", "obyvatel", "ředitel", "spasitel", "majitel", "kafel", "ďábel",
    "mozol", "kotel", "vrchol", "symbol", "alkohol", "fotbal", "pedál", "počátek", "skandál", "rival",
}
SHORT = {"rád": "M", "ráda": "F", "sám": "M", "sama": "F", "připraven": "M", "připravena": "F",
         "unaven": "M", "unavena": "F", "ztracen": "M", "ztracena": "F", "spokojen": "M", "spokojena": "F",
         "překvapen": "M", "překvapena": "F", "zraněn": "M", "zraněna": "F", "schopen": "M", "schopna": "F",
         "jist": "M", "jista": "F", "zvědav": "M", "zvědava": "F", "povinen": "M", "povinna": "F"}

WORD = re.compile(r"[a-záčďéěíňóřšťúůýž]+")
CLAUSE_SPLIT = re.compile(r"[.!?;:…,\"„“()\-–]+")


def participle_gender(word):
    """M / F pro příčestí minulé v jednotném čísle („šel“, „jedla“), jinak None."""
    if word in NOT_PARTICIPLES or len(word) < 3 or word.endswith("tel"):
        return None
    if word.endswith("šla"):
        return "F"
    if word.endswith("šel"):
        return "M"
    if word.endswith("la") and len(word) >= 4:
        return "F"
    if word.endswith("l"):
        return "M"
    return None


def clause_genders(words, markers):
    """Rody příčestí a krátkých tvarů v úseku, kde je některé ze slov `markers`."""
    if not any(w in markers for w in words):
        return []
    found = []
    for i, w in enumerate(words):
        if w in SHORT:
            found.append(SHORT[w])
            continue
        g = participle_gender(w)
        if g:
            found.append(g)
    return found


def czech_tags(cs):
    """Značky z české věty: speaker, addressee, formality (každé None, když se nepozná)."""
    text = cs.lower()
    speaker, addressee, formality = set(), set(), set()
    for clause in CLAUSE_SPLIT.split(text):
        words = WORD.findall(clause)
        if not words:
            continue
        has_first = any(w in FIRST for w in words)
        has_second = any(w in SECOND for w in words)
        has_formal = any(w in FORMAL for w in words)
        # Úsek s více osobami najednou se neposuzuje (nevíme, ke komu příčestí patří).
        if has_first + has_second + has_formal > 1:
            continue
        if has_first:
            speaker.update(clause_genders(words, FIRST))
        elif has_second:
            addressee.update(clause_genders(words, SECOND))
            formality.add("inf")
        elif has_formal:
            genders = clause_genders(words, FORMAL)
            # „byl jste“ = vykání jednomu; „byli jste“ (množné) se nepočítá.
            plural = any(w.endswith(("li", "ly")) and len(w) > 3 for w in words)
            if genders and not plural:
                addressee.update(genders)
                formality.add("form")
        if any(w in INFORMAL_WORDS for w in words):
            formality.add("inf")
    one = lambda values: next(iter(values)) if len(values) == 1 else None
    return one(speaker), one(addressee), one(formality)


# MARK: Anglická strana

EN_FIRST = re.compile(r"\b(i|i'm|i've|i'll|i'd|me|myself|im)\b")
EN_SECOND = re.compile(r"\b(you|you're|you've|you'll|you'd|yourself|your|ya)\b")
EN_PLURAL_YOU = re.compile(r"\b(you guys|you all|y'all|all of you|you two|you people|you both|both of you|everyone|everybody|gentlemen|ladies)\b")


PLURAL_PARTICIPLE = re.compile(r"^[a-záčďéěíňóřšťúůýž]{2,}(li|ly)$")
NOT_PLURAL = {"ali", "ili", "pouze", "kdyby", "jestli", "zdali", "neboli", "čili", "totiž"}
PLURAL_YOU_CS = {"vy", "vás", "vám", "vámi", "váš", "vaše", "vašeho", "vašemu", "vaši", "vašich", "vašim"}


def czech_plural(cs):
    """Oslovení skupiny v české větě: „jste“/„byste“ s příčestím v množném čísle („byli jste“)."""
    for clause in CLAUSE_SPLIT.split(cs.lower()):
        words = WORD.findall(clause)
        if any(w in FORMAL for w in words) and any(PLURAL_PARTICIPLE.match(w) and w not in NOT_PLURAL for w in words):
            return True
    return False


def is_group(en, cs):
    low = en.lower().replace("’", "'")
    if not EN_SECOND.search(low):
        return False
    words = set(WORD.findall(cs.lower()))
    return czech_plural(cs) or (EN_PLURAL_YOU.search(low) is not None and bool(words & PLURAL_YOU_CS))


def tags_for(en, cs):
    speaker, addressee, formality = czech_tags(cs)
    low = en.lower().replace("’", "'")
    if speaker and not EN_FIRST.search(low):
        speaker = None
    group = is_group(en, cs)
    if group or (addressee or formality) and (not EN_SECOND.search(low) or EN_PLURAL_YOU.search(low)):
        addressee = formality = None
    tags = []
    if speaker:
        tags.append("<mluví:" + ("žena" if speaker == "F" else "muž") + ">")
    if addressee:
        tags.append("<k:" + ("žena" if addressee == "F" else "muž") + ">")
    if formality:
        tags.append("<tykání>" if formality == "inf" else "<vykání>")
    if group:
        tags.append("<skupina>")
    return tags


# MARK: Filtrování párů

def usable(en, cs):
    if not en or not cs or en == cs:
        return False
    if len(en) > 200 or len(cs) > 220:
        return False
    ratio = (len(cs) + 1) / (len(en) + 1)
    if ratio < 0.4 or ratio > 2.5:
        return False
    # Bez písmen nebo s HTML/titulkovými značkami.
    if not re.search(r"[A-Za-z]", en) or not re.search(r"[a-zA-Záčďéěíňóřšťúůýž]", cs):
        return False
    if "<" in en or "<" in cs or "{" in en or "{" in cs:
        return False
    # Hudba, popisky zvuků, odkazy.
    if any(mark in en + cs for mark in ("♪", "♫", "#", "http", "www.", "[", "]")):
        return False
    letters = [c for c in en if c.isalpha()]
    if len(letters) > 6 and sum(c.isupper() for c in letters) / len(letters) > 0.7:
        return False
    # Na české straně angličtina (nepřeložený titulek), na anglické čeština.
    if ENGLISH_WORDS.search(" " + cs.lower() + " ") and not CZECH_LETTERS.search(cs.lower()):
        return False
    if CZECH_LETTERS.search(en.lower()):
        return False
    return True


ENGLISH_WORDS = re.compile(r" (the|you|and|what|this|that|with|have|are|is) ")
CZECH_LETTERS = re.compile(r"[áčďéěíňóřšťúůýž]")


def clean(line):
    return re.sub(r"\s+", " ", line.strip().lstrip("-").strip())


# MARK: Běh

def pairs_from_zip(path, limit):
    with zipfile.ZipFile(path) as archive:
        names = archive.namelist()
        en_name = next(n for n in names if n.endswith(".en"))
        cs_name = next(n for n in names if n.endswith(".cs"))
        with archive.open(en_name) as en_raw, archive.open(cs_name) as cs_raw:
            en_file = io.TextIOWrapper(en_raw, encoding="utf-8", errors="replace")
            cs_file = io.TextIOWrapper(cs_raw, encoding="utf-8", errors="replace")
            for count, (en, cs) in enumerate(zip(en_file, cs_file)):
                if limit and count >= limit:
                    break
                yield clean(en), clean(cs)


def run(zip_path, limit, out):
    os.makedirs(out, exist_ok=True)
    stats = Counter()
    samples = {}
    rng = random.Random(1)
    known_pairs = set()
    previous = ("", "")
    with gzip.open(os.path.join(out, "data.tsv.gz"), "wt", encoding="utf-8") as data:
        for en, cs in pairs_from_zip(zip_path, limit):
            stats["páry"] += 1
            if not usable(en, cs):
                stats["vyřazeno"] += 1
                previous = ("", "")
                continue
            # Stejné páry (časté repliky, stejný film ve více verzích) jen jednou.
            key = hash((en.lower(), cs.lower())) & 0xFFFFFFFFFFFF
            context = previous
            previous = (en, cs)
            if key in known_pairs:
                stats["duplicitní"] += 1
                continue
            known_pairs.add(key)
            stats["použito"] += 1
            tags = tags_for(en, cs)
            for tag in tags:
                stats[tag] += 1
                bucket = samples.setdefault(tag, [])
                # Rezervoár: rovnoměrný náhodný vzorek 40 vět na značku.
                seen = stats[tag]
                if len(bucket) < 40:
                    bucket.append((en, cs, tags))
                elif rng.random() < 40 / seen:
                    bucket[rng.randrange(40)] = (en, cs, tags)
            if tags:
                stats["se značkou"] += 1
            row = [" ".join(tags), en, cs, context[0], context[1]]
            data.write("\t".join(value.replace("\t", " ") for value in row) + "\n")

    used = max(stats["použito"], 1)
    with open(os.path.join(out, "stats.md"), "w", encoding="utf-8") as f:
        f.write("# Značky v OpenSubtitles en–cs\n\n")
        f.write(f"Párů: {stats['páry']:,}, použito {stats['použito']:,}, vyřazeno {stats['vyřazeno']:,}, "
                f"duplicitních {stats['duplicitní']:,}.\n\n")
        f.write("| Značka | Vět | Podíl z použitých |\n|---|---:|---:|\n")
        for tag in ["se značkou", "<mluví:žena>", "<mluví:muž>", "<k:žena>", "<k:muž>", "<tykání>", "<vykání>",
                    "<skupina>"]:
            f.write(f"| {tag} | {stats[tag]:,} | {stats[tag] / used:.1%} |\n")
    with open(os.path.join(out, "sample.md"), "w", encoding="utf-8") as f:
        f.write("# Ukázky značek ke kontrole\n")
        for tag, rows in sorted(samples.items()):
            f.write(f"\n## {tag}\n\n")
            for en, cs, tags in rows:
                f.write(f"- `{' '.join(tags)}` {en}  \n  → {cs}\n")
    print(open(os.path.join(out, "stats.md"), encoding="utf-8").read())


# MARK: Kontrola

def selftest():
    cases = [
        ("I walked, I ate and I swam.", "Šla jsem, jedla a plavala.", ["<mluví:žena>"]),
        ("I was a ghost before you came.", "Byl jsem duch.", ["<mluví:muž>"]),
        ("I'm so glad.", "Jsem tak ráda.", ["<mluví:žena>"]),
        ("Would you let Troy burn?", "Nechal bys Tróju shořet?", ["<k:muž>", "<tykání>"]),
        ("You shouldn't be here.", "Neměla bys tu být.", ["<k:žena>", "<tykání>"]),
        ("Did you see it, sir?", "Viděl jste to, pane?", ["<k:muž>", "<vykání>"]),
        ("Were you there?", "Byli jste tam?", ["<skupina>"]),
        ("You guys did it.", "Udělali jste to.", ["<skupina>"]),
        ("All of you, come with me.", "Všichni, pojďte se mnou. Vás potřebuju.", ["<skupina>"]),
        ("I love you.", "Miluju tě.", ["<tykání>"]),
        ("He said he went home.", "Řekl, že šel domů.", []),  # třetí osoba
        ("Before you came to Sparta, I was a ghost.", "Než jsi přišel do Sparty, byla jsem duch.",
         ["<mluví:žena>", "<k:muž>", "<tykání>"]),
        ("I went to school.", "Šel jsem do školy.", ["<mluví:muž>"]),
        ("That's the rule.", "To je pravidlo.", []),
        ("I said you were wrong.", "Řekla jsem, že ses mýlil.", ["<mluví:žena>", "<k:muž>", "<tykání>"]),
    ]
    failures = 0
    for en, cs, expected in cases:
        got = tags_for(en, cs)
        if sorted(got) != sorted(expected):
            failures += 1
            print(f"✗ {cs!r}: {got} (čekáno {expected})")
    assert usable("Hello there.", "Ahoj.") and not usable("<i>Hi</i>", "<i>Ahoj</i>")
    assert not usable("♪ Love me tender ♪", "♪ Miluj mě ♪") and not usable("Where are you now?", "Where are you now?")
    assert not usable("WHERE ARE YOU GOING?", "Kam jdeš?") and not usable("What is this thing?", "What is this vec?")
    print(f"selftest: {len(cases) - failures}/{len(cases)} prošlo")
    return failures == 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--selftest", action="store_true")
    parser.add_argument("--zip", default="cs-en.txt.zip")
    parser.add_argument("--max-pairs", type=int, default=0)
    parser.add_argument("--out", default="out-data")
    args = parser.parse_args()
    if args.selftest:
        sys.exit(0 if selftest() else 1)
    run(args.zip, args.max_pairs, args.out)
