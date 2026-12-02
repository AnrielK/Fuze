"""Převod Helsinki-NLP/opus-mt-en-cs (MarianMT) do Core ML pro offline překlad titulků ve Fuze.

Výstup (složka out/):
  Encoder.mlpackage  input_ids, attention_mask [1, 64] -> hidden [1, 64, 512]
  Decoder.mlpackage  decoder_input_ids [1, 96], encoder_hidden_states, encoder_attention_mask, index [1]
                     -> logits [1, vocab] pro pozici `index`
  tokenizer.json     kusy SentencePiece se skóre (zdroj) a slovník kus -> id

Pevné délky obcházejí dynamické masky v transformers; výplň řeší masky a kauzalita dekodéru.
Na konci se kontroluje, že tokenizace v Pythonu (stejný algoritmus jako ve Swiftu) a hladové
dekódování přes Core ML dávají totéž co transformers.
"""
import json
import os
import sys
import unicodedata

import numpy as np
import torch
import coremltools as ct
from transformers import MarianMTModel, MarianTokenizer

NAME = os.environ.get("OPUS_MODEL", "Helsinki-NLP/opus-mt-en-cs")
SRC_LEN = 64
DEC_LEN = 96
# Dekodér zpracuje naráz tolik paprsků (beam search); kodér běží jednou a jeho výstup se zopakuje.
BEAM = int(os.environ.get("OPUS_BEAM", "1"))
OUT = "out"
os.makedirs(OUT, exist_ok=True)

tok = MarianTokenizer.from_pretrained(NAME)
model = MarianMTModel.from_pretrained(NAME, attn_implementation="eager").eval()
cfg = model.config
PAD, EOS, UNK = cfg.pad_token_id, cfg.eos_token_id, tok.unk_token_id
print("pad", PAD, "eos", EOS, "unk", UNK, "vocab", cfg.vocab_size, "d_model", cfg.d_model)


class Encoder(torch.nn.Module):
    def __init__(self, m):
        super().__init__()
        self.encoder = m.get_encoder()

    def forward(self, input_ids, attention_mask):
        return self.encoder(input_ids=input_ids, attention_mask=attention_mask).last_hidden_state


class Decoder(torch.nn.Module):
    def __init__(self, m):
        super().__init__()
        self.decoder = m.get_decoder()
        self.lm_head = m.lm_head
        self.register_buffer("bias", m.final_logits_bias.clone())

    def forward(self, decoder_input_ids, encoder_hidden_states, encoder_attention_mask, index):
        h = self.decoder(input_ids=decoder_input_ids, encoder_hidden_states=encoder_hidden_states,
                         encoder_attention_mask=encoder_attention_mask, use_cache=False).last_hidden_state
        h = h.index_select(1, index).squeeze(1)
        return self.lm_head(h) + self.bias


def quantize(mlmodel):
    config = ct.optimize.coreml.OptimizationConfig(
        global_config=ct.optimize.coreml.OpLinearQuantizerConfig(mode="linear_symmetric"))
    return ct.optimize.coreml.linear_quantize_weights(mlmodel, config=config)


with torch.no_grad():
    ids = torch.full((1, SRC_LEN), PAD, dtype=torch.long)
    mask = torch.zeros((1, SRC_LEN), dtype=torch.long)
    ids[0, :3] = torch.tensor([10, 20, EOS])
    mask[0, :3] = 1
    enc = Encoder(model).eval()
    traced_enc = torch.jit.trace(enc, (ids, mask))
    hidden = enc(ids, mask)
    dec = Decoder(model).eval()
    dids = torch.full((BEAM, DEC_LEN), PAD, dtype=torch.long)
    index = torch.tensor([0], dtype=torch.long)
    traced_dec = torch.jit.trace(dec, (dids, hidden.repeat(BEAM, 1, 1), mask.repeat(BEAM, 1), index))

target = ct.target.iOS17
enc_ml = ct.convert(traced_enc, convert_to="mlprogram", minimum_deployment_target=target,
                    inputs=[ct.TensorType(name="input_ids", shape=(1, SRC_LEN), dtype=np.int32),
                            ct.TensorType(name="attention_mask", shape=(1, SRC_LEN), dtype=np.int32)],
                    outputs=[ct.TensorType(name="hidden", dtype=np.float32)])
dec_ml = ct.convert(traced_dec, convert_to="mlprogram", minimum_deployment_target=target,
                    inputs=[ct.TensorType(name="decoder_input_ids", shape=(BEAM, DEC_LEN), dtype=np.int32),
                            ct.TensorType(name="encoder_hidden_states", shape=(BEAM, SRC_LEN, cfg.d_model),
                                          dtype=np.float32),
                            ct.TensorType(name="encoder_attention_mask", shape=(BEAM, SRC_LEN), dtype=np.int32),
                            ct.TensorType(name="index", shape=(1,), dtype=np.int32)],
                    outputs=[ct.TensorType(name="logits", dtype=np.float32)])
