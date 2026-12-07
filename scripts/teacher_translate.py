"""Překlady titulků větším modelem („učitelem“) pro dotrénování malých modelů (destilace).

Z OpenSubtitles en–cs se vybere N replik (60 % takových, kde je v češtině vidět rod, oslovení nebo
skupina) a učitel je přeloží. Do zadání dostane předchozí repliku a poznámky o rodu a oslovení
vyčtené z původního českého titulku, aby překlad byl přesný a zároveň měl správný rod.

Učitelé (--teacher):
  tencent/Hy-MT3-7B                      – stejné zadání jako aplikace u Hy-MT3 (HyMTPrompt.swift),
  utter-project/EuroLLM-9B-Instruct-2512 – obecný chat, systémová zpráva s pokyny pro titulky,
  jiný model s chat šablonou              – jako EuroLLM.

Výstup: teacher.tsv.gz (en \\t překlad učitele \\t původní titulek \\t předchozí en \\t předchozí titulek),
stats.md, sample.md. Zapisuje se průběžně; po přerušení pokračuje, kde skončil.

Použití (Kaggle, 2× T4): notebooks/teacher_kaggle.ipynb
  python scripts/teacher_translate.py --zip cs-en.txt.zip --count 200000 --teacher tencent/Hy-MT3-7B --out teacher
"""
import argparse
import gzip
import os
import random
import re
import sys
from collections import Counter

import torch

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from prepare_hymt_data import labels, notes_text, prompt_text  # noqa: E402
from prepare_tagged_data import CZECH_LETTERS, ENGLISH_WORDS, pairs_from_zip, usable  # noqa: E402

SYSTEM = ("You are a professional subtitle translator from English to Czech. Translate the subtitle line "
          "naturally and idiomatically, as short as a subtitle should be. Use the previous line only as context. "
          "Follow the notes about the speaker, the listener and how they address each other. "
          "Output only the Czech translation of the line.")


def sample(zip_path, limit, count, seed, exclude=frozenset(), min_words=2):
    """Reservoir výběr: (en, cs, předchozí en, předchozí cs, labels)."""
    rng = random.Random(seed)
    want_tagged = int(count * 0.6)
    want_plain = count - want_tagged
    tagged, plain = [], []
    seen_tagged = seen_plain = 0
    previous = ("", "")
    for en, cs in pairs_from_zip(zip_path, limit):
        if not usable(en, cs):
            previous = ("", "")
            continue
        row = (en, cs, previous[0], previous[1], labels(en, cs))
        previous = (en, cs)
        if len(en.split()) < min_words or en in exclude:
            continue
        if any(row[4]):
            seen_tagged += 1
            if len(tagged) < want_tagged:
                tagged.append(row)
            elif rng.random() < want_tagged / seen_tagged:
                tagged[rng.randrange(want_tagged)] = row
        else:
            seen_plain += 1
            if len(plain) < want_plain:
                plain.append(row)
            elif rng.random() < want_plain / seen_plain:
                plain[rng.randrange(want_plain)] = row
    rows = tagged + plain
    rng.shuffle(rows)
    return rows


def messages_for(teacher, row):
    en, _, prev_en, _, lab = row
    previous = [prev_en] if prev_en and len(en.split()) >= 3 else []
    notes = notes_text(*lab)
    if "hy-mt" in teacher.lower():
        return [{"role": "user", "content": prompt_text(en, previous, notes)}]
    parts = []
    if previous:
        parts.append(f"Previous line (context only): {previous[0]}")
    if notes:
        parts.append("Notes: " + " ".join(notes))
    parts.append(f"English: {en}\nCzech:")
    return [{"role": "system", "content": SYSTEM}, {"role": "user", "content": "\n".join(parts)}]


def clean(output, en):
    text = output.strip().split("\n")[0].strip()
    text = re.sub(r"^(Czech|Česky|Překlad)\s*:\s*", "", text)
    if len(text) > 2 and text[0] in "\"„“" and text[-1] in "\"“”":
        text = text[1:-1].strip()
    if not text:
        return ""
    ratio = (len(text) + 1) / (len(en) + 1)
    if ratio < 0.4 or ratio > 2.5:
        return ""
    if ENGLISH_WORDS.search(" " + text.lower() + " ") and not CZECH_LETTERS.search(text.lower()):
        return ""
    return text


