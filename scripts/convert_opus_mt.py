"""Převod Helsinki-NLP OPUS-MT (MarianMT) do Core ML pro offline překlad titulků ve Fuze.

Formát balíčku 3 (složka out/):
  Encoder.mlpackage  input_ids, attention_mask [1, S]
                     -> cross_k, cross_v [L, H, S, dh]   (klíče a hodnoty cross-attention všech vrstev,
                                                          počítají se jen jednou na repliku)
  Decoder.mlpackage  jeden krok dekodéru s KV cache:
                     input_ids [B, 1], position [1], self_k, self_v [L, B, H, T, dh],
                     cross_k, cross_v [L, H, S, dh], encoder_attention_mask [1, S]
                     -> values, indices [B, K]  (K nejlepších tokenů, log-softmax už v modelu)
                        new_k, new_v [L, B, H, dh] (klíč a hodnota nového tokenu; aplikace je zapíše
                                                    do cache na pozici `position`)
  tokenizer.json     kusy SentencePiece se skóre (zdroj) a slovník kus -> id

B je počet paprsků beam search (OPUS_BEAM), T maximální délka překladu, S délka zdroje.
Pevné délky obcházejí dynamické tvary; výplň řeší masky.

Kontroly:
  * vždy: dekodér s cache (PyTorch) dává stejné logity jako dekodér z transformers,
          beam search stejným algoritmem jako ve Swiftu dává stejný výsledek jako generate()
  * se skutečným modelem: tokenizace v Pythonu (stejný algoritmus jako ve Swiftu) = MarianTokenizer
  * na macOS: totéž přes Core ML (skutečný běh modelu)

OPUS_SELFTEST=1 použije náhodně inicializovaný model se stejnou architekturou (bez stahování),
ověří kontroly a převod do Core ML. Hodí se na Linuxu bez přístupu na Hugging Face.
"""
import json
import math
import os
import sys
import unicodedata

import numpy as np
import torch
import coremltools as ct
from transformers import MarianConfig, MarianMTModel

FORMAT = 3
NAME = os.environ.get("OPUS_MODEL", "Helsinki-NLP/opus-mt-en-cs")
SELFTEST = os.environ.get("OPUS_SELFTEST") == "1"
SRC_LEN = 64
DEC_LEN = 96
# Paprsků naráz (beam search); 1 = hladové dekódování.
BEAM = int(os.environ.get("OPUS_BEAM", "4"))
# Kolik nejlepších tokenů vrací dekodér pro každý paprsek (transformers bere 2 × počet paprsků).
TOP_K = max(2 * BEAM, 4)
PRECISION = os.environ.get("OPUS_PRECISION", "int8")  # int8 | fp16 | palette6
OUT = os.environ.get("OPUS_OUT", "out")
NEG = -1e4  # dost záporné i pro fp16
os.makedirs(OUT, exist_ok=True)

if SELFTEST:
    torch.manual_seed(0)
    cfg = MarianConfig(vocab_size=1200, d_model=512, encoder_layers=6, decoder_layers=6,
                       encoder_attention_heads=8, decoder_attention_heads=8,
                       encoder_ffn_dim=2048, decoder_ffn_dim=2048, pad_token_id=1199,
                       decoder_start_token_id=1199, eos_token_id=0, max_position_embeddings=512,
                       scale_embedding=True, activation_function="swish")
    model = MarianMTModel(cfg).eval()
    # Náhodné váhy dávají ploché rozdělení; zostření dělá výstupy rozlišitelnější.
    with torch.no_grad():
        model.model.shared.weight.mul_(4)
        model.final_logits_bias[0, cfg.eos_token_id] = 4.0  # ať věty i končí
    tok = None
    PAD, EOS, UNK = cfg.pad_token_id, cfg.eos_token_id, 1
else:
    from transformers import MarianTokenizer
    tok = MarianTokenizer.from_pretrained(NAME)
    model = MarianMTModel.from_pretrained(NAME, attn_implementation="eager").eval()
    cfg = model.config
    PAD, EOS, UNK = cfg.pad_token_id, cfg.eos_token_id, tok.unk_token_id

L = cfg.decoder_layers
H = cfg.decoder_attention_heads
D = cfg.d_model
DH = D // H
print("model", NAME, "pad", PAD, "eos", EOS, "unk", UNK, "vocab", cfg.vocab_size, "d_model", D,
      "layers", L, "heads", H, "beam", BEAM, "precision", PRECISION)


