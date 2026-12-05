"""Dotrénování Hy-MT3 1.8B (Tencent) na poznámky o rodu, oslovení a množném čísle (LoRA).

Kroky (notebooks/train_hymt_kaggle.ipynb je spouští za sebou):
  eval   – překlad ověřovacích příkladů a měření, jak model dodržuje poznámky (před i po tréninku),
  train  – LoRA na data ze scripts/prepare_hymt_data.py (učí se jen odpověď, ne zadání),
  merge  – spojení LoRA s modelem (bf16, safetensors),
  report – srovnání před/po do report.md.
Převod do MLX (8 bitů) a nahrání na Hugging Face dělá notebook (mlx-lm).

Kontrola celé cesty na CPU s malým náhodným modelem stejné architektury:
  python scripts/train_hymt.py smoke --data hymt-data
"""
import argparse
import json
import os
import random
import sys

import torch

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from prepare_hymt_data import labels, notes_text, prompt_text  # noqa: E402

BASE = "tencent/Hy-MT3-1.8B"
TARGETS = ["q_proj", "k_proj", "v_proj", "o_proj", "gate_proj", "up_proj", "down_proj"]

# Ukázky z Troje: (angličtina, předchozí repliky, (mluvčí, oslovený, oslovení, skupina), co se čeká).
PROBES = [
    ("Princes of Troy, on our last night together...", [], ("M", None, None, True), "…"),
    ("Queen Helen and I salute you.", ["Princes of Troy, on our last night together..."], ("M", None, None, True),
     "…vás zdravíme."),
    ("You shouldn't be here.", [], ("F", "M", "inf", False), "Neměl bys tu být."),
    ("That's what you said last night.", [], ("M", "F", "inf", False), "To jsi říkala i minulou noc."),
    ("Did you see it, sir?", [], ("F", "M", "form", False), "Viděl jste to, pane?"),
    ("I've made many mistakes this week.", [], ("F", None, None, False), "…jsem udělala…"),
    ("Hector, Paris, young princes, come. Stand.", [], ("M", None, None, True), "…přistupte. Vstaňte."),
    ("I should have you whipped for your impudence!", [], ("M", "M", "inf", False), "Měl bych tě nechat zbičovat…"),
    ("That's why no one will remember your name.", [], ("M", "M", "inf", False), "…tvé jméno."),
    ("Which does the sea god prefer?", ["Goat or pig?"], ("M", "M", None, False), "Co má bůh moře raději?"),
]


def ids(value):
    """apply_chat_template vrací podle verze transformers seznam, nebo slovník."""
    if isinstance(value, dict) or hasattr(value, "keys"):
        value = value["input_ids"]
    return list(value)


def load_jsonl(path, limit=0):
    rows = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            rows.append(json.loads(line))
            if limit and len(rows) >= limit:
                break
    return rows


def load_model(path, dtype, device_map=None):
    from transformers import AutoModelForCausalLM
    try:
        return AutoModelForCausalLM.from_pretrained(path, torch_dtype=dtype, device_map=device_map)
    except (ValueError, KeyError):
        # Starší transformers architekturu Hunyuan nezná: kód modelu z repozitáře.
        return AutoModelForCausalLM.from_pretrained(path, torch_dtype=dtype, device_map=device_map,
                                                    trust_remote_code=True)


def load_tokenizer(path):
    from transformers import AutoTokenizer
    tok = AutoTokenizer.from_pretrained(path, trust_remote_code=True)
    if tok.pad_token_id is None:
        tok.pad_token = tok.eos_token
    return tok


def encode(tok, prompt, completion, max_len):
    messages = [{"role": "user", "content": prompt}]
    head = ids(tok.apply_chat_template(messages, add_generation_prompt=True, tokenize=True))
    full = ids(tok.apply_chat_template(messages + [{"role": "assistant", "content": completion}], tokenize=True))
    if full[:len(head)] != head:
        # Šablona odpověď skládá jinak: odpověď a konec ručně.
        full = head + tok(completion, add_special_tokens=False)["input_ids"] + [tok.eos_token_id]
    labels_ = [-100] * len(head) + full[len(head):]
    return {"input_ids": full[:max_len], "labels": labels_[:max_len]}