# int8 = poloviční velikost, fp16 = přesnější (váhy jen v poloviční přesnosti).
if os.environ.get("OPUS_PRECISION", "int8") == "int8":
    enc_ml = quantize(enc_ml)
    dec_ml = quantize(dec_ml)
enc_ml.save(f"{OUT}/Encoder.mlpackage")
dec_ml.save(f"{OUT}/Decoder.mlpackage")

# Tokenizer: kusy zdrojového SentencePiece (normální typ) se skóre a sdílený slovník.
sp = tok.spm_source
pieces = []
for i in range(sp.get_piece_size()):
    if sp.is_unknown(i) or sp.is_control(i):
        continue
    pieces.append([sp.id_to_piece(i), float(sp.get_score(i))])
vocab = tok.get_vocab()
# Některé modely (tc-big) mají oddělený slovník cílového jazyka.
target_vocab = dict(tok.target_encoder) if getattr(tok, "separate_vocabs", False) else vocab
# Vícejazyčné modely chtějí na začátku věty značku cílového jazyka, např. >>ces<<.
LANG_CODES = {"cs": ">>ces<<", "sk": ">>slk<<"}
targets = {code: vocab[token] for code, token in LANG_CODES.items() if token in vocab}
DEFAULT_TARGET = targets.get("cs")
print("targets", targets, "separate vocabs", target_vocab is not vocab)
payload = {"pieces": pieces, "vocab": vocab, "pad": PAD, "eos": EOS, "unk": UNK,
           "srcLength": SRC_LEN, "decLength": DEC_LEN, "beam": BEAM, "model": NAME, "targets": targets}
if target_vocab is not vocab:
    payload["targetVocab"] = target_vocab
with open(f"{OUT}/tokenizer.json", "w", encoding="utf-8") as f:
    json.dump(payload, f, ensure_ascii=False)
print("pieces", len(pieces), "vocab", len(vocab))

# --- Kontrola: stejný algoritmus jako ve Swiftu ---
piece_score = {p: s for p, s in pieces}
max_len = max(len(p) for p in piece_score)
unk_score = min(piece_score.values()) - 10.0


def normalize(text):
    text = unicodedata.normalize("NFKC", text)
    text = " ".join(text.split())
    return "▁" + text.replace(" ", "▁")


def encode(text):
    chars = normalize(text)
    n = len(chars)
    best = [-1e18] * (n + 1)
    back = [(0, None)] * (n + 1)
    best[0] = 0.0
    for end in range(1, n + 1):
        for length in range(1, min(max_len, end) + 1):
            start = end - length
            if best[start] <= -1e17:
                continue
            piece = chars[start:end]
            score = piece_score.get(piece)
            if score is None:
                if length != 1:
                    continue
                score = unk_score
                piece = None
            if best[start] + score > best[end]:
                best[end] = best[start] + score
                back[end] = (start, piece)
    out = []
    end = n
    while end > 0:
        start, piece = back[end]
        out.append(vocab.get(piece, UNK) if piece is not None else UNK)
        end = start
    prefix = [DEFAULT_TARGET] if DEFAULT_TARGET is not None else []
    return (prefix + list(reversed(out)))[: SRC_LEN - 1] + [EOS]


def decode(ids):
    inverse = {v: k for k, v in target_vocab.items()}
    text = "".join(inverse.get(i, "") for i in ids if i not in (PAD, EOS, UNK))
    return text.replace("▁", " ").strip()


samples = ["Hello, how are you?", "I'll be back in five minutes.", "Don't move! Put the gun down.",
           "We need to talk about what happened last night.", "Santa Claus is coming to town.",
           "It's   a  beautiful day — isn't it?", "I've never seen anything like this before.",
           "Where were you on the night of December 24th?", "Thank you so much, I really appreciate it.",
           "Who's there?"]
mismatch = 0
for s in samples:
    ref = tok((">>ces<< " if DEFAULT_TARGET is not None else "") + s).input_ids
    mine = encode(s)
    if ref != mine:
        mismatch += 1
        print("TOKEN MISMATCH", s, ref, mine)
print(f"tokenizace: {len(samples) - mismatch}/{len(samples)} shod")