class Encoder(torch.nn.Module):
    """Kodér + projekce klíčů a hodnot cross-attention pro všechny vrstvy dekodéru."""

    def __init__(self, m):
        super().__init__()
        self.encoder = m.get_encoder()
        self.layers = m.get_decoder().layers

    def forward(self, input_ids, attention_mask):
        hidden = self.encoder(input_ids=input_ids, attention_mask=attention_mask).last_hidden_state  # [1,S,D]
        ks, vs = [], []
        for layer in self.layers:
            att = layer.encoder_attn
            ks.append(att.k_proj(hidden).view(SRC_LEN, H, DH).transpose(0, 1))  # [H,S,dh]
            vs.append(att.v_proj(hidden).view(SRC_LEN, H, DH).transpose(0, 1))
        return torch.stack(ks), torch.stack(vs)  # [L,H,S,dh]


class DecoderStep(torch.nn.Module):
    """Jeden krok dekodéru MarianMT s KV cache (post-norm, stejně jako MarianDecoderLayer)."""

    def __init__(self, m):
        super().__init__()
        dec = m.get_decoder()
        self.embed = dec.embed_tokens
        self.scale = dec.embed_scale
        self.positions = dec.embed_positions
        self.layers = dec.layers
        self.lm_head = m.lm_head
        bias = m.final_logits_bias.clone().reshape(-1)
        bias[PAD] = NEG  # výplň se nikdy negeneruje
        self.register_buffer("bias", bias)
        self.register_buffer("steps", torch.arange(DEC_LEN, dtype=torch.int32).view(1, 1, DEC_LEN, 1))
        self.act = dec.layers[0].activation_fn

    def forward(self, input_ids, position, self_k, self_v, cross_k, cross_v, encoder_attention_mask):
        b = input_ids.shape[0]
        x = self.embed(input_ids) * self.scale  # [B,1,D]
        x = x + self.positions.weight.index_select(0, position).unsqueeze(0)
        # Pozice, které už jsou v cache (a ta právě zapisovaná); zbytek se maskuje.
        onehot = (self.steps == position).to(x.dtype)  # [1,1,T,1]
        future = (self.steps > position).to(x.dtype).view(1, 1, 1, DEC_LEN) * NEG
        enc_mask = (1.0 - encoder_attention_mask.to(x.dtype)).view(1, 1, 1, SRC_LEN) * NEG
        new_k, new_v = [], []
        for i, layer in enumerate(self.layers):
            att = layer.self_attn
            residual = x
            q = (att.q_proj(x) * att.scaling).view(b, 1, H, DH).transpose(1, 2)  # [B,H,1,dh]
            k = att.k_proj(x).view(b, 1, H, DH).transpose(1, 2)
            v = att.v_proj(x).view(b, 1, H, DH).transpose(1, 2)
            keys = self_k[i] * (1.0 - onehot) + k * onehot  # [B,H,T,dh]
            values = self_v[i] * (1.0 - onehot) + v * onehot
            w = torch.softmax(torch.matmul(q, keys.transpose(2, 3)) + future, dim=-1)
            h = torch.matmul(w, values).transpose(1, 2).reshape(b, 1, D)
            x = layer.self_attn_layer_norm(residual + att.out_proj(h))
            new_k.append(k.squeeze(2))
            new_v.append(v.squeeze(2))

            cross = layer.encoder_attn
            residual = x
            q = (cross.q_proj(x) * cross.scaling).view(b, 1, H, DH).transpose(1, 2)
            w = torch.softmax(torch.matmul(q, cross_k[i].transpose(1, 2).unsqueeze(0)) + enc_mask, dim=-1)
            h = torch.matmul(w, cross_v[i].unsqueeze(0)).transpose(1, 2).reshape(b, 1, D)
            x = layer.encoder_attn_layer_norm(residual + cross.out_proj(h))

            residual = x
            x = layer.final_layer_norm(residual + layer.fc2(self.act(layer.fc1(x))))
        logits = self.lm_head(x[:, 0]) + self.bias  # [B,V]
        values, indices = torch.topk(torch.log_softmax(logits, dim=-1), TOP_K, dim=-1)
        return values, indices.to(torch.int32), torch.stack(new_k), torch.stack(new_v)


encoder = Encoder(model).eval()
step = DecoderStep(model).eval()


