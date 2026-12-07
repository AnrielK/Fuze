"""Dotrénování OPUS-MT (en → cs) na značky rodu a oslovení (verze 3: skupina, kontext, učitel).

Vstup: data.tsv.gz ze scripts/prepare_tagged_data.py (značky \\t angličtina \\t čeština).
Značky se přidají do slovníku jako nové tokeny a model se je naučí poslouchat:

  >>ces<< <spk_f> <adr_m> <inf> Would you protect me?   →   Ochránil bys mě?

  <spk_f>/<spk_m>  mluví žena / muž          <adr_f>/<adr_m>  oslovená žena / muž
  <inf>/<frm>      tykání / vykání         <grp>            oslovení skupiny (verze 3)

Verze 3 navíc: část příkladů s předchozí replikou jako v aplikaci (zdroj „předchozí aktuální“, překlad
předchozí repliky je vynucený začátek a neučí se), čistší data a volitelně překlady od většího modelu
(--teacher, scripts/teacher_translate.py). Lze navázat na dotrénovaný model (--base), chybějící
značky se přidají.

Učí se na označených větách (část značek se náhodně vynechá, aby model zvládl i neúplnou
nápovědu) a stejném počtu vět bez značek (drží obecnou kvalitu). Na konci srovnání s původním
modelem: jak často překlad poslechne značky, BLEU na větách bez značek a ukázky z Troje.

Kaggle (GPU T4): viz notebooks/train_tagged_kaggle.ipynb. Kontrola na CPU bez GPU:
  python scripts/train_tagged.py --data data.tsv.gz --smoke
"""
import argparse
import functools
import gzip
import json
import math
import os
import random
import re
import sys

import torch
from transformers import (MarianMTModel, MarianTokenizer, Seq2SeqTrainer,
                          Seq2SeqTrainingArguments)

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from prepare_tagged_data import EN_FIRST, EN_SECOND, czech_plural, czech_tags, tags_for  # noqa: E402

# Značky z přípravy dat → tokeny modelu (pořadí = pořadí id v aplikaci).
TAGS = {"<mluví:žena>": "<spk_f>", "<mluví:muž>": "<spk_m>", "<k:žena>": "<adr_f>", "<k:muž>": "<adr_m>",
        "<tykání>": "<inf>", "<vykání>": "<frm>", "<skupina>": "<grp>"}
TOKENS = list(TAGS.values())

# Ukázky z Troje: (angličtina, značky, co se čeká).
PROBES = [
    ("You shouldn't be here.", ["<spk_f>", "<adr_m>", "<inf>"], "Neměl bys tu být."),
    ("That's what you said last night.", ["<spk_m>", "<adr_f>", "<inf>"], "To jsi říkala i minulou noc."),
    ("Would you let Troy burn for this woman?", ["<spk_m>", "<adr_m>", "<inf>"], "Nechal bys…"),
    ("You spat on him when you brought her on this ship!", ["<spk_m>", "<adr_m>", "<inf>"], "Plivl jsi… přivedl"),
    ("I walked, and I ate, and I swam in the sea.", ["<spk_f>"], "Chodila jsem, jedla…"),
    ("And you understand that Menelaus is a very powerful man.", ["<spk_m>", "<adr_m>", "<inf>"], "A chápeš…"),
    ("What you're saying is true. I've wronged you.", ["<spk_m>", "<adr_m>", "<inf>"], "…Ublížil jsem ti."),
    ("Do you want me to go?", ["<spk_m>", "<adr_f>", "<inf>"], "Chceš, abych šel?"),
    ("Did you see it, sir?", ["<spk_f>", "<adr_m>", "<frm>"], "Viděl jste to, pane?"),
    ("I've made many mistakes this week.", ["<spk_f>"], "…jsem udělala…"),
    ("Queen Helen and I salute you.", ["<spk_m>", "<grp>"], "…vás zdravíme."),
    ("Were you all there when it happened?", ["<grp>"], "Byli jste tam všichni…"),
    ("Hector, Paris, young princes, come.", ["<grp>"], "…přistupte."),
    ("Before you came to Sparta, I was a ghost.", ["<spk_f>", "<adr_m>", "<inf>"],
     "Než jsi přišel do Sparty, byla jsem duch."),
    ("Paris and I will go together.", ["<spk_m>"], "Paris a já půjdeme spolu."),
    ("The ruler of Thessaly carries this scepter.", [], "…nosí toto žezlo."),
    ("This sword belonged to my father.", ["<spk_m>"], "Tento meč patřil mému otci."),
    ("I'll remember the name.", ["<spk_m>"], "Zapamatuju si to jméno."),
    ("He killed my brother.", ["<spk_m>"], "Zabil mého bratra."),
    ("We fight for Troy.", ["<spk_m>"], "Bojujeme za Tróju."),
    ("They will never forget this day.", [], "Na tento den nikdy nezapomenou."),
]

