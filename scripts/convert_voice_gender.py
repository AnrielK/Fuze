"""Převod modelů hlasu do Core ML: JaesungHuh/voice-gender-classifier (ECAPA-TDNN, MIT) pro rozpoznání,
jestli titulek říká muž, nebo žena, a TaoRuijie/ECAPA-TDNN (MIT, předtrénovaný na VoxCeleb2) pro otisk
hlasu, podle kterého se pozná, jestli dvě repliky říká stejný člověk (i dva muži v rozhovoru).

Model: vstup `audio` [1, N] (16 kHz mono, 0,5–10 s) -> `probabilities` [1, 2] (muž, žena)
a `embedding` [1, 192] (otisk hlasu s jednotkovou délkou; podobnost = skalární součin).
Oba modely mají stejný výpočet spektrogramu, takže ho sdílejí.
Výpočet spektrogramu z původního modelu (preemfáze, STFT, mel, log, odečtení průměru) je přepsaný
na konvoluce s pevnými vahami, takže celý běží v Core ML a aplikace posílá jen vzorky zvuku.

Kontroly:
  * přepsaný spektrogram = torchaudio.MelSpectrogram z původního modelu,
  * celý model = původní forward (logity),
  * na macOS: Core ML = PyTorch na ukázkových nahrávkách z repozitáře.

VOICE_SELFTEST=1: náhodné váhy (bez stahování z Hugging Face). VOICE_REPO: cesta ke klonu
https://github.com/JaesungHuh/voice-gender-classifier (kvůli model.py). SPEAKER_REPO: cesta ke klonu
https://github.com/TaoRuijie/ECAPA-TDNN (exps/pretrain.model; jen váhy, načtené s weights_only).
"""
import os
import sys

import numpy as np
import torch
import torch.nn.functional as F
import torchaudio
import coremltools as ct

REPO = os.environ.get("VOICE_REPO", "voice-gender-classifier")
SPEAKER_REPO = os.environ.get("SPEAKER_REPO", "ECAPA-TDNN")
OUT = os.environ.get("VOICE_OUT", "out-voice")
SELFTEST = os.environ.get("VOICE_SELFTEST") == "1"
PRECISION = os.environ.get("VOICE_PRECISION", "fp16")  # fp16 | int8
sys.path.insert(0, REPO)
from model import ECAPA_gender  # noqa: E402

os.makedirs(OUT, exist_ok=True)
SR = 16000
N_FFT, WIN, HOP, N_MELS = 512, 400, 160, 80

if SELFTEST:
    torch.manual_seed(0)
    model = ECAPA_gender().eval()
else:
    model = ECAPA_gender.from_pretrained("JaesungHuh/voice-gender-classifier").eval()

# Otisk hlasu: TaoRuijie/ECAPA-TDNN má stejnou architekturu jako ECAPA_gender (jen bez fc7, výstupem
# je fc6 + bn6 = 192 čísel), takže se jeho váhy načtou do ECAPA_gender; kód z jeho repozitáře se nespouští.
speaker_model = ECAPA_gender()
if not SELFTEST:
    state = torch.load(os.path.join(SPEAKER_REPO, "exps", "pretrain.model"), map_location="cpu", weights_only=True)
    prefix = "speaker_encoder."
    weights = {k[len(prefix):]: v for k, v in state.items()
               if k.startswith(prefix) and not k[len(prefix):].startswith(("torchfbank", "specaug"))}
    missing, unexpected = speaker_model.load_state_dict(weights, strict=False)
    assert not unexpected and all(k.startswith("fc7") for k in missing), (missing, unexpected)
speaker_model.eval()