def empty_cache(batch=BEAM):
    return torch.zeros(L, batch, H, DEC_LEN, DH), torch.zeros(L, batch, H, DEC_LEN, DH)


def encode_torch(src):
    ids = torch.full((1, SRC_LEN), PAD, dtype=torch.int32)
    msk = torch.zeros((1, SRC_LEN), dtype=torch.int32)
    ids[0, : len(src)] = torch.tensor(src, dtype=torch.int32)
    msk[0, : len(src)] = 1
    return ids, msk


# --- Kontrola 1: dekodér s cache = dekodér z transformers ---
with torch.no_grad():
    src = [5, 17, 42, 99, 7, EOS] if SELFTEST else tok("Hello, how are you today?").input_ids
    ids, msk = encode_torch(src)
    ck, cv = encoder(ids, msk)
    hidden = model.get_encoder()(input_ids=ids.long(), attention_mask=msk.long()).last_hidden_state
    prefix = [PAD, 11, 23, 57, 3, 81, 9]
    ref = model(encoder_outputs=(hidden,), attention_mask=msk.long(),
                decoder_input_ids=torch.tensor([prefix])).logits[0]
    ref[:, PAD] = -float("inf")
    ref = torch.log_softmax(ref, -1)
    sk, sv = empty_cache(1)
    worst = 0.0
    for t, token in enumerate(prefix):
        values, indices, nk, nv = step(torch.tensor([[token]], dtype=torch.int32), torch.tensor([t], dtype=torch.int32),
                                       sk, sv, ck, cv, msk)
        sk[:, :, :, t], sv[:, :, :, t] = nk, nv
        expect_v, expect_i = torch.topk(ref[t], TOP_K)
        assert indices[0].tolist() == expect_i.tolist(), (t, indices[0].tolist(), expect_i.tolist())
        worst = max(worst, (values[0] - expect_v).abs().max().item())
    print(f"dekodér s cache = transformers (max. rozdíl log-prob {worst:.2e})")
    assert worst < 1e-3


CACHE_DTYPE = np.float32  # Core ML běh níže přepne na float16


def beam_search(run_step, src, width=BEAM, max_steps=DEC_LEN - 1, prefix=(), block_repeats=False):
    """Stejný algoritmus jako OfflineTranslator.beamSearchCached ve Swiftu.

    `run_step(tokens [B], position, self_k, self_v)` -> values, indices [B,K], new_k, new_v [L,B,H,dh]
    `prefix`: vynucený začátek překladu (překlad předchozí repliky); vrací se jen pokračování.
    """
    prefix = list(prefix)
    P = len(prefix)
    sk, sv = (np.zeros((L, BEAM, H, DEC_LEN, DH), dtype=CACHE_DTYPE) for _ in range(2))
    # Předvyplnění cache vynuceným začátkem; všechny řádky stejně, výstupy se zahodí.
    for t in range(P):
        token = PAD if t == 0 else prefix[t - 1]
        _, _, nk, nv = run_step(np.full(BEAM, token, dtype=np.int32), t, sk, sv)
        sk[:, :, :, t], sv[:, :, :, t] = nk, nv
    beams = [([], 0.0, 0)]  # vygenerované tokeny, log-prob, řádek v cache
    finished = []
    done = False
    for t in range(P, P + max_steps):
        if t >= DEC_LEN - 1:
            break
        rows = [PAD if t == 0 else (prefix + b[0])[-1] for b in beams]
        rows += [rows[-1]] * (BEAM - len(rows))
        # Cache řádku r patří paprsku r (po přeuspořádání níže).
        values, indices, nk, nv = run_step(np.array(rows, dtype=np.int32), t, sk, sv)
        expansions = []
        for r, (toks, lp, _) in enumerate(beams):
            for j in range(TOP_K if width > 1 else 1):
                # Po vynuceném začátku nesmí překlad hned skončit (jako min_new_tokens=1),
                # jinak model bere předchozí repliku za celý překlad a vrátí prázdný text.
                if P and t == P and int(indices[r, j]) == EOS:
                    continue
                # Stejný token potřetí za sebou ne (zacyklení „. . . . .“).
                if block_repeats and len(toks) >= 2 and toks[-1] == toks[-2] == int(indices[r, j]):
                    continue
                expansions.append((toks + [int(indices[r, j])], lp + float(values[r, j]), r))
        expansions.sort(key=lambda e: -e[1])
        survivors = []
        for rank, (toks, lp, parent) in enumerate(expansions):
            if toks[-1] == EOS:
                # Jako transformers: dokončená věta se bere jen mezi `width` nejlepšími kandidáty.
                if rank < width:
                    finished.append((toks[:-1], lp))
            else:
                survivors.append((toks, lp, parent))
            if len(survivors) == width:
                break
        # Nová cache: řádek i dostane historii rodiče a klíč nového tokenu rodiče na pozici t.
        nsk, nsv = np.zeros_like(sk), np.zeros_like(sv)
        for i, (_, _, parent) in enumerate(survivors):
            nsk[:, i, :, :t] = sk[:, parent, :, :t]
            nsv[:, i, :, :t] = sv[:, parent, :, :t]
            nsk[:, i, :, t] = nk[:, parent]
            nsv[:, i, :, t] = nv[:, parent]
        sk, sv = nsk, nsv
        beams = [(toks, lp, i) for i, (toks, lp, _) in enumerate(survivors)]
        if len(finished) >= width:
            worst = sorted([lp / max(len(tk), 1) for tk, lp in finished], reverse=True)[width - 1]
            best_open = beams[0][1] / (t - P + 1) if beams else -np.inf
            if best_open <= worst:
                done = True
                break
        if not beams:
            done = True
            break
    if not done:
        # Došla délka: otevřené paprsky se počítají mezi kandidáty (transformers finalize).
        finished += [(tk, lp) for tk, lp, _ in beams]
    finished.sort(key=lambda b: -(b[1] / max(len(b[0]), 1)))
    return finished