# Doladění (--focus-repeat): věty, ve kterých model chyboval, se v tréninku zopakují.
FOCUS_AND_I_EN = re.compile(r"\b[\w'’]+ and I\b(?! (?:am|was|have|had)\b)", re.I)
FOCUS_AND_I_CS = re.compile(r"\b\w+ a já\b", re.I)
FOCUS_DEMO_EN = re.compile(r"\b(this|that|these|those)\b", re.I)
FOCUS_DEMO_CS = re.compile(r"\b(tento|tato|toto|tenhle|tahle|tohle|tyto|tihle|tyhle|tohoto|tohohle|této|téhle|"
                           r"tomto|tomhle|touto|tímto|tímhle|těchto|těmito|tamten|tamta|tamto)\b", re.I)


def focus_kind(row):
    """Druh věty pro doladění, nebo None."""
    tokens, en, cs = row[0], row[1], row[2]
    if "<spk_f>" in tokens and "<adr_m>" in tokens:
        return "žena → muž"
    if "<spk_m>" in tokens and "<adr_f>" in tokens:
        return "muž → žena"
    if FOCUS_AND_I_EN.search(en) and FOCUS_AND_I_CS.search(cs):
        return "X a já"
    if FOCUS_DEMO_EN.search(en) and FOCUS_DEMO_CS.search(cs):
        return "ukazovací zájmena"
    return None

# Ukázky s předchozí replikou (kontext): (předchozí en, předchozí cs, aktuální en, co se čeká).
CONTEXT_PROBES = [
    ("Where were you?", "Kde jsi byl?", "I was at the harbor with Hector.", "Byl jsem v přístavu s Hectorem."),
    ("Get my ship ready.", "Připravte mou loď.", "We sail at dawn.", "Vyplouváme za úsvitu."),
    ("...he's the biggest man I've ever seen.", "...je to největší muž, jakého jsem kdy viděl.",
     "I wouldn't want to fight him.", "Nechtěl bych s ním bojovat."),
]


# Čas slovesa: titulky ho volně mění („I salute you“ → „pozdravili jsme vás“) a model se to od nich učí.
# --tense-filter vyřadí páry, kde čas zjevně nesedí. Jen jasné případy, ať se nevyhazují dobré věty:
# předpřítomný čas (have done), podmiňovací způsob a „going to“ se nehodnotí.
EN_FUTURE = re.compile(r"\b(will|won't|shall|gonna)\b|\w'll\b", re.I)
EN_IRREGULAR = "arose awoke became began bent bit bled blew broke brought built burnt bought caught chose came crept dealt dug dove drew dreamt drank drove ate fell fed felt fought found fled flew forbade forgot forgave froze got gave went grew hung heard hid held kept knelt knew laid led leant leapt learnt left lent lay lit lost made meant met paid proved ran rang rose said saw sought sold sent sewed shook shone shot showed shrank sang sank sat slept slid spoke sped spent spilt spun spat split spoilt sprang stood stole stuck stung stank struck swore swept swam swung took taught tore told thought threw understood woke wore wove wept won wound wrote"
EN_PAST = re.compile(r"\b(was|were|did|didn't|wasn't|weren't|ago|yesterday|" + "|".join(EN_IRREGULAR.split()) + r")\b|"
                     r"\b(I|you|he|she|we|they|it)\s+\w{3,}ed\b", re.I)
# Tvar stejný v přítomném i minulém čase (put, read…) a předpřítomný čas či podmínka: čas se nehodnotí.
EN_AMBIGUOUS = "put cut let set hit read hurt cost quit shut spread bet burst cast fit rid split thrust upset"
EN_OTHER = re.compile(r"\b(have|has|had|'ve|'d|would|could|should|might|must|going to|used to|if|"
                      + "|".join(EN_AMBIGUOUS.split()) + r")\b|'s been", re.I)