def collate(batch, pad_id):
    width = max(len(item["input_ids"]) for item in batch)
    input_ids, labels_, mask = [], [], []
    for item in batch:
        pad = width - len(item["input_ids"])
        input_ids.append(item["input_ids"] + [pad_id] * pad)
        labels_.append(item["labels"] + [-100] * pad)
        mask.append([1] * len(item["input_ids"]) + [0] * pad)
    return {"input_ids": torch.tensor(input_ids), "labels": torch.tensor(labels_),
            "attention_mask": torch.tensor(mask)}


# MARK: Překlad a měření


def translate(model, tok, prompts, batch=16, max_new=96):
    tok.padding_side = "left"
    device = next(model.parameters()).device
    outputs = []
    for start in range(0, len(prompts), batch):
        chunk = prompts[start:start + batch]
        texts = [tok.apply_chat_template([{"role": "user", "content": p}], add_generation_prompt=True, tokenize=False)
                 for p in chunk]
        enc = tok(texts, return_tensors="pt", padding=True, add_special_tokens=False).to(device)
        with torch.no_grad():
            out = model.generate(**enc, max_new_tokens=max_new, do_sample=False, repetition_penalty=1.05,
                                 pad_token_id=tok.pad_token_id)
        for row in out[:, enc["input_ids"].shape[1]:]:
            text = tok.decode(row, skip_special_tokens=True).strip()
            outputs.append(text.split("\n")[0].strip())
    return outputs


def compliance(rows, outputs):
    """Kolik poznámek překlad dodržel: (dodrženo, porušeno) podle typu poznámky."""
    result = {}
    for row, output in zip(rows, outputs):
        speaker, addressee, formality, group = row["labels"]
        got = labels(row["en"], output)
        checks = []
        if speaker:
            checks.append(("mluvčí", got[0], speaker))
        if group:
            # Skupina: v překladu nesmí být tykání ani rod jednoho osloveného.
            checks.append(("skupina", "bad" if got[2] == "inf" or got[1] else ("ok" if got[3] else None), "ok"))
        else:
            if addressee:
                checks.append(("oslovený", got[1], addressee))
            if formality:
                checks.append(("oslovení", got[2], formality))
        for name, value, wanted in checks:
            ok, bad = result.get(name, (0, 0))
            if value is None:
                continue
            result[name] = (ok + (value == wanted), bad + (value != wanted))
    return result


def chrf(outputs, references):
    try:
        import sacrebleu
        return round(sacrebleu.corpus_chrf(outputs, [references]).score, 1)
    except Exception:
        return None


def evaluation_rows(data_dir, limit):
    rows = []
    for item in load_jsonl(os.path.join(data_dir, "valid.jsonl"), limit):
        en = item["prompt"].rsplit("\n\n", 1)[-1]
        rows.append({"prompt": item["prompt"], "reference": item["completion"], "en": en,
                     "labels": labels(en, item["completion"])})
    return rows


def run_eval(model_path, data_dir, out, limit):
    tok = load_tokenizer(model_path)
    model = load_model(model_path, torch.float16 if torch.cuda.is_available() else torch.float32,
                       device_map="cuda:0" if torch.cuda.is_available() else None).eval()
    rows = evaluation_rows(data_dir, limit)
    outputs = translate(model, tok, [r["prompt"] for r in rows])
    probes = [prompt_text(en, prev, notes_text(*lab)) for en, prev, lab, _ in PROBES]
    probe_outputs = translate(model, tok, probes)
    result = {"compliance": compliance(rows, outputs), "chrf": chrf(outputs, [r["reference"] for r in rows]),
              "probes": probe_outputs, "examples": list(zip([r["en"] for r in rows[:20]], outputs[:20]))}
    with open(out, "w", encoding="utf-8") as f:
        json.dump(result, f, ensure_ascii=False, indent=1)
    print(json.dumps({k: result[k] for k in ("compliance", "chrf")}, ensure_ascii=False))


# MARK: Trénink