def torch_runner(src):
    ids, msk = encode_torch(src)
    with torch.no_grad():
        ck, cv = encoder(ids, msk)

    def run(tokens, t, sk, sv):
        with torch.no_grad():
            v, i, nk, nv = step(torch.from_numpy(tokens).view(-1, 1), torch.tensor([t], dtype=torch.int32),
                                torch.from_numpy(sk), torch.from_numpy(sv), ck, cv, msk)
        return v.numpy(), i.numpy(), nk.numpy(), nv.numpy()
    return run


# --- Kontrola 2: beam search (algoritmus ze Swiftu) = generate() ---
if SELFTEST:
    beam_sources = [[5, 17, 42, 99, 7, EOS], [300, 12, 8, EOS], [77, 66, 55, 44, 33, 22, 11, EOS]]
else:
    beam_sources = [tok(s).input_ids for s in ["Are you coming with us tonight?", "Don't move! Put the gun down."]]
for src in beam_sources:
    ids, msk = encode_torch(src)
    n_new = 20 if SELFTEST else DEC_LEN
    if BEAM > 1:
        ref = model.generate(input_ids=ids.long(), attention_mask=msk.long(), num_beams=BEAM, num_return_sequences=1,
                             length_penalty=1.0, early_stopping=False, max_new_tokens=n_new, do_sample=False,
                             bad_words_ids=[[PAD]])
    else:
        ref = model.generate(input_ids=ids.long(), attention_mask=msk.long(), num_beams=1, do_sample=False,
                             max_new_tokens=n_new, bad_words_ids=[[PAD]])
    ref_tokens = [t for t in ref[0].tolist()[1:] if t != EOS and t != PAD]
    mine = beam_search(torch_runner(src), src, max_steps=n_new)[0][0]
    ok = mine == ref_tokens
    if not ok and len(mine) == n_new:
        # Při dosažení délky transformers na poslední místo zapíše EOS; skóre je stejné.
        ok = mine[:-1] == ref_tokens[: n_new - 1]
    print("beam", "OK" if ok else "ROZDÍL", len(ref_tokens), len(mine), ref_tokens[-8:], mine[-8:])
    if SELFTEST and not ok:
        raise SystemExit("beam search se liší od transformers")

# Vynucený začátek překladu (navázání na předchozí repliku) = generate() s decoder_input_ids.
for src in beam_sources[:2]:
    ids, msk = encode_torch(src)
    forced = [11, 23, 57] if SELFTEST else tok("Hello.").input_ids[:-1]
    n_new = 20 if SELFTEST else DEC_LEN - 1 - len(forced)
    ref = model.generate(input_ids=ids.long(), attention_mask=msk.long(), decoder_input_ids=torch.tensor([[PAD] + forced]),
                         num_beams=BEAM, length_penalty=1.0, early_stopping=False, max_new_tokens=n_new,
                         min_new_tokens=1, do_sample=False, bad_words_ids=[[PAD]])
    ref_tokens = [t for t in ref[0].tolist()[1 + len(forced):] if t != EOS and t != PAD]
    mine = beam_search(torch_runner(src), src, max_steps=n_new, prefix=forced)[0][0]
    ok = mine == ref_tokens or (len(mine) == n_new and mine[:-1] == ref_tokens[: n_new - 1])
    print("beam s prefixem", "OK" if ok else "ROZDÍL", len(ref_tokens), len(mine))
    if SELFTEST and not ok:
        raise SystemExit("beam search s vynuceným začátkem se liší od transformers")