EN_PRESENT = re.compile(r"\b(I'm|you're|we're|they're|he's|she's|it's|I am|you are|is|are|am|do|does|don't|doesn't|"
                        r"I|you|we|they)\b", re.I)
CS_PAST = re.compile(r"\b\w+(l|la|lo|li|ly)\s+(jsem|jsi|jsme|jste)\b|\b(jsem|jsi|jsme|jste)\s+(?:\w{1,3}\s+)?\w+(l|la|lo|li|ly)\b|"
                     r"\b(byl|byla|bylo|byli|byly)\b", re.I)
CS_CONDITIONAL = re.compile(r"\b(bych|bys|by|bychom|byste|kdyby|kdybych|kdybys|aby|abych|abys)\b", re.I)
CS_FUTURE = re.compile(r"\b(budu|budeš|bude|budeme|budete|budou)\b", re.I)


def tense_mismatch(en, cs):
    """True, když čas v českém titulku zjevně nesedí k angličtině (budoucí ↔ minulý, přítomný → minulý)."""
    if CS_CONDITIONAL.search(cs) or EN_OTHER.search(en):
        return False
    future, past = bool(EN_FUTURE.search(en)), bool(EN_PAST.search(en))
    cs_past = bool(CS_PAST.search(cs))
    if future and not past and cs_past:
        return True
    if past and not future and CS_FUTURE.search(cs) and not cs_past:
        return True
    if not future and not past and EN_PRESENT.search(en) and cs_past:
        return True
    return False


def read_data(path, max_tagged, untagged_ratio, seed, tense_filter=False, dropped=None):
    rng = random.Random(seed)
    tagged, untagged = [], []
    want_untagged = int(max_tagged * untagged_ratio)
    seen_untagged = 0
    with gzip.open(path, "rt", encoding="utf-8") as f:
        for line in f:
            parts = line.rstrip("\n").split("\t")
            if len(parts) == 3:
                parts += ["", ""]
            if len(parts) != 5:
                continue
            tags, en, cs, prev_en, prev_cs = parts
            if tense_filter and tense_mismatch(en, cs):
                if dropped is not None:
                    dropped.append((en, cs))
                continue
            tokens = [TAGS[t] for t in tags.split() if t in TAGS]
            row = (tokens, en, cs, prev_en, prev_cs)
            if tokens:
                if len(tagged) < max_tagged:
                    tagged.append(row)
            else:
                # Rezervoár: rovnoměrný vzorek vět bez značek z celého souboru.
                seen_untagged += 1
                if len(untagged) < want_untagged:
                    untagged.append(row)
                elif rng.random() < want_untagged / seen_untagged:
                    untagged[rng.randrange(want_untagged)] = row
            if len(tagged) >= max_tagged and seen_untagged > want_untagged * 3:
                break
    return tagged, untagged


def read_teacher(path):
    """Překlady od většího modelu: en, překlad učitele, titulek, předchozí en, předchozí překlad (TSV).
    Značky se spočítají z překladu učitele (ať k němu sedí)."""
    rows = []
    opener = gzip.open if path.endswith(".gz") else open
    with opener(path, "rt", encoding="utf-8") as f:
        for line in f:
            parts = line.rstrip("\n").split("\t")
            if len(parts) < 2 or not parts[1].strip():
                continue
            parts += [""] * (5 - len(parts))
            en, teacher, _, prev_en, prev_cs = parts[:5]
            tokens = [TAGS[t] for t in tags_for(en, teacher) if t in TAGS]
            rows.append((tokens, en, teacher, prev_en, prev_cs))
    return rows


def eval_context_rows(rows):
    """Kontrolní příklady s předchozí replikou: (předchozí en, předchozí cs, en, cs)."""
    return [(r[3], r[4], r[1], r[2]) for r in rows if r[3] and r[4] and len(r[1].split()) >= 3][:150]


def source_text(prefix, tokens, en):
    return " ".join([p for p in [prefix] if p] + tokens + [en])


