"""Data pro dotrénování Hy-MT3 1.8B (en → cs) na poznámky o rodu, oslovení a množném čísle.

Z párů titulků OpenSubtitles (OPUS, en–cs) se z české strany pozná rod mluvčího a osloveného,
tykání/vykání (scripts/prepare_tagged_data.py) a nově i oslovení skupiny („byli jste“, „you guys“).
Každý příklad má přesně tvar zadání z aplikace (Fuze/Services/HyMTPrompt.swift): předchozí repliky
jako kontext, poznámky („The speaker is a woman. Address the listener informally.“) a anglická replika;
správná odpověď je česká replika z titulků. Část příkladů je bez poznámek a bez kontextu, aby model
dál překládal dobře i bez nich.

Výstup (JSONL, jeden příklad na řádek: {"prompt", "completion", "notes"}):
  train.jsonl, valid.jsonl (jen příklady s poznámkami, pro měření), stats.md, sample.md.

Použití:
  python scripts/prepare_hymt_data.py --selftest
  python scripts/prepare_hymt_data.py --zip cs-en.txt.zip --max-pairs 5000000 --train 120000 --out hymt-data
"""
import argparse
import json
import os
import random
import re
import sys
from collections import Counter, deque

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from prepare_tagged_data import (CLAUSE_SPLIT, EN_FIRST, EN_PLURAL_YOU, EN_SECOND, FORMAL, WORD,  # noqa: E402
                                 czech_tags, pairs_from_zip, usable)

# MARK: Zadání (musí odpovídat HyMTPrompt.swift)


def notes_text(speaker, addressee, formality, group):
    notes = []
    if speaker:
        notes.append(f"The speaker is {'a woman' if speaker == 'F' else 'a man'}.")
    if group:
        notes.append("The speaker is talking to several people.")
    else:
        if addressee:
            notes.append(f"The person spoken to is {'a woman' if addressee == 'F' else 'a man'}.")
        if formality == "form":
            notes.append("Address the listener formally.")
        elif formality == "inf":
            notes.append("Address the listener informally.")
    return notes


def prompt_text(text, previous, notes, language="Czech"):
    context = []
    if previous:
        context.append("Previous subtitle lines (context only, do not translate them):")
        context += [f"- {line}" for line in previous]
    if notes:
        context.append("Notes: " + " ".join(notes))
    if not context:
        return f"Translate the following segment into {language}, without additional explanation.\n\n{text}"
    return ("\n".join(context)
            + f"\nRefer to the information above and translate the following segment into {language}, "
            + f"without additional explanation. Translate only this segment.\n\n{text}")


# MARK: Množné číslo

PLURAL_PARTICIPLE = re.compile(r"^[a-záčďéěíňóřšťúůýž]{2,}(li|ly)$")
NOT_PLURAL = {"ali", "ili", "pouze", "kdyby", "jestli", "kdyžli", "zdali", "neboli", "čili", "totiž"}
PLURAL_YOU_CS = {"vy", "vás", "vám", "vámi", "váš", "vaše", "vašeho", "vašemu", "vaši", "vašich", "vašim"}


def czech_plural(cs):
    """Oslovení skupiny v české větě: „jste“/„byste“ s příčestím v množném čísle („byli jste“)."""
    for clause in CLAUSE_SPLIT.split(cs.lower()):
        words = WORD.findall(clause)
        if any(w in FORMAL for w in words) and any(PLURAL_PARTICIPLE.match(w) and w not in NOT_PLURAL for w in words):
            return True
    return False


def labels(en, cs):
    """(speaker, addressee, formality, group) – každé None/False, když se nepozná."""
    speaker, addressee, formality = czech_tags(cs)
    low = en.lower().replace("’", "'")
    if speaker and not EN_FIRST.search(low):
        speaker = None
    has_you = EN_SECOND.search(low) is not None
    words = set(WORD.findall(cs.lower()))
    # Skupina: „byli jste“, nebo anglické „you guys / all of you“ a české vy-tvary.
    group = has_you and (czech_plural(cs) or (EN_PLURAL_YOU.search(low) is not None and bool(words & PLURAL_YOU_CS)))
    if group:
        addressee = formality = None
    elif not has_you or EN_PLURAL_YOU.search(low):
        addressee = formality = None
    return speaker, addressee, formality, group


# MARK: Běh