# --- Převod do Core ML ---
with torch.no_grad():
    ids, msk = encode_torch([10, 20, EOS])
    traced_enc = torch.jit.trace(encoder, (ids, msk))
    ck, cv = encoder(ids, msk)
    sk, sv = empty_cache()
    traced_dec = torch.jit.trace(step, (torch.full((BEAM, 1), PAD, dtype=torch.int32), torch.tensor([0], dtype=torch.int32),
                                        sk, sv, ck, cv, msk))

target = ct.target.iOS18
enc_ml = ct.convert(traced_enc, convert_to="mlprogram", minimum_deployment_target=target,
                    inputs=[ct.TensorType(name="input_ids", shape=(1, SRC_LEN), dtype=np.int32),
                            ct.TensorType(name="attention_mask", shape=(1, SRC_LEN), dtype=np.int32)],
                    outputs=[ct.TensorType(name="cross_k", dtype=np.float16),
                             ct.TensorType(name="cross_v", dtype=np.float16)])
# Cache a cross K/V jsou fp16 i na rozhraní: poloviční kopírování a žádné převody pro Neural Engine.
cache_shape = (L, BEAM, H, DEC_LEN, DH)
cross_shape = (L, H, SRC_LEN, DH)
dec_ml = ct.convert(traced_dec, convert_to="mlprogram", minimum_deployment_target=target,
                    inputs=[ct.TensorType(name="input_ids", shape=(BEAM, 1), dtype=np.int32),
                            ct.TensorType(name="position", shape=(1,), dtype=np.int32),
                            ct.TensorType(name="self_k", shape=cache_shape, dtype=np.float16),
                            ct.TensorType(name="self_v", shape=cache_shape, dtype=np.float16),
                            ct.TensorType(name="cross_k", shape=cross_shape, dtype=np.float16),
                            ct.TensorType(name="cross_v", shape=cross_shape, dtype=np.float16),
                            ct.TensorType(name="encoder_attention_mask", shape=(1, SRC_LEN), dtype=np.int32)],
                    outputs=[ct.TensorType(name="values", dtype=np.float32),
                             ct.TensorType(name="indices", dtype=np.int32),
                             ct.TensorType(name="new_k", dtype=np.float16),
                             ct.TensorType(name="new_v", dtype=np.float16)])


def compress(mlmodel):
    opt = ct.optimize.coreml
    if PRECISION == "int8":
        config = opt.OptimizationConfig(global_config=opt.OpLinearQuantizerConfig(mode="linear_symmetric"))
        return opt.linear_quantize_weights(mlmodel, config=config)
    if PRECISION == "palette6":
        # 6bitová paleta po skupinách kanálů: menší než int8, kvalitou blíž fp16.
        config = opt.OptimizationConfig(global_config=opt.OpPalettizerConfig(
            mode="kmeans", nbits=6, granularity="per_grouped_channel", group_size=16))
        return opt.palettize_weights(mlmodel, config=config)
    return mlmodel  # fp16


enc_ml = compress(enc_ml)
dec_ml = compress(dec_ml)
enc_ml.save(f"{OUT}/Encoder.mlpackage")
dec_ml.save(f"{OUT}/Decoder.mlpackage")
print("uloženo", f"{OUT}/Encoder.mlpackage", f"{OUT}/Decoder.mlpackage")

if SELFTEST:
    print("selftest hotový")
    sys.exit(0)

# --- Tokenizer: kusy zdrojového SentencePiece (normální typ) se skóre a sdílený slovník ---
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
print("targets", targets, "separate vocabs", target_vocab is not vocab)
payload = {"format": FORMAT, "pieces": pieces, "vocab": vocab, "pad": PAD, "eos": EOS, "unk": UNK,
           "srcLength": SRC_LEN, "decLength": DEC_LEN, "beam": BEAM, "topK": TOP_K, "model": NAME,
           "precision": PRECISION, "targets": targets}