def run(args):
    os.makedirs(args.out, exist_ok=True)
    path = os.path.join(args.out, "teacher.tsv.gz")
    done = set()
    if os.path.exists(path):
        with gzip.open(path, "rt", encoding="utf-8") as f:
            done = {line.split("\t", 1)[0] for line in f}
        print("hotovo z minula:", len(done))
    exclude = set()
    for extra in filter(None, args.exclude.split(",")):
        with gzip.open(extra, "rt", encoding="utf-8") as f:
            exclude.update(line.split("\t", 1)[0] for line in f)
        print("vynechat (už přeložené):", len(exclude))
    rows = [r for r in sample(args.zip, args.max_pairs, args.count, args.seed, frozenset(exclude), args.min_words)
            if r[0] not in done]
    print("k překladu:", len(rows))

    from transformers import AutoModelForCausalLM, AutoTokenizer
    tok = AutoTokenizer.from_pretrained(args.teacher, trust_remote_code=True)
    tok.padding_side = "left"
    if tok.pad_token_id is None:
        tok.pad_token = tok.eos_token
    dtype = torch.float16 if torch.cuda.is_available() else torch.float32
    model = AutoModelForCausalLM.from_pretrained(args.teacher, torch_dtype=dtype, trust_remote_code=True,
                                                 device_map="auto" if torch.cuda.is_available() else None).eval()
    device = next(model.parameters()).device

    def render(row):
        messages = messages_for(args.teacher, row)
        if tok.chat_template:
            return tok.apply_chat_template(messages, add_generation_prompt=True, tokenize=False)
        return "\n".join(m["content"] for m in messages) + " "

    # Podobně dlouhé vedle sebe: méně doplňování, rychlejší dávky.
    rows.sort(key=lambda r: len(r[0]))
    stats = Counter()
    with gzip.open(path, "at", encoding="utf-8") as out:
        for start in range(0, len(rows), args.batch):
            chunk = rows[start:start + args.batch]
            enc = tok([render(r) for r in chunk], return_tensors="pt", padding=True, add_special_tokens=False).to(device)
            longest = max(len(r[0]) for r in chunk)
            with torch.inference_mode():
                generated = model.generate(**enc, max_new_tokens=min(160, longest // 2 + 24), do_sample=False,
                                           repetition_penalty=1.05, pad_token_id=tok.pad_token_id)
            for row, ids in zip(chunk, generated[:, enc["input_ids"].shape[1]:]):
                text = clean(tok.decode(ids, skip_special_tokens=True), row[0])
                stats["přeloženo" if text else "vyřazeno"] += 1
                if text:
                    en, cs, prev_en, prev_cs, _ = row
                    out.write("\t".join(v.replace("\t", " ") for v in [en, text, cs, prev_en, prev_cs]) + "\n")
            out.flush()
            if (start // args.batch) % 50 == 0:
                print(f"{start + len(chunk):,}/{len(rows):,}", dict(stats), flush=True)

    with gzip.open(path, "rt", encoding="utf-8") as f:
        lines = f.readlines()
    with open(os.path.join(args.out, "stats.md"), "w", encoding="utf-8") as f:
        f.write(f"# Překlady učitele ({args.teacher})\n\nCelkem {len(lines):,} replik; v tomto běhu {dict(stats)}.\n")
    with open(os.path.join(args.out, "sample.md"), "w", encoding="utf-8") as f:
        f.write(f"# Ukázky ({args.teacher})\n\n")
        for line in random.Random(1).sample(lines, min(60, len(lines))):
            en, teacher, cs, _, _ = line.rstrip("\n").split("\t")
            f.write(f"- **{en}**\n  - učitel: {teacher}\n  - titulky: {cs}\n")
    print(open(os.path.join(args.out, "stats.md"), encoding="utf-8").read())


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--zip", default="cs-en.txt.zip")
    parser.add_argument("--max-pairs", type=int, default=0)
    parser.add_argument("--count", type=int, default=200_000)
    parser.add_argument("--teacher", default="tencent/Hy-MT3-7B")
    parser.add_argument("--batch", type=int, default=48)
    parser.add_argument("--seed", type=int, default=3)
    parser.add_argument("--exclude", default="",
                        help="teacher.tsv.gz z dřívějších běhů (čárkou), jejich věty se znovu nepřekládají")
    parser.add_argument("--min-words", type=int, default=2,
                        help="nejméně slov v replice (delší věty: víc příležitostí naučit se nevynechávat slova)")
    parser.add_argument("--out", default="teacher")
    run(parser.parse_args())
