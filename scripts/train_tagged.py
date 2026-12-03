"""Dotrénování OPUS-MT (en → cs) na značky rodu a oslovení.

Vstup: data.tsv.gz ze scripts/prepare_tagged_data.py (značky \\t angličtina \\t čeština).
Značky se přidají do slovníku jako nové tokeny a model se je naučí poslouchat:

  >>ces<< <spk_f> <adr_m> <inf> Would you protect me?   →   Ochránil bys mě?

  <spk_f>/<spk_m>  mluví žena / muž          <adr_f>/<adr_m>  oslovená žena / muž
  <inf>/<frm>      tykání / vykání

Učí se na označených větách (část značek se náhodně vynechá, aby model zvládl i neúplnou
nápovědu) a stejném počtu vět bez značek (drží obecnou kvalitu). Na konci srovnání s původním
modelem: jak často překlad poslechne značky, BLEU na větách bez značek a ukázky z Troje.

Kaggle (GPU T4): viz notebooks/train_tagged_kaggle.ipynb. Kontrola na CPU bez GPU:
  python scripts/train_tagged.py --data data.tsv.gz --smoke
"""
import argparse
import gzip
import json
import math
import os
import random
import sys

import torch
from transformers import (DataCollatorForSeq2Seq, MarianMTModel, MarianTokenizer, Seq2SeqTrainer,
                          Seq2SeqTrainingArguments)

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from prepare_tagged_data import EN_FIRST, EN_SECOND, czech_tags  # noqa: E402

# Značky z přípravy dat → tokeny modelu (pořadí = pořadí id v aplikaci).
TAGS = {"<mluví:žena>": "<spk_f>", "<mluví:muž>": "<spk_m>", "<k:žena>": "<adr_f>", "<k:muž>": "<adr_m>",
        "<tykání>": "<inf>", "<vykání>": "<frm>"}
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
]


def read_data(path, max_tagged, untagged_ratio, seed):
    rng = random.Random(seed)
    tagged, untagged = [], []
    want_untagged = int(max_tagged * untagged_ratio)
    seen_untagged = 0
    with gzip.open(path, "rt", encoding="utf-8") as f:
        for line in f:
            parts = line.rstrip("\n").split("\t")
            if len(parts) != 3:
                continue
            tags, en, cs = parts
            tokens = [TAGS[t] for t in tags.split() if t in TAGS]
            if tokens:
                if len(tagged) < max_tagged:
                    tagged.append((tokens, en, cs))
            else:
                # Rezervoár: rovnoměrný vzorek vět bez značek z celého souboru.
                seen_untagged += 1
                if len(untagged) < want_untagged:
                    untagged.append(([], en, cs))
                elif rng.random() < want_untagged / seen_untagged:
                    untagged[rng.randrange(want_untagged)] = ([], en, cs)
            if len(tagged) >= max_tagged and seen_untagged > want_untagged * 3:
                break
    return tagged, untagged


def source_text(prefix, tokens, en):
    return " ".join([p for p in [prefix] if p] + tokens + [en])