if target_vocab is not vocab:
    payload["targetVocab"] = target_vocab
# Model dotrénovaný na značky rodu a oslovení (scripts/train_tagged.py): id značek pro aplikaci.
TAG_TOKENS = ["<spk_f>", "<spk_m>", "<adr_f>", "<adr_m>", "<inf>", "<frm>", "<grp>"]
tags = {t[1:-1]: vocab[t] for t in TAG_TOKENS if t in vocab}
if tags:
    payload["tags"] = tags
    print("značky", tags)
with open(f"{OUT}/tokenizer.json", "w", encoding="utf-8") as f:
    json.dump(payload, f, ensure_ascii=False)
print("pieces", len(pieces), "vocab", len(vocab))

# --- Kontrola 3: tokenizace stejným algoritmem jako ve Swiftu ---
piece_score = {p: s for p, s in pieces}
max_len = max(len(p) for p in piece_score)
unk_score = min(piece_score.values()) - 10.0


def normalize(text):
    text = unicodedata.normalize("NFKC", text)
    text = " ".join(text.split())
    return "▁" + text.replace(" ", "▁")


def encode(text, lang="cs"):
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
    code = targets.get(lang, targets.get("cs"))
    prefix = [code] if code is not None else []
    return (prefix + list(reversed(out)))[: SRC_LEN - 1] + [EOS]


def decode(ids):
    inverse = {v: k for k, v in target_vocab.items()}
    text = "".join(inverse.get(i, "") for i in ids if i not in (PAD, EOS, UNK))
    return text.replace("▁", " ").strip()


def hf_prefix(lang):
    return f"{LANG_CODES[lang]} " if lang in targets else ""


samples = ["Hello, how are you?", "I'll be back in five minutes.", "Don't move! Put the gun down.",
           "We need to talk about what happened last night.", "Santa Claus is coming to town.",
           "It's   a  beautiful day — isn't it?", "I've never seen anything like this before.",
           "Where were you on the night of December 24th?", "Thank you so much, I really appreciate it.",
           "Who's there?", "“Quoted,” she said… and left.", "Wait... what?", "I CAN'T BELIEVE IT!",
           "Mr. O'Brien paid $1,250.50 for it.", "Café, naïve, résumé — fiancée.", "Hmm. 50/50?",
           "He's 6'2\" tall – and 30-something.", "OK, OK... I'll do it!!!"]
langs = ["cs", "sk"] if "sk" in targets else ["cs"]
mismatch = 0
for lang in langs:
    for s in samples:
        ref = tok(hf_prefix(lang) + s).input_ids
        mine = encode(s, lang)
        if ref != mine:
            mismatch += 1
            print("TOKEN MISMATCH", lang, s, ref, mine)
total = len(samples) * len(langs)
print(f"tokenizace: {total - mismatch}/{total} shod")

# Torch beam (stejný algoritmus jako Swift) proti generate() na skutečných větách, včetně slovenštiny.
dialog = ["Are you coming with us tonight?", "I told you, I can't. My mother is sick.",
          "You never have time for me.", "That's not true and you know it.",
          "Sir, may I see your ticket, please?", "I'm sorry, I must have left it at home."]
for lang in langs:
    for s in dialog[:3]:
        src = encode(s, lang)
        cands = beam_search(torch_runner(src), src)
        ref = model.generate(**tok([hf_prefix(lang) + s], return_tensors="pt"), num_beams=BEAM, max_new_tokens=DEC_LEN)
        print(f"[{lang}] EN:", s)
        print("  HF beam   :", tok.decode(ref[0], skip_special_tokens=True))
        print("  torch beam:", decode(cands[0][0]))

# --- Kontrola 5: navázání na předchozí repliku ---
# Zdroj = předchozí + aktuální replika, začátek překladu je vynucený překladem předchozí repliky.
# Model pak drží číslo, rod a oslovení (Hectore, Parisi, … pojďte. → Napijte se se mnou.).
context_pairs = [("Hector, Paris, young princes, come.", "Drink with me."),
                 ("Mom, Dad, sit down, please.", "I have something to tell you."),
                 ("Excuse me, sir, is this your car?", "You can't park here."),
                 ("Mary was there, too.", "She was tired."),
                 ("I'm sorry, Your Majesty.", "Will you forgive me?"),
                 ("Boys, it's time.", "Get your weapons."),
                 ("Anna, come here.", "Are you ready?"),
                 ("The doctor said she's fine.", "She can go home tomorrow."),
                 # Krátké repliky: po vynuceném začátku se dřív zacyklily („. . . .“).
                 ("Helen, come with me.", "Oh."),
                 ("I love you.", "No."),
                 ("Paris!", "..."),
                 ("Where is he?", "Hmm."),
                 ("Will you come with me?", "Yes.")]