def tag_accuracy(outputs, rows):
    """Podíl překladů, ve kterých se z češtiny pozná stejný rod a oslovení, jaké chtěly značky."""
    checked = hits = 0
    for out, row in zip(outputs, rows):
        tokens = row[0]
        speaker, addressee, formality = czech_tags(out)
        # Skupina: dodrženo, když je v překladu množné číslo; porušeno, když tyká nebo má rod osloveného.
        group = "grp" if czech_plural(out) else ("bad" if formality == "inf" or addressee else None)
        for token in tokens:
            want = {"<spk_f>": ("s", "F"), "<spk_m>": ("s", "M"), "<adr_f>": ("a", "F"), "<adr_m>": ("a", "M"),
                    "<inf>": ("f", "inf"), "<frm>": ("f", "form"), "<grp>": ("g", "grp")}[token]
            got = {"s": speaker, "a": addressee, "f": formality, "g": group}[want[0]]
            if got is None:
                continue  # z překladu se to nedá poznat (jinak formulovaná věta)
            checked += 1
            hits += got == want[1]
    return hits / checked if checked else float("nan"), checked


def translate(model, tok, sources, device, batch=16, beams=4):
    model.eval()
    outputs = []
    for i in range(0, len(sources), batch):
        enc = tok(sources[i:i + batch], return_tensors="pt", padding=True, truncation=True, max_length=96).to(device)
        with torch.no_grad():
            generated = model.generate(**enc, num_beams=beams, max_new_tokens=96)
        outputs += tok.batch_decode(generated, skip_special_tokens=True)
    return outputs


def translate_with_context(model, tok, prefix, rows, device, beams=4):
    """Překlad s předchozí replikou jako v aplikaci: zdroj „předchozí aktuální“, začátek překladu
    vynucený (překlad předchozí repliky), vrací jen pokračování. rows: (předchozí en, předchozí cs, en, …)."""
    model.eval()
    start = model.config.decoder_start_token_id
    outputs = []
    for row in rows:
        prev_en, prev_cs, en = row[0], row[1], row[2]
        enc = tok([source_text(prefix, [], prev_en + " " + en)], return_tensors="pt", truncation=True,
                  max_length=128).to(device)
        forced = tok(text_target=prev_cs)["input_ids"][:-1]
        decoder = torch.tensor([[start] + forced], device=device)
        with torch.no_grad():
            generated = model.generate(**enc, decoder_input_ids=decoder, num_beams=beams, max_new_tokens=96)
        outputs.append(tok.decode(generated[0][len(forced) + 1:], skip_special_tokens=True).strip())
    return outputs


def leak_rate(outputs, rows):
    """Podíl zbytků předchozí repliky („… Ona…“) a vět navíc v překladu s kontextem."""
    bad = 0
    for out, row in zip(outputs, rows):
        en = row[2]
        if (out.startswith(("...", "…")) and not en.startswith(("...", "…"))) or len(out.split()) > 2 * len(en.split()) + 4:
            bad += 1
    return bad / max(len(outputs), 1)