def tag_accuracy(outputs, rows):
    """Podíl překladů, ve kterých se z češtiny pozná stejný rod a oslovení, jaké chtěly značky."""
    checked = hits = 0
    for out, (tokens, en, cs) in zip(outputs, rows):
        speaker, addressee, formality = czech_tags(out)
        for token in tokens:
            want = {"<spk_f>": ("s", "F"), "<spk_m>": ("s", "M"), "<adr_f>": ("a", "F"), "<adr_m>": ("a", "M"),
                    "<inf>": ("f", "inf"), "<frm>": ("f", "form")}[token]
            got = {"s": speaker, "a": addressee, "f": formality}[want[0]]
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


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--data", default="out-data/data.tsv.gz")
    parser.add_argument("--base", default="Helsinki-NLP/opus-mt-tc-big-en-ces_slk")
    parser.add_argument("--out", default="out-tagged")
    parser.add_argument("--max-tagged", type=int, default=600_000)
    parser.add_argument("--untagged-ratio", type=float, default=1.0)
    parser.add_argument("--tag-dropout", type=float, default=0.2)
    parser.add_argument("--neutral-tags", type=float, default=0.5,
                        help="podíl vět bez viditelného rodu, které dostanou náhodnou značku rodu")
    parser.add_argument("--epochs", type=float, default=1.0)
    parser.add_argument("--lr", type=float, default=3e-5)
    parser.add_argument("--batch", type=int, default=32)
    parser.add_argument("--eval-size", type=int, default=600)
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
    tagged, untagged = read_data(args.data, args.max_tagged + args.eval_size, args.untagged_ratio, seed=1)
    rng = random.Random(2)
    rng.shuffle(tagged)
    eval_tagged, tagged = tagged[:args.eval_size], tagged[args.eval_size:]
    eval_plain, untagged = untagged[:args.eval_size], untagged[args.eval_size:]
    print(f"označených {len(tagged):,}, bez značek {len(untagged):,}, kontrolních {len(eval_tagged)} + {len(eval_plain)}")

    # --- Původní model: kontrolní čísla před tréninkem ---
    base_model.to(device)
    base_out = translate(base_model, tok, [source_text(prefix, [], en) for _, en, _ in eval_tagged], device)
    base_acc, base_n = tag_accuracy(base_out, eval_tagged)
    import sacrebleu
    base_plain = translate(base_model, tok, [source_text(prefix, [], en) for _, en, _ in eval_plain], device)
    base_bleu = sacrebleu.corpus_bleu(base_plain, [[cs for _, _, cs in eval_plain]]).score
    base_probes = translate(base_model, tok, [source_text(prefix, [], en) for en, _, _ in PROBES], device)
    base_model.to("cpu")

    # --- Nové tokeny ---
    tok.add_special_tokens({"additional_special_tokens": TOKENS})
    model = base_model
    old_size = model.get_input_embeddings().weight.shape[0]
    model.resize_token_embeddings(len(tok))
    with torch.no_grad():
        embeddings = model.get_input_embeddings().weight
        mean = embeddings[:old_size].mean(dim=0)
        for token in TOKENS:
            embeddings[tok.convert_tokens_to_ids(token)] = mean + 0.01 * torch.randn_like(mean)
    ids = tok(source_text(prefix, ["<spk_f>", "<adr_m>"], "Hello."))["input_ids"]
    tag_ids = [tok.convert_tokens_to_ids(t) for t in TOKENS]
    assert all(t in ids for t in tag_ids[:1]) and tag_ids[0] >= old_size, (ids, tag_ids, old_size)
    print("tokeny značek", dict(zip(TOKENS, tag_ids)), "vstupní slovník", old_size, "→", len(tok))
    # Značky se nesmí objevit v překladu (sdílený slovník = můžou být i na výstupu).
    output_size = model.get_output_embeddings().weight.shape[0]
    bad_words = [[t] for t in tag_ids if t < output_size]
    print("výstupní slovník", output_size, "zakázané značky na výstupu", bad_words)

    # --- Trénovací sada ---
    def encode(rows, dropout):
        sources, targets = [], []
        for tokens, en, cs in rows:
            kept = [t for t in tokens if rng.random() >= dropout]
            sources.append(source_text(prefix, kept, en))
            targets.append(cs)
        batch = tok(sources, text_target=targets, truncation=True, max_length=96)
        return [{"input_ids": i, "attention_mask": m, "labels": l}
                for i, m, l in zip(batch["input_ids"], batch["attention_mask"], batch["labels"])]

    # Věty bez viditelného rodu („Chceš jít?“) s náhodnou značkou: model se naučí, že značka neznamená
    # „změň čas, aby byl rod vidět“ (jinak „Do you want…“ → „Chtěla bys…“).
    def neutral(rows):
        out = []
        for tokens, en, cs in rows:
            low = en.lower()
            if rng.random() < args.neutral_tags and not any(czech_tags(cs)):
                if EN_FIRST.search(low):
                    tokens = tokens + [rng.choice(["<spk_f>", "<spk_m>"])]
                if EN_SECOND.search(low):
                    tokens = tokens + [rng.choice(["<adr_f>", "<adr_m>"])]
            out.append((tokens, en, cs))
        return out

    neutral_rows = neutral(untagged)
    print("vět s neutrální značkou", sum(1 for t, _, _ in neutral_rows if t))
    train = encode(tagged, args.tag_dropout) + encode(neutral_rows, 0.0)
    rng.shuffle(train)
    print("trénovacích příkladů", len(train))

    steps = 8 if args.smoke else None
    training_args = Seq2SeqTrainingArguments(
        output_dir=os.path.join(args.out, "checkpoints"),
        per_device_train_batch_size=args.batch,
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
        dataloader_num_workers=2 if device == "cuda" else 0,
    )
    trainer = Seq2SeqTrainer(model=model, args=training_args, train_dataset=train,
                             data_collator=DataCollatorForSeq2Seq(tok, model=model))
    trainer.train()

    # --- Srovnání ---
    model.to(device)
    model.generation_config.bad_words_ids = bad_words or None
    tuned_out = translate(model, tok, [source_text(prefix, t, en) for t, en, _ in eval_tagged], device)
    tuned_acc, tuned_n = tag_accuracy(tuned_out, eval_tagged)
    tuned_plain = translate(model, tok, [source_text(prefix, [], en) for _, en, _ in eval_plain], device)
    tuned_bleu = sacrebleu.corpus_bleu(tuned_plain, [[cs for _, _, cs in eval_plain]]).score
    tuned_probes = translate(model, tok, [source_text(prefix, t, en) for en, t, _ in PROBES], device)

    os.makedirs(args.out, exist_ok=True)
    report = [f"# Dotrénování na značky ({args.base})\n",
              "| | Původní | Dotrénovaný |", "|---|---:|---:|",
              f"| Značky poslechnuty (vět ověřeno) | {base_acc:.1%} ({base_n}) | {tuned_acc:.1%} ({tuned_n}) |",
              f"| BLEU bez značek | {base_bleu:.1f} | {tuned_bleu:.1f} |", "", "## Ukázky z Troje", ""]
    for (en, tokens, want), before, after in zip(PROBES, base_probes, tuned_probes):
        report += [f"- **{en}** `{' '.join(tokens)}`", f"  - původní: {before}", f"  - dotrénovaný: {after}",
                   f"  - čeká se: {want}"]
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
    if args.hub_repo and os.environ.get("HF_TOKEN"):
        model.push_to_hub(args.hub_repo, token=os.environ["HF_TOKEN"])
        tok.push_to_hub(args.hub_repo, token=os.environ["HF_TOKEN"])
        print("nahráno na https://huggingface.co/" + args.hub_repo)


if __name__ == "__main__":
    main()