def with_context(run_factory, prev, cur, lang="cs"):
    prev_src = encode(prev, lang)
    prev_best = beam_search(run_factory(prev_src), prev_src, block_repeats=True)[0][0]
    src = encode(prev + " " + cur, lang)
    alone = beam_search(run_factory(encode(cur, lang)), encode(cur, lang), block_repeats=True)[0][0]
    # Krátká citoslovce bez kontextu (jako ve Swiftu).
    if len(cur.split()) < 3:
        return prev_best, alone, [(alone, 0.0)]
    # Nejvýš 3× tolik tokenů co zdroj + 8 (jako ve Swiftu), ať se nezacyklí do maximální délky.
    ctx = beam_search(run_factory(src), src, prefix=prev_best, max_steps=3 * len(encode(cur, lang)) + 8,
                      block_repeats=True)
    return prev_best, alone, ctx


for prev, cur in context_pairs:
    prev_best, alone, ctx = with_context(torch_runner, prev, cur)
    src = encode(prev + " " + cur)
    ids, msk = encode_torch(src)
    ref = model.generate(input_ids=ids.long(), attention_mask=msk.long(),
                         decoder_input_ids=torch.tensor([[PAD] + prev_best]), num_beams=BEAM, min_new_tokens=1,
                         max_new_tokens=DEC_LEN - 1 - len(prev_best), bad_words_ids=[[PAD]])
    ref_tail = [t for t in ref[0].tolist()[1 + len(prev_best):] if t not in (EOS, PAD)]
    print("EN:", prev, "|", cur)
    print("  předchozí   :", decode(prev_best))
    print("  samostatně  :", decode(alone))
    print("  s kontextem :", decode(ctx[0][0]), "| HF:", decode(ref_tail))

# --- Pokus: rod mluvčího a oslovovaného z věty-nápovědy vnucené jako kontext ---
primes = ["I am a woman.", "I am a man.", "You are a woman.", "You are a man.", "Listen to me, girl.", "Listen to me, boy."]
primed = ["I was tired.", "I'm not afraid of him.", "I came alone.", "Are you ready?", "You were right.",
          "Did you come alone?"]
print("--- Pokus s nápovědou rodu ---")
for prime in primes:
    for cur in primed:
        _, alone, ctx = with_context(torch_runner, prime, cur)
        print(f"  [{prime}] {cur} -> {decode(ctx[0][0])}   (bez: {decode(alone)})")

# Nápověda + předchozí replika najednou (jako ve Swiftu: zdroj = nápověda + předchozí + aktuální).
def with_prime(run_factory, prime, prev, cur, lang="cs"):
    def best(text, forced=()):
        src = encode(text, lang)
        return beam_search(run_factory(src), src, prefix=list(forced), block_repeats=True,
                           max_steps=3 * len(encode(text.split(". ")[-1], lang)) + 8)[0][0]
    prime_tokens = best(prime)
    prev_tokens = best(prime + " " + prev, prime_tokens)
    return decode(best(prime + " " + prev + " " + cur, prime_tokens + prev_tokens))


def with_prime_after(run_factory, prime, prev, cur, lang="cs"):
    """Pořadí předchozí replika → nápověda → aktuální věta."""
    def best(text, forced=()):
        src = encode(text, lang)
        return beam_search(run_factory(src), src, prefix=list(forced), block_repeats=True,
                           max_steps=3 * len(encode(text.split(". ")[-1], lang)) + 8)[0][0]
    prev_tokens = best(prev)
    prime_tokens = best(prev + " " + prime, prev_tokens)
    return decode(best(prev + " " + prime + " " + cur, prev_tokens + prime_tokens))