def run_train(base, data_dir, out, args):
    from peft import LoraConfig, get_peft_model
    from transformers import Trainer, TrainingArguments

    tok = load_tokenizer(base)
    rows = load_jsonl(os.path.join(data_dir, "train.jsonl"), args.max_examples)
    data = [encode(tok, r["prompt"], r["completion"], args.max_len) for r in rows]
    data = [d for d in data if any(label != -100 for label in d["labels"])]
    print(f"příkladů: {len(data)}, průměrná délka {sum(len(d['input_ids']) for d in data) / max(len(data), 1):.0f} tokenů")

    # T4 neumí bf16: váhy ve fp32, výpočet ve fp16 (autocast), LoRA ve fp32.
    model = load_model(base, torch.float32)
    model.config.use_cache = False
    if args.checkpointing:
        model.gradient_checkpointing_enable(gradient_checkpointing_kwargs={"use_reentrant": False})
        model.enable_input_require_grads()
    model = get_peft_model(model, LoraConfig(r=args.rank, lora_alpha=args.rank * 2, lora_dropout=0.05,
                                             target_modules=TARGETS, task_type="CAUSAL_LM"))
    model.print_trainable_parameters()

    import inspect
    import math
    world = int(os.environ.get("WORLD_SIZE", "1"))
    steps = args.max_steps if args.max_steps > 0 else math.ceil(
        len(data) / (args.batch * args.accumulate * world) * args.epochs)
    options = dict(
        output_dir=os.path.join(out, "checkpoints"), per_device_train_batch_size=args.batch,
        gradient_accumulation_steps=args.accumulate, num_train_epochs=args.epochs, max_steps=args.max_steps,
        learning_rate=args.lr, lr_scheduler_type="cosine", warmup_steps=max(1, int(steps * 0.03)), weight_decay=0.0,
        logging_steps=20, save_strategy="steps", save_steps=500, save_total_limit=2,
        fp16=torch.cuda.is_available() and not args.fp32, report_to=[], remove_unused_columns=False,
        dataloader_num_workers=2, group_by_length=True, ddp_find_unused_parameters=False)
    # Různé verze transformers mají různé volby: neznámé se vynechají.
    known = set(inspect.signature(TrainingArguments.__init__).parameters)
    skipped = [key for key in options if key not in known]
    if skipped:
        print("vynechané volby:", skipped)
    training = TrainingArguments(**{k: v for k, v in options.items() if k in known})
    trainer = Trainer(model=model, args=training, train_dataset=data,
                      data_collator=lambda batch: collate(batch, tok.pad_token_id))
    trainer.train()
    if trainer.is_world_process_zero():
        model.save_pretrained(os.path.join(out, "adapter"))
        tok.save_pretrained(os.path.join(out, "adapter"))


def run_merge(base, adapter, out):
    from peft import PeftModel
    model = load_model(base, torch.bfloat16)
    model = PeftModel.from_pretrained(model, adapter).merge_and_unload()
    model.save_pretrained(out, safe_serialization=True)
    load_tokenizer(base).save_pretrained(out)
    # Šablona chatu jako samostatný soubor (aplikace ji čte přes swift-transformers).
    for name in ["chat_template.jinja", "generation_config.json"]:
        try:
            from huggingface_hub import hf_hub_download
            source = base if os.path.isdir(base) else hf_hub_download(base, name)
            path = os.path.join(base, name) if os.path.isdir(base) else source
            if os.path.exists(path) and not os.path.exists(os.path.join(out, name)):
                with open(path, "rb") as src, open(os.path.join(out, name), "wb") as dst:
                    dst.write(src.read())
        except Exception as error:
            print(f"{name}: {error}")
    print("spojený model:", out, os.listdir(out))


