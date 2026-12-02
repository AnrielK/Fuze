"""Převod JaesungHuh/voice-gender-classifier (ECAPA-TDNN, MIT) do Core ML pro rozpoznání,
jestli titulek říká muž, nebo žena.

Model: vstup `audio` [1, N] (16 kHz mono, 0,5–10 s) -> `probabilities` [1, 2] (muž, žena).
Výpočet spektrogramu z původního modelu (preemfáze, STFT, mel, log, odečtení průměru) je přepsaný
na konvoluce s pevnými vahami, takže celý běží v Core ML a aplikace posílá jen vzorky zvuku.

Kontroly:
  * přepsaný spektrogram = torchaudio.MelSpectrogram z původního modelu,
  * celý model = původní forward (logity),
  * na macOS: Core ML = PyTorch na ukázkových nahrávkách z repozitáře.

VOICE_SELFTEST=1: náhodné váhy (bez stahování z Hugging Face). VOICE_REPO: cesta ke klonu
https://github.com/JaesungHuh/voice-gender-classifier (kvůli model.py).
"""
import os
import sys

import numpy as np
import torch
import torch.nn.functional as F
import torchaudio
import coremltools as ct

REPO = os.environ.get("VOICE_REPO", "voice-gender-classifier")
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


class Classifier(torch.nn.Module):
    def __init__(self, m):
        super().__init__()
        self.front = MelFront()
        self.m = m
        for module in m.modules():
            if isinstance(module, torch.nn.Sequential):
                for i, child in enumerate(module):
                    if isinstance(child, torch.nn.AdaptiveAvgPool1d):
                        module[i] = TimeMean()

    def forward(self, audio):
        m = self.m
        x = self.front(audio)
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
        x = m.relu(m.bn6(m.fc6(x)))
        return torch.softmax(m.fc7(x), dim=-1)


classifier = Classifier(model).eval()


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
        mine = classifier(audio)
        diff = (ref - mine).abs().max().item()
        print(f"{name}: spektrogram max. rozdíl {mel_diff:.2e}, pravděpodobnosti max. rozdíl {diff:.2e}, "
              f"muž {mine[0, 0]:.3f} žena {mine[0, 1]:.3f}")
        assert mel_diff < 1e-2 and diff < 1e-3, "přepsaný model se liší od původního"

with torch.no_grad():
    traced = torch.jit.trace(classifier, samples["noise"])
mlmodel = ct.convert(traced, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS18,
                     inputs=[ct.TensorType(name="audio", shape=(1, ct.RangeDim(SR // 2, SR * 10, default=SR * 3)),
                                           dtype=np.float32)],
                     outputs=[ct.TensorType(name="probabilities", dtype=np.float32)])
if PRECISION == "int8":
    opt = ct.optimize.coreml
    mlmodel = opt.linear_quantize_weights(mlmodel, config=opt.OptimizationConfig(
        global_config=opt.OpLinearQuantizerConfig(mode="linear_symmetric")))
mlmodel.short_description = "JaesungHuh/voice-gender-classifier (MIT): pravděpodobnost muž, žena"
mlmodel.save(f"{OUT}/VoiceGender.mlpackage")
print("uloženo", f"{OUT}/VoiceGender.mlpackage")

if sys.platform == "darwin":
    rt = ct.models.MLModel(f"{OUT}/VoiceGender.mlpackage")
    for name, audio in samples.items():
        for seconds in [1.0, 3.0]:
            clip = audio[:, : int(SR * seconds)]
            if clip.shape[1] < SR // 2:
                continue
            out = rt.predict({"audio": clip.numpy()})["probabilities"]
            with torch.no_grad():
                ref = classifier(clip).numpy()
            print(f"Core ML {name} {seconds:.0f} s: muž {out[0, 0]:.3f} žena {out[0, 1]:.3f} "
                  f"(PyTorch {ref[0, 0]:.3f} / {ref[0, 1]:.3f})")