print("--- Krátké repliky samostatně ---")
for short in ["Yes.", "No.", "Oh.", "Hmm.", "OK.", "Yes!", "Thanks.", "What?"]:
    src = encode(short)
    ids, msk = encode_torch(src)
    ref = model.generate(input_ids=ids.long(), attention_mask=msk.long(), num_beams=BEAM, max_new_tokens=20)
    ours = beam_search(torch_runner(src), src, block_repeats=True)
    ours_plain = beam_search(torch_runner(src), src)
    print(f"  {short} -> HF: {tok.decode(ref[0], skip_special_tokens=True)} | my: "
          + " / ".join(f"{decode(t)} ({lp / max(len(t), 1):.2f})" for t, lp in ours[:3])
          + f" | bez blokace: {decode(ours_plain[0][0])}")

print("--- Nápověda + předchozí replika ---")
for prime, prev, cur in [("I am a woman.", "Helen, come with me.", "I'm ready."),
                         ("I am a woman.", "Where were you?", "I came alone, I swear."),
                         ("I am a man.", "Where were you?", "I came alone, I swear."),
                         ("You are a woman.", "I'm a soldier.", "Are you ready to go?"),
                         ("I am a woman. You are a man.", "Sit down.", "I was so worried about you."),
                         ("I am a man. You are a woman.", "Sit down.", "I was so worried about you."),
                         ("I am a man.", "Sit down.", "I was so worried about you."),
                         ("I am a woman.", "What happened?", "I was tired and I fell asleep."),
                         ("I am a man.", "What happened?", "I was tired and I fell asleep."),
                         ("You are a man.", "Here you are.", "Were you there alone?")]:
    print(f"  [{prime}] {prev} | {cur} -> před: {with_prime(torch_runner, prime, prev, cur)}"
          f" | za: {with_prime_after(torch_runner, prime, prev, cur)}")

# --- Pokus: skloňování jmen ---
print("--- Skloňování jmen ---")
frames = ["{} is here.", "I haven't seen {}.", "I gave the sword to {}.", "{}, wait for me!",
          "We talked about {}.", "I went there with {}.", "This is {}'s house.", "Without {} we are lost."]
# Zástupná jména pro skloňování (aplikace podle jejich tvaru pozná pád skutečného jména).
frames += ["{} was tired.", "{} came alone.", "Tell {} I'm sorry."]
for name in ["Boris", "Igor", "Oleg", "Anna", "Nina", "Dana"]:
    row = []
    for frame in frames:
        src = encode(frame.format(name))
        row.append(decode(beam_search(torch_runner(src), src, block_repeats=True)[0][0]))
    print(f"  {name}: " + " | ".join(row))

# --- Kontrola 4 (macOS): totéž přes Core ML ---
if sys.platform == "darwin":
    enc_rt = ct.models.MLModel(f"{OUT}/Encoder.mlpackage")
    dec_rt = ct.models.MLModel(f"{OUT}/Decoder.mlpackage")

    def coreml_runner(src):
        ids = np.full((1, SRC_LEN), PAD, dtype=np.int32)
        msk = np.zeros((1, SRC_LEN), dtype=np.int32)
        ids[0, : len(src)] = src
        msk[0, : len(src)] = 1
        out = enc_rt.predict({"input_ids": ids, "attention_mask": msk})
        ck, cv = out["cross_k"], out["cross_v"]

        def run(tokens, t, sk, sv):
            r = dec_rt.predict({"input_ids": tokens.reshape(-1, 1), "position": np.array([t], dtype=np.int32),
                                "self_k": sk, "self_v": sv, "cross_k": ck, "cross_v": cv,
                                "encoder_attention_mask": msk})
            return r["values"], r["indices"].astype(np.int64), r["new_k"], r["new_v"]
        return run

    CACHE_DTYPE = np.float16
    for lang in langs:
        for s in dialog + samples[:6]:
            src = encode(s, lang)
            ref = model.generate(**tok([hf_prefix(lang) + s], return_tensors="pt"), num_beams=BEAM,
                                 max_new_tokens=DEC_LEN)
            cands = beam_search(coreml_runner(src), src)
            print(f"[{lang}] EN:", s)
            print("  HF beam :", tok.decode(ref[0], skip_special_tokens=True))
            for toks, lp in cands[:3]:
                print(f"  CoreML {lp / max(len(toks), 1):.3f}: {decode(toks)}")

    print("--- Core ML s kontextem ---")
    for prev, cur in context_pairs:
        prev_best, alone, ctx = with_context(coreml_runner, prev, cur)
        print("EN:", prev, "|", cur)
        print("  samostatně  :", decode(alone))
        print("  s kontextem :", decode(ctx[0][0]))