class MelFront(torch.nn.Module):
    """Preemfáze + STFT (konvoluce s DFT jádry) + mel + log − průměr, jako ECAPA_gender.logtorchfbank."""

    def __init__(self):
        super().__init__()
        window = torch.hamming_window(WIN, periodic=True)
        # torch.stft doplní okno nulami na n_fft doprostřed.
        left = (N_FFT - WIN) // 2
        padded = torch.zeros(N_FFT)
        padded[left:left + WIN] = window
        n = torch.arange(N_FFT, dtype=torch.float64)
        k = torch.arange(N_FFT // 2 + 1, dtype=torch.float64).unsqueeze(1)
        angle = 2 * np.pi * k * n / N_FFT
        real = (torch.cos(angle) * padded).float()
        imag = (-torch.sin(angle) * padded).float()
        self.register_buffer("dft", torch.cat([real, imag]).unsqueeze(1))  # [514, 1, 512]
        fb = torchaudio.functional.melscale_fbanks(N_FFT // 2 + 1, 20.0, 7600.0, N_MELS, SR, None, "htk")
        self.register_buffer("mel", fb.T.contiguous())  # [80, 257]
        self.register_buffer("preemphasis", torch.tensor([[[-0.97, 1.0]]]))

    def forward(self, audio):  # [1, N]
        x = F.pad(audio.unsqueeze(1), (1, 0), mode="reflect")
        x = F.conv1d(x, self.preemphasis)  # [1, 1, N]
        x = F.pad(x, (N_FFT // 2, N_FFT // 2), mode="reflect")
        spec = F.conv1d(x, self.dft, stride=HOP)  # [1, 514, T]
        bins = N_FFT // 2 + 1
        power = spec[:, :bins] ** 2 + spec[:, bins:] ** 2
        mel = torch.matmul(self.mel, power) + 1e-6  # [1, 80, T]
        mel = mel.log()
        return mel - mel.mean(dim=-1, keepdim=True)


class TimeMean(torch.nn.Module):
    """AdaptiveAvgPool1d(1) jako průměr přes čas; Core ML neumí adaptivní pooling s proměnnou délkou."""

    def forward(self, x):
        return x.mean(dim=2, keepdim=True)


def replace_pooling(m):
    for module in m.modules():
        if isinstance(module, torch.nn.Sequential):
            for i, child in enumerate(module):
                if isinstance(child, torch.nn.AdaptiveAvgPool1d):
                    module[i] = TimeMean()


def trunk(m, x):
    """ECAPA-TDNN od spektrogramu po fc6 + bn6 (společné oběma modelům)."""
    x = m.bn1(m.relu(m.conv1(x)))
    x1 = m.layer1(x)
    x2 = m.layer2(x + x1)
    x3 = m.layer3(x + x1 + x2)
    x = m.relu(m.layer4(torch.cat((x1, x2, x3), dim=1)))
    t = x.size()[-1]
    global_x = torch.cat((x, torch.mean(x, dim=2, keepdim=True).repeat(1, 1, t),
                          torch.sqrt(torch.var(x, dim=2, keepdim=True).clamp(min=1e-4)).repeat(1, 1, t)), dim=1)
    w = m.attention(global_x)
    mu = torch.sum(x * w, dim=2)
    sg = torch.sqrt((torch.sum((x ** 2) * w, dim=2) - mu ** 2).clamp(min=1e-4))
    x = m.bn5(torch.cat((mu, sg), 1))
    return m.bn6(m.fc6(x))


class Classifier(torch.nn.Module):
    def __init__(self, m, s):
        super().__init__()
        self.front = MelFront()
        self.m = m
        self.s = s
        replace_pooling(m)
        replace_pooling(s)

    def forward(self, audio):
        x = self.front(audio)
        probabilities = torch.softmax(self.m.fc7(self.m.relu(trunk(self.m, x))), dim=-1)
        embedding = F.normalize(trunk(self.s, x), dim=1)
        return probabilities, embedding


classifier = Classifier(model, speaker_model).eval()


def load(path):
    import soundfile
    audio, sr = soundfile.read(path, dtype="float32", always_2d=True)
    audio = torch.from_numpy(audio.mean(axis=1)).unsqueeze(0)
    if sr != SR:
        audio = torchaudio.functional.resample(audio, sr, SR)
    return audio


samples = {"noise": torch.randn(1, SR * 3) * 0.1}
for name in ["00001.wav", "00002.wav"]:
    path = os.path.join(REPO, "data", name)
    if os.path.exists(path):
        samples[name] = load(path)

with torch.no_grad():
    for name, audio in samples.items():
        ref_mel = model.logtorchfbank(audio)
        mine_mel = classifier.front(audio)
        mel_diff = (ref_mel - mine_mel).abs().max().item()
        ref = torch.softmax(model(audio), dim=-1)
        mine, embedding = classifier(audio)
        diff = (ref - mine).abs().max().item()
        captured = {}
        hook = speaker_model.bn6.register_forward_hook(lambda _m, _i, out: captured.update(out=out))
        speaker_model(audio)
        hook.remove()
        ref_embedding = F.normalize(captured["out"], dim=1)
        embedding_diff = (ref_embedding - embedding).abs().max().item()
        print(f"{name}: spektrogram max. rozdíl {mel_diff:.2e}, pravděpodobnosti max. rozdíl {diff:.2e}, "
              f"otisk max. rozdíl {embedding_diff:.2e}, muž {mine[0, 0]:.3f} žena {mine[0, 1]:.3f}")
        assert mel_diff < 1e-2 and diff < 1e-3 and embedding_diff < 1e-3, "přepsaný model se liší od původního"

    # Otisk hlasu: dvě části téže nahrávky si mají být podobné víc než nahrávky dvou lidí.
    clips = {n: a for n, a in samples.items() if n != "noise" and a.shape[1] >= SR * 4}
    if len(clips) == 2 and not SELFTEST:
        (n1, a1), (n2, a2) = clips.items()
        half = lambda a, i: a[:, i * (a.shape[1] // 2):(i + 1) * (a.shape[1] // 2)]
        e = {k: classifier(v)[1] for k, v in {"a0": half(a1, 0), "a1": half(a1, 1), "b0": half(a2, 0),
                                               "b1": half(a2, 1)}.items()}
        same = min((e["a0"] * e["a1"]).sum().item(), (e["b0"] * e["b1"]).sum().item())
        other = max((e[x] * e[y]).sum().item() for x in ["a0", "a1"] for y in ["b0", "b1"])
        print(f"otisk: stejný člověk {same:.2f}, různí lidé {other:.2f}")
        assert same > other, "otisk hlasu nerozliší dva lidi"

with torch.no_grad():
    traced = torch.jit.trace(classifier, samples["noise"])
mlmodel = ct.convert(traced, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS18,
                     inputs=[ct.TensorType(name="audio", shape=(1, ct.RangeDim(SR // 2, SR * 10, default=SR * 3)),
                                           dtype=np.float32)],
                     outputs=[ct.TensorType(name="probabilities", dtype=np.float32),
                              ct.TensorType(name="embedding", dtype=np.float32)])
if PRECISION == "int8":
    opt = ct.optimize.coreml
    mlmodel = opt.linear_quantize_weights(mlmodel, config=opt.OptimizationConfig(
        global_config=opt.OpLinearQuantizerConfig(mode="linear_symmetric")))
mlmodel.short_description = ("JaesungHuh/voice-gender-classifier (MIT): pravděpodobnost muž, žena; "
                             "TaoRuijie/ECAPA-TDNN (MIT): otisk hlasu")
mlmodel.save(f"{OUT}/VoiceGender.mlpackage")
print("uloženo", f"{OUT}/VoiceGender.mlpackage")

if sys.platform == "darwin":
    rt = ct.models.MLModel(f"{OUT}/VoiceGender.mlpackage")
    for name, audio in samples.items():
        for seconds in [1.0, 3.0]:
            clip = audio[:, : int(SR * seconds)]
            if clip.shape[1] < SR // 2:
                continue
            result = rt.predict({"audio": clip.numpy()})
            out, emb = result["probabilities"], result["embedding"]
            with torch.no_grad():
                ref, ref_emb = (t.numpy() for t in classifier(clip))
            print(f"Core ML {name} {seconds:.0f} s: muž {out[0, 0]:.3f} žena {out[0, 1]:.3f} "
                  f"(PyTorch {ref[0, 0]:.3f} / {ref[0, 1]:.3f}), otisk shoda {float((emb * ref_emb).sum()):.3f}")