def collate(features, pad_id):
    """Doplnění na stejnou délku; decoder_input_ids jsou vlastní (vynucený začátek se neučí)."""
    batch = {}
    for key, value in [("input_ids", pad_id), ("attention_mask", 0), ("decoder_input_ids", pad_id), ("labels", -100)]:
        width = max(len(f[key]) for f in features)
        batch[key] = torch.tensor([f[key] + [value] * (width - len(f[key])) for f in features])
    return batch


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--data", default="out-data/data.tsv.gz")
    parser.add_argument("--base", default="Helsinki-NLP/opus-mt-tc-big-en-ces_slk",
                        help="základ; i dotrénovaný model (verze 2), chybějící značky se přidají")
    parser.add_argument("--teacher", default="",
                        help="překlady od většího modelu (scripts/teacher_translate.py), víc souborů čárkou")
    parser.add_argument("--context-ratio", type=float, default=0.4,
                        help="podíl příkladů s předchozí replikou (jako v aplikaci)")
    parser.add_argument("--out", default="out-tagged")
    parser.add_argument("--max-tagged", type=int, default=600_000)
    parser.add_argument("--untagged-ratio", type=float, default=1.0)
    parser.add_argument("--tag-dropout", type=float, default=0.2)
    parser.add_argument("--neutral-tags", type=float, default=0.5,
                        help="podíl vět bez viditelného rodu, které dostanou náhodnou značku rodu")
    parser.add_argument("--epochs", type=float, default=1.0)
    parser.add_argument("--lr", type=float, default=3e-5)
    parser.add_argument("--batch", type=int, default=32)
    parser.add_argument("--grad-accum", type=int, default=1,
                        help="sčítání gradientů přes více dávek (méně paměti GPU, stejná efektivní dávka)")
    parser.add_argument("--eval-size", type=int, default=600)
    parser.add_argument("--tense-filter", action="store_true",
                        help="vyřadit titulky, kde čas zjevně nesedí (budoucí ↔ minulý, přítomný → minulý)")
    parser.add_argument("--focus-repeat", type=int, default=0,
                        help="doladění: kolikrát navíc zopakovat věty žena→muž, „X a já“ a s ukazovacími zájmeny")
    parser.add_argument("--focus-max", type=int, default=60_000, help="nejvýš vět jednoho druhu pro doladění")
    parser.add_argument("--hub-repo", default="", help="např. uživatel/opus-mt-tc-big-en-ces-slk-tagged")
    parser.add_argument("--smoke", action="store_true", help="pár kroků na CPU, kontrola celé cesty")
    args = parser.parse_args()
    if args.smoke:
        args.max_tagged, args.eval_size, args.batch = 240, 24, 4

    device = "cuda" if torch.cuda.is_available() else "cpu"
    tok = MarianTokenizer.from_pretrained(args.base)
    base_model = MarianMTModel.from_pretrained(args.base)
    prefix = ">>ces<<" if ">>ces<<" in tok.get_vocab() else ""
    print("základ", args.base, "prefix", prefix or "-", "zařízení", device,
          "sdílené embeddingy", getattr(base_model.config, "share_encoder_decoder_embeddings", True))

    # --- Data ---
    tense_dropped = []
    tagged, untagged = read_data(args.data, args.max_tagged + args.eval_size, args.untagged_ratio, seed=1,
                                 tense_filter=args.tense_filter, dropped=tense_dropped)
    if args.tense_filter:
        print(f"čas nesedí, vyřazeno {len(tense_dropped):,} titulků, např.:")
        for en, cs in tense_dropped[:8]:
            print("   ", en, "→", cs)
    rng = random.Random(2)
    rng.shuffle(tagged)
    eval_tagged, tagged = tagged[:args.eval_size], tagged[args.eval_size:]
    eval_plain, untagged = untagged[:args.eval_size], untagged[args.eval_size:]
    eval_context = eval_context_rows(eval_plain)
    if args.teacher:
        teacher = [row for path in args.teacher.split(",") if path.strip() for row in read_teacher(path.strip())]
        tagged += [r for r in teacher if r[0]]
        untagged += [r for r in teacher if not r[0]]
        print(f"od učitele {len(teacher):,} ({sum(1 for r in teacher if r[0]):,} se značkou)")
    print(f"označených {len(tagged):,}, bez značek {len(untagged):,}, kontrolních {len(eval_tagged)} + {len(eval_plain)}"
          f", s kontextem {len(eval_context)}")

    # --- Původní model: kontrolní čísla před tréninkem ---
    base_model.to(device)
    # Původní model se značkami (verze 2) je dostane taky; jen ty, které zná.
    known = set(tok.get_vocab())
    base_out = translate(base_model, tok, [source_text(prefix, [t for t in r[0] if t in known], r[1])
                                           for r in eval_tagged], device)
    base_acc, base_n = tag_accuracy(base_out, eval_tagged)
    import sacrebleu
    base_plain = translate(base_model, tok, [source_text(prefix, [], r[1]) for r in eval_plain], device)
    base_bleu = sacrebleu.corpus_bleu(base_plain, [[r[2] for r in eval_plain]]).score
    base_probes = translate(base_model, tok, [source_text(prefix, [t for t in tokens if t in known], en)
                                              for en, tokens, _ in PROBES], device)
    base_context = translate_with_context(base_model, tok, prefix, eval_context, device)
    base_context_bleu = sacrebleu.corpus_bleu(base_context, [[r[3] for r in eval_context]]).score if eval_context else 0
    base_context_probes = translate_with_context(base_model, tok, prefix, CONTEXT_PROBES, device)
    base_model.to("cpu")

    # --- Nové tokeny ---
    # Chybějící značky (u verze 2 jen <grp>) až za stávající, ať mají staré značky stejná id.
    missing = [t for t in TOKENS if t not in known]
    present = [t for t in TOKENS if t in known]
    tok.add_special_tokens({"additional_special_tokens": present + missing})
    model = base_model
    old_size = model.get_input_embeddings().weight.shape[0]
    model.resize_token_embeddings(len(tok))
    with torch.no_grad():
        embeddings = model.get_input_embeddings().weight
        mean = embeddings[:old_size].mean(dim=0)
        for token in missing:
            embeddings[tok.convert_tokens_to_ids(token)] = mean + 0.01 * torch.randn_like(mean)
    ids = tok(source_text(prefix, ["<spk_f>", "<adr_m>"], "Hello."))["input_ids"]
    tag_ids = [tok.convert_tokens_to_ids(t) for t in TOKENS]
    assert tag_ids[0] in ids and all(tok.convert_tokens_to_ids(t) >= old_size for t in missing), (ids, tag_ids, old_size)
    print("nové značky", missing or "žádné")
    print("tokeny značek", dict(zip(TOKENS, tag_ids)), "vstupní slovník", old_size, "→", len(tok))
    # Značky se nesmí objevit v překladu (sdílený slovník = můžou být i na výstupu).
    output_size = model.get_output_embeddings().weight.shape[0]
    bad_words = [[t] for t in tag_ids if t < output_size]
    print("výstupní slovník", output_size, "zakázané značky na výstupu", bad_words)

    # --- Trénovací sada ---
    start = model.config.decoder_start_token_id

    def encode(rows, dropout):
        examples = []
        for tokens, en, cs, prev_en, prev_cs in rows:
            kept = [t for t in tokens if rng.random() >= dropout]
            # S předchozí replikou jako v aplikaci (jen u replik od tří slov): zdroj obě, začátek
            # překladu je překlad předchozí, učí se jen pokračování.
            context = bool(prev_en and prev_cs) and len(en.split()) >= 3 and rng.random() < args.context_ratio
            source = source_text(prefix, kept, (prev_en + " " + en) if context else en)
            enc = tok(source, truncation=True, max_length=128 if context else 96)
            current = tok(text_target=cs, truncation=True, max_length=96)["input_ids"]
            forced = tok(text_target=prev_cs)["input_ids"][:-1][:60] if context else []
            target = forced + current
            examples.append({"input_ids": enc["input_ids"], "attention_mask": enc["attention_mask"],
                             "decoder_input_ids": [start] + target[:-1],
                             "labels": [-100] * len(forced) + current})
        return examples

    # Věty bez viditelného rodu („Chceš jít?“) s náhodnou značkou: model se naučí, že značka neznamená
    # „změň čas, aby byl rod vidět“ (jinak „Do you want…“ → „Chtěla bys…“).
    def neutral(rows):
        out = []
        for tokens, en, cs, prev_en, prev_cs in rows:
            low = en.lower()
            if rng.random() < args.neutral_tags and not any(czech_tags(cs)):
                if EN_FIRST.search(low):
                    tokens = tokens + [rng.choice(["<spk_f>", "<spk_m>"])]
                if EN_SECOND.search(low):
                    tokens = tokens + [rng.choice(["<adr_f>", "<adr_m>"])]
            out.append((tokens, en, cs, prev_en, prev_cs))
        return out

    neutral_rows = neutral(untagged)
    print("vět s neutrální značkou", sum(1 for r in neutral_rows if r[0]))
    train = encode(tagged, args.tag_dropout) + encode(neutral_rows, 0.0)
    if args.focus_repeat > 0:
        groups = {}
        for row in tagged + neutral_rows:
            kind = focus_kind(row)
            if kind and len(groups.setdefault(kind, [])) < args.focus_max:
                tokens = row[0]
                # „X a já“: v aplikaci mluvčí značku má skoro vždy (z hlasu), sloveso přesto množné.
                if kind == "X a já" and not any(t in tokens for t in ("<spk_f>", "<spk_m>")):
                    tokens = tokens + [rng.choice(["<spk_f>", "<spk_m>"])]
                groups[kind].append((tokens,) + tuple(row[1:]))
        print("doladění:", ", ".join(f"{k} {len(v):,}" for k, v in groups.items()) or "nic", f"× {args.focus_repeat}")
        for _ in range(args.focus_repeat):
            for rows in groups.values():
                train += encode(rows, args.tag_dropout / 2)
    rng.shuffle(train)
    print("trénovacích příkladů", len(train))

    steps = 8 if args.smoke else None
    training_args = Seq2SeqTrainingArguments(
        output_dir=os.path.join(args.out, "checkpoints"),
        per_device_train_batch_size=args.batch,
        gradient_accumulation_steps=args.grad_accum,
        learning_rate=args.lr,
        num_train_epochs=args.epochs,
        max_steps=steps or -1,
        warmup_ratio=0.03,
        weight_decay=0.01,
        lr_scheduler_type="linear",
        logging_steps=2 if args.smoke else 200,
        save_steps=5000,
        save_total_limit=2,
        fp16=device == "cuda",
        report_to=[],
        dataloader_num_workers=2 if device == "cuda" and os.name != "nt" else 0,
        remove_unused_columns=False,
    )
    trainer = Seq2SeqTrainer(model=model, args=training_args, train_dataset=train,
                             data_collator=functools.partial(collate, pad_id=tok.pad_token_id))
    trainer.train()

    # --- Srovnání ---
    model.to(device)
    model.generation_config.bad_words_ids = bad_words or None
    tuned_out = translate(model, tok, [source_text(prefix, r[0], r[1]) for r in eval_tagged], device)
    tuned_acc, tuned_n = tag_accuracy(tuned_out, eval_tagged)
    tuned_plain = translate(model, tok, [source_text(prefix, [], r[1]) for r in eval_plain], device)
    tuned_bleu = sacrebleu.corpus_bleu(tuned_plain, [[r[2] for r in eval_plain]]).score
    tuned_probes = translate(model, tok, [source_text(prefix, t, en) for en, t, _ in PROBES], device)
    tuned_context = translate_with_context(model, tok, prefix, eval_context, device)
    tuned_context_bleu = sacrebleu.corpus_bleu(tuned_context, [[r[3] for r in eval_context]]).score if eval_context else 0
    tuned_context_probes = translate_with_context(model, tok, prefix, CONTEXT_PROBES, device)

    os.makedirs(args.out, exist_ok=True)
    report = [f"# Dotrénování na značky ({args.base})\n",
              "| | Původní | Dotrénovaný |", "|---|---:|---:|",
              f"| Značky poslechnuty (vět ověřeno) | {base_acc:.1%} ({base_n}) | {tuned_acc:.1%} ({tuned_n}) |",
              f"| BLEU bez značek | {base_bleu:.1f} | {tuned_bleu:.1f} |",
              f"| BLEU s předchozí replikou ({len(eval_context)} vět) | {base_context_bleu:.1f} | {tuned_context_bleu:.1f} |",
              f"| Zbytky kontextu a věty navíc | {leak_rate(base_context, eval_context):.1%} | "
              f"{leak_rate(tuned_context, eval_context):.1%} |",
              "", "## Ukázky z Troje", ""]
    for (en, tokens, want), before, after in zip(PROBES, base_probes, tuned_probes):
        report += [f"- **{en}** `{' '.join(tokens)}`", f"  - původní: {before}", f"  - dotrénovaný: {after}",
                   f"  - čeká se: {want}"]
    report += ["", "## S předchozí replikou", ""]
    for (prev_en, prev_cs, en, want), before, after in zip(CONTEXT_PROBES, base_context_probes, tuned_context_probes):
        report += [f"- {prev_en} → *{prev_cs}* · **{en}**", f"  - původní: {before}", f"  - dotrénovaný: {after}",
                   f"  - čeká se: {want}"]
    if args.tense_filter:
        report += ["", f"## Vyřazeno kvůli času ({len(tense_dropped):,} titulků)", ""]
        report += [f"- {en} → {cs}" for en, cs in random.Random(5).sample(tense_dropped, min(20, len(tense_dropped)))]
    text = "\n".join(report)
    print(text)
    with open(os.path.join(args.out, "report.md"), "w", encoding="utf-8") as f:
        f.write(text + "\n")

    final = os.path.join(args.out, "model")
    model.save_pretrained(final)
    tok.save_pretrained(final)
    with open(os.path.join(final, "fuze_tags.json"), "w") as f:
        json.dump({"tokens": TOKENS, "prefix": prefix}, f)
    print("uloženo", final)
    if args.hub_repo:
        # Token z HF_TOKEN, jinak z přihlášení (hf auth login).
        model.push_to_hub(args.hub_repo, token=os.environ.get("HF_TOKEN"))
        tok.push_to_hub(args.hub_repo, token=os.environ.get("HF_TOKEN"))
        print("nahráno na https://huggingface.co/" + args.hub_repo)


if __name__ == "__main__":
    main()