def run_report(before, after, out):
    b, a = json.load(open(before, encoding="utf-8")), json.load(open(after, encoding="utf-8"))
    lines = ["# Dotrénování Hy-MT3 na poznámky o rodu a oslovení\n",
             "## Dodržení poznámek (dodrženo / porušeno, jen kde se rod či oslovení v překladu projeví)\n",
             "| Poznámka | Původní | Dotrénovaný |", "|---|---:|---:|"]
    for name in ["mluvčí", "oslovený", "oslovení", "skupina"]:
        def cell(result):
            ok, bad = result["compliance"].get(name, (0, 0))
            return f"{ok}/{bad} ({ok / max(ok + bad, 1):.0%})"
        lines.append(f"| {name} | {cell(b)} | {cell(a)} |")
    lines += ["", f"chrF k titulkům: původní {b['chrf']}, dotrénovaný {a['chrf']}", "", "## Ukázky z Troje\n"]
    for (en, prev, lab, expected), before_text, after_text in zip(PROBES, b["probes"], a["probes"]):
        lines += [f"- **{en}** ({' '.join(notes_text(*lab))})", f"  - původní: {before_text}",
                  f"  - dotrénovaný: {after_text}", f"  - čeká se: {expected}"]
    text = "\n".join(lines)
    with open(out, "w", encoding="utf-8") as f:
        f.write(text + "\n")
    print(text)


# MARK: Kontrola na CPU


def run_smoke(data_dir, out):
    """Malý náhodný model stejné architektury: trénink, spojení, měření. Ověří kód, ne kvalitu."""
    from transformers import AutoConfig, AutoModelForCausalLM
    os.makedirs(out, exist_ok=True)
    tiny = os.path.join(out, "tiny-base")
    config = AutoConfig.from_pretrained(BASE, trust_remote_code=True)
    print("architektura:", config.model_type, config.architectures)
    for key, value in {"num_hidden_layers": 2, "hidden_size": 128, "intermediate_size": 256,
                       "num_attention_heads": 4, "num_key_value_heads": 2, "head_dim": 32}.items():
        if hasattr(config, key):
            setattr(config, key, value)
    if hasattr(config, "attention_head_dim"):
        config.attention_head_dim = 32
    model = AutoModelForCausalLM.from_config(config, trust_remote_code=True)
    model.save_pretrained(tiny)
    tok = load_tokenizer(BASE)
    tok.save_pretrained(tiny)
    sample = encode(tok, "Translate the following segment into Czech, without additional explanation.\n\nHello.",
                    "Ahoj.", 256)
    answer = [t for t, label in zip(sample["input_ids"], sample["labels"]) if label != -100]
    print("odpověď v trénovacích datech:", repr(tok.decode(answer)))
    assert "Ahoj." in tok.decode(answer), "maska učí jinou část než odpověď"
    args = argparse.Namespace(max_examples=64, max_len=256, rank=4, batch=4, accumulate=1, epochs=1, max_steps=4,
                              lr=1e-3, fp32=True, checkpointing=False)
    run_train(tiny, data_dir, out, args)
    run_merge(tiny, os.path.join(out, "adapter"), os.path.join(out, "merged"))
    run_eval(os.path.join(out, "merged"), data_dir, os.path.join(out, "eval.json"), 8)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("step", choices=["eval", "train", "merge", "report", "smoke"])
    parser.add_argument("--base", default=BASE)
    parser.add_argument("--model", default=BASE, help="pro eval: cesta k modelu")
    parser.add_argument("--data", default="hymt-data")
    parser.add_argument("--out", default="hymt-out")
    parser.add_argument("--adapter", default="hymt-out/adapter")
    parser.add_argument("--before", default="eval_before.json")
    parser.add_argument("--after", default="eval_after.json")
    parser.add_argument("--limit", type=int, default=300)
    parser.add_argument("--max-examples", type=int, default=0)
    parser.add_argument("--max-len", type=int, default=320)
    parser.add_argument("--rank", type=int, default=16)
    parser.add_argument("--batch", type=int, default=8)
    parser.add_argument("--accumulate", type=int, default=2)
    parser.add_argument("--epochs", type=float, default=1)
    parser.add_argument("--max-steps", type=int, default=-1)
    parser.add_argument("--lr", type=float, default=2e-4)
    parser.add_argument("--fp32", action="store_true")
    parser.add_argument("--no-checkpointing", dest="checkpointing", action="store_false")
    args = parser.parse_args()
    random.seed(1)
    if args.step == "eval":
        run_eval(args.model, args.data, args.out, args.limit)
    elif args.step == "train":
        run_train(args.base, args.data, args.out, args)
    elif args.step == "merge":
        run_merge(args.base, args.adapter, args.out)
    elif args.step == "report":
        run_report(args.before, args.after, args.out)
    else:
        run_smoke(args.data, args.out)