def run(zip_path, limit, out, train_size, valid_size, seed):
    rng = random.Random(seed)
    os.makedirs(out, exist_ok=True)
    stats = Counter()
    tagged, plain = [], []
    want_plain = int(train_size * 0.4)
    previous = deque(maxlen=2)
    for en, cs in pairs_from_zip(zip_path, limit):
        stats["páry"] += 1
        if not usable(en, cs):
            previous.clear()
            continue
        speaker, addressee, formality, group = labels(en, cs)
        context = list(previous)
        previous.append(en)
        row = (en, cs, context, speaker, addressee, formality, group)
        if speaker or addressee or formality or group:
            stats["s poznámkou"] += 1
            for name, value in [("mluví žena", speaker == "F"), ("mluví muž", speaker == "M"),
                                ("k ženě", addressee == "F"), ("k muži", addressee == "M"),
                                ("tykání", formality == "inf"), ("vykání", formality == "form"), ("skupina", group)]:
                stats[name] += value
            # Rezervoár: náhodný výběr z celého souboru, ne jen ze začátku.
            if len(tagged) < train_size + valid_size:
                tagged.append(row)
            else:
                index = rng.randrange(stats["s poznámkou"])
                if index < len(tagged):
                    tagged[index] = row
        else:
            stats["bez poznámky"] += 1
            if len(plain) < want_plain:
                plain.append(row)
            else:
                index = rng.randrange(stats["bez poznámky"])
                if index < want_plain:
                    plain[index] = row

    rng.shuffle(tagged)
    valid_rows, tagged = tagged[:valid_size], tagged[valid_size:train_size - want_plain + valid_size]

    def example(row, with_notes, with_context):
        en, cs, context, speaker, addressee, formality, group = row
        notes = notes_text(speaker, addressee, formality, group) if with_notes else []
        # Aplikace posílá kontext jen u replik od tří slov.
        previous = context[-rng.choice([1, 2]):] if with_context and context and len(en.split()) >= 3 else []
        return {"prompt": prompt_text(en, previous, notes), "completion": cs, "notes": notes}

    examples = []
    for row in tagged:
        # Někdy jen část poznámek: v aplikaci bývá jistý jen rod mluvčího nebo jen oslovení.
        examples.append(example(row, rng.random() < 0.9, rng.random() < 0.6))
    for row in plain:
        examples.append(example(row, False, rng.random() < 0.5))
    rng.shuffle(examples)
    with open(os.path.join(out, "train.jsonl"), "w", encoding="utf-8") as f:
        for item in examples:
            f.write(json.dumps(item, ensure_ascii=False) + "\n")
    with open(os.path.join(out, "valid.jsonl"), "w", encoding="utf-8") as f:
        for row in valid_rows:
            f.write(json.dumps(example(row, True, True), ensure_ascii=False) + "\n")

    with open(os.path.join(out, "stats.md"), "w", encoding="utf-8") as f:
        f.write("# Data pro Hy-MT3\n\n")
        f.write(f"Párů: {stats['páry']:,}, s poznámkou {stats['s poznámkou']:,}, bez {stats['bez poznámky']:,}.\n")
        f.write(f"Trénink: {len(examples):,} příkladů ({len(tagged):,} s poznámkou), ověření: {len(valid_rows):,}.\n\n")
        f.write("| Poznámka | Vět |\n|---|---:|\n")
        for name in ["mluví žena", "mluví muž", "k ženě", "k muži", "tykání", "vykání", "skupina"]:
            f.write(f"| {name} | {stats[name]:,} |\n")
    with open(os.path.join(out, "sample.md"), "w", encoding="utf-8") as f:
        f.write("# Ukázky\n\n")
        for item in examples[:30]:
            f.write("```\n" + item["prompt"] + "\n```\n→ " + item["completion"] + "\n\n")
    print(open(os.path.join(out, "stats.md"), encoding="utf-8").read())


# MARK: Kontrola


def selftest():
    cases = [
        ("Were you there?", "Byli jste tam?", (None, None, None, True)),
        ("You guys did it.", "Udělali jste to.", (None, None, None, True)),
        ("Did you see it, sir?", "Viděl jste to, pane?", (None, "M", "form", False)),
        ("You shouldn't be here.", "Neměla bys tu být.", (None, "F", "inf", False)),
        ("I walked and I swam.", "Šla jsem a plavala.", ("F", None, None, False)),
        ("All of you, come with me.", "Všichni, pojďte se mnou. Vás potřebuju.", (None, None, None, True)),
        ("He went home.", "Šel domů.", (None, None, None, False)),
    ]
    failures = 0
    for en, cs, expected in cases:
        got = labels(en, cs)
        if got != expected:
            failures += 1
            print(f"✗ {cs!r}: {got} (čekáno {expected})")
    # Zadání stejné jako v aplikaci (HyMTPrompt.swift, testy v Tests/LogicTests).
    plain = prompt_text("Hello.", [], [])
    assert plain == "Translate the following segment into Czech, without additional explanation.\n\nHello.", plain
    full = prompt_text("I was there.", ["Where were you?"], notes_text("F", "M", "inf", False))
    assert "- Where were you?" in full and "Notes: The speaker is a woman. The person spoken to is a man. " \
        "Address the listener informally." in full and full.endswith("\n\nI was there."), full
    assert notes_text("M", "F", None, True) == ["The speaker is a man.", "The speaker is talking to several people."]
    print(f"selftest: {len(cases) - failures}/{len(cases)} prošlo")
    return failures == 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--selftest", action="store_true")
    parser.add_argument("--zip", default="cs-en.txt.zip")
    parser.add_argument("--max-pairs", type=int, default=0)
    parser.add_argument("--train", type=int, default=120_000)
    parser.add_argument("--valid", type=int, default=400)
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--out", default="hymt-data")
    args = parser.parse_args()
    if args.selftest:
        sys.exit(0 if selftest() else 1)
    run(args.zip, args.max_pairs, args.out, args.train, args.valid, args.seed)