if sys.platform == "darwin":
    enc_rt = ct.models.MLModel(f"{OUT}/Encoder.mlpackage")
    dec_rt = ct.models.MLModel(f"{OUT}/Decoder.mlpackage")
    for s in samples:
        src = encode(s)
        ids = np.full((1, SRC_LEN), PAD, dtype=np.int32)
        msk = np.zeros((1, SRC_LEN), dtype=np.int32)
        ids[0, : len(src)] = src
        msk[0, : len(src)] = 1
        hid = enc_rt.predict({"input_ids": ids, "attention_mask": msk})["hidden"]
        hid_b = np.repeat(hid, BEAM, axis=0)
        msk_b = np.repeat(msk, BEAM, axis=0)
        out = [PAD]
        for t in range(DEC_LEN - 1):
            d = np.full((BEAM, DEC_LEN), PAD, dtype=np.int32)
            d[:, : len(out)] = out
            logits = dec_rt.predict({"decoder_input_ids": d, "encoder_hidden_states": hid_b,
                                     "encoder_attention_mask": msk_b,
                                     "index": np.array([len(out) - 1], dtype=np.int32)})["logits"][0]
            logits[PAD] = -np.inf
            nxt = int(np.argmax(logits))
            if nxt == EOS:
                break
            out.append(nxt)
        ref = model.generate(**tok([(">>ces<< " if DEFAULT_TARGET is not None else "") + s], return_tensors="pt"),
                             num_beams=1, do_sample=False, max_new_tokens=DEC_LEN)
        print("EN:", s)
        print("  HF    :", tok.decode(ref[0], skip_special_tokens=True))
        print("  CoreML:", decode(out[1:]))

# --- Kontrola beam search (stejný algoritmus jako ve Swiftu) proti transformers ---
if sys.platform == "darwin" and os.environ.get("OPUS_BEAM_CHECK") == "1":
    W = 4

    def log_softmax(x):
        x = x.astype(np.float64)
        m = np.max(x)
        return x - (m + np.log(np.sum(np.exp(x - m))))

    def beam(s):
        src = encode(s)
        ids = np.full((1, SRC_LEN), PAD, dtype=np.int32)
        msk = np.zeros((1, SRC_LEN), dtype=np.int32)
        ids[0, : len(src)] = src
        msk[0, : len(src)] = 1
        hid = enc_rt.predict({"input_ids": ids, "attention_mask": msk})["hidden"]
        hid_b = np.repeat(hid, BEAM, axis=0)
        msk_b = np.repeat(msk, BEAM, axis=0)
        beams = [([], 0.0)]
        finished = []
        for step in range(DEC_LEN - 1):
            exp = []
            for off in range(0, len(beams), BEAM):
                chunk = beams[off: off + BEAM]
                d = np.full((BEAM, DEC_LEN), PAD, dtype=np.int32)
                for r in range(BEAM):
                    toks = chunk[min(r, len(chunk) - 1)][0]
                    d[r, 1: 1 + len(toks)] = toks
                lg = dec_rt.predict({"decoder_input_ids": d, "encoder_hidden_states": hid_b,
                                     "encoder_attention_mask": msk_b,
                                     "index": np.array([step], dtype=np.int32)})["logits"]
                for r, (toks, lp) in enumerate(chunk):
                    row = lg[r].copy()
                    row[PAD] = -np.inf
                    ls = log_softmax(row)
                    for t in np.argsort(-row)[:W]:
                        exp.append((toks + [int(t)], lp + float(ls[t])))
            exp.sort(key=lambda b: -b[1])
            beams = []
            for toks, lp in exp:
                if toks[-1] == EOS:
                    finished.append((toks[:-1], lp))
                else:
                    beams.append((toks, lp))
                if len(beams) == W:
                    break
            if len(finished) >= W:
                worst = sorted([lp / max(len(t), 1) for t, lp in finished], reverse=True)[W - 1]
                best_open = beams[0][1] / (step + 1) if beams else -np.inf
                if best_open <= worst:
                    break
            if not beams:
                break
        if not finished:
            finished = beams
        finished.sort(key=lambda b: -(b[1] / max(len(b[0]), 1)))
        return [(decode(t), lp / max(len(t), 1)) for t, lp in finished]

    dialog = ["Are you coming with us tonight?", "I told you, I can't. My mother is sick.",
              "You never have time for me.", "That's not true and you know it.",
              "Sir, may I see your ticket, please?", "I'm sorry, I must have left it at home.",
              "Don't move! Put the gun down.", "Where were you on the night of December 24th?"]
    for s in dialog:
        cands = beam(s)
        ref = model.generate(**tok([(">>ces<< " if DEFAULT_TARGET is not None else "") + s], return_tensors="pt"),
                             num_beams=4, max_new_tokens=DEC_LEN)
        print("EN:", s)
        print("  HF beam :", tok.decode(ref[0], skip_special_tokens=True))
        for text, score in cands[:4]:
            print(f"  CoreML {score:.3f}: {text}")
