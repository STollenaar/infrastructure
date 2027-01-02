"""Dialect identification with the Voxlect classifiers (https://arxiv.org/abs/2508.01691):
one small model per language, a fine-tuned Whisper-small encoder with a classifier on
top. Each only knows the handful of varieties in LABELS.

The published code needs PyTorch and transformers (over 1 GB to install, on every start
of this pod). All the model does is run an encoder once over 15 s of audio, so that is
written out here in numpy; it gives the same probabilities as the original and takes ~4 s
per clip on four CPU threads.

Why not one of the chat models: Gemma 4 E4B takes audio, but called Scottish, Welsh and
Irish speakers "Standard English" or "General American", mostly with high confidence.
On 26 labelled clips of one speaker each (16 English, 10 Arabic) these models had the
right variety first 15 times; the large-v3 versions were not clearly better and take
four times as long.

The weights are licensed for non-commercial use, and not for surveillance or clinical
use (most are OpenRAIL; see the model cards).
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import struct
import urllib.request

import numpy as np

RATE = 16000
WINDOW = 15 * RATE  # what the models were trained on
MIN_SAMPLES = 3 * RATE

# Language code -> repo suffix, revision, sha256 of the weights, labels in output order.
# The labels are the models' own, spelled out where the original is cryptic.
MODELS = {
    "en": ("english", "86fef94538084e67319b85c997e8a1f167df7a93",
           "d3d72b4c9aed0e077a6598fece0102a1ef635ec61191ee175c739ffaaba28731", [
        "East Asian accent", "English (England)", "Germanic accent", "Irish", "North American",
        "Northern Irish", "Australian / New Zealand", "Other", "Romance-language accent", "Scottish",
        "Semitic-language accent", "Slavic accent", "South African", "Southeast Asian accent", "South Asian",
        "Welsh"]),
    "ar": ("arabic", "03399e001470ceec9fc8817e4183032ce4cbe65b",
           "468c6b150888899d81b8c526d7805bb05cddd94a64ccef93c850af7be6e1722e", [
        "Egyptian", "Levantine", "Maghrebi", "Modern Standard Arabic", "Peninsular (Gulf)"]),
    "es": ("spanish", "ddad92979145901c025edc5bd1d57edd1f94af19",
           "17c94b1adb1489291a8e5ed08c570ec2d28ba776f9dbc07b45c32d7ef2f052d2", [
        "Andean-Pacific", "Caribbean and Central American", "Chilean", "Mexican", "Peninsular (Spain)",
        "Rioplatense"]),
    "fr": ("french", "3d6b3025944a50d5ca82828a9c6430c9796e2e59",
           "e0991ad09ee8675abca8a2bd796bfc75d5e55d478739f1fe6830fb18160e9db3", [
        "African", "France", "Canadian", "Swiss / Belgian / German"]),
    "de": ("german", "6a69974983a295287cc6dde0f93bcf77bdecba27",
           "b7c1be67fe19a88d7764f1911891681f0b5dc6eaba712af18b25d4cb071016a6", [
        "Austrian", "Germany (outside North Rhine-Westphalia)", "Germany (North Rhine-Westphalia)", "Other",
        "Swiss"]),
    "zh": ("mandarin-cantonese", "147a34aa773b5ef849d46a22a8292e40586d3eb2",
           "8a2e7a7550f48bc273eec6a42261503482ecbfc445f5581ec296e7acadb94626", [
        "Jiang-Huai Mandarin", "Jiao-Liao Mandarin", "Ji-Lu Mandarin", "Lan-Yin Mandarin", "Standard Mandarin",
        "Southwestern Mandarin", "Zhongyuan Mandarin", "Cantonese"]),
    "th": ("thai", "3cbacfb4d71b3b15f213dbba563774a4f8d53871",
           "ec5e7923a15af884eafa791001a9fa3b717c8599c3c7824e2bebacb4b56b6958", [
        "Khummuang (Northern)", "Korat", "Pattani", "Central Thai"]),
    "bo": ("tibetan", "29305cd17f21fa2f55d3868ed3b3fc670d0c93a3",
           "b5999f17970a9e8e781094e3827ae8c2653bf877cd62d64e4f4930873c70da6b", [
        "Amdo", "Kham", "Ü-Tsang"]),
}
MODELS["yue"] = MODELS["zh"]


def fetch(language: str, folder: str) -> str:
    """Download the weights once; the revision and checksum are pinned."""
    name, revision, digest, _ = MODELS[language]
    path = os.path.join(folder, f"{name}-{revision[:8]}.safetensors")
    if not os.path.exists(path):
        os.makedirs(folder, exist_ok=True)
        url = f"https://huggingface.co/tiantiaf/voxlect-{name}-dialect-whisper-small/resolve/{revision}/model.safetensors"
        with urllib.request.urlopen(url, timeout=120) as resp, open(path + ".part", "wb") as fh:
            shutil.copyfileobj(resp, fh, 1024 * 1024)
        with open(path + ".part", "rb") as fh:
            actual = hashlib.file_digest(fh, "sha256").hexdigest()
        if actual != digest:
            os.remove(path + ".part")
            raise RuntimeError(f"{name}: downloaded weights do not match their checksum")
        os.replace(path + ".part", path)
    return path


def load(path: str) -> dict[str, np.ndarray]:
    with open(path, "rb") as fh:
        size = struct.unpack("<Q", fh.read(8))[0]
        header = json.loads(fh.read(size))
        data = fh.read()
    header.pop("__metadata__", None)
    weights = {}
    for key, info in header.items():
        if info["dtype"] != "F32":
            raise ValueError(f"{key}: unexpected type {info['dtype']}")
        start, end = info["data_offsets"]
        weights[key] = np.frombuffer(data, np.float32, (end - start) // 4, start).reshape(info["shape"])
    return weights


def mel_filters(count: int) -> np.ndarray:
    """Triangular filters on the Slaney mel scale, as Whisper uses."""
    def to_hz(mel):
        return np.where(mel < 15, mel * 200 / 3, 1000 * np.exp(np.log(6.4) / 27 * (mel - 15)))

    top = 15 + np.log(RATE / 2 / 1000) * 27 / np.log(6.4)
    edges = to_hz(np.linspace(0, top, count + 2))
    freqs = np.linspace(0, RATE / 2, 201)
    slopes = edges[:, None] - freqs[None]
    widths = np.diff(edges)
    lower, upper = -slopes[:-2] / widths[:-1, None], slopes[2:] / widths[1:, None]
    return np.maximum(0, np.minimum(lower, upper)) * (2 / (edges[2:] - edges[:-2]))[:, None]


def log_mel(samples: np.ndarray, bands: int) -> np.ndarray:
    """Whisper's input features for one window: bands x 1500."""
    padded = np.zeros(WINDOW)
    padded[:len(samples)] = samples
    padded = np.pad(padded, 200, mode="reflect")
    frames = np.lib.stride_tricks.sliding_window_view(padded, 400)[::160][:-1]
    window = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(400) / 400)
    power = np.abs(np.fft.rfft(frames * window, axis=1)) ** 2
    mel = np.log10(np.maximum(mel_filters(bands) @ power.T, 1e-10))
    return ((np.maximum(mel, mel.max() - 8) + 4) / 4).astype(np.float32)


def gelu(x: np.ndarray) -> np.ndarray:
    """Exact GELU. numpy has no erf; this approximation is good to 1.5e-7."""
    z = np.abs(x) / np.float32(np.sqrt(2))
    t = 1 / (1 + np.float32(0.3275911) * z)
    poly = t * (0.254829592 + t * (-0.284496736 + t * (1.421413741 + t * (-1.453152027 + t * 1.061405429))))
    return (x * 0.5 * (1 + np.sign(x) * (1 - poly * np.exp(-z * z)))).astype(np.float32)


def softmax(x: np.ndarray) -> np.ndarray:
    e = np.exp(x - x.max(-1, keepdims=True))
    return e / e.sum(-1, keepdims=True)


class Classifier:
    def __init__(self, path: str):
        self.w = load(path)
        self.bands = self.w["backbone_model.encoder.conv1.weight"].shape[1]
        self.layers = 1 + max(int(k.split(".")[3]) for k in self.w if k.startswith("backbone_model.encoder.layers."))

    def linear(self, name: str, x: np.ndarray) -> np.ndarray:
        weight = self.w[name + ".weight"]
        if name + ".lora_A" in self.w:  # low-rank adapter; its scale is 1 / rank
            a, b = self.w[name + ".lora_A"], self.w[name + ".lora_B"]
            weight = weight + b @ a / a.shape[0]
        x = x @ weight.T
        bias = self.w.get(name + ".bias")
        return x if bias is None else x + bias

    def norm(self, name: str, x: np.ndarray) -> np.ndarray:
        x = x - x.mean(-1, keepdims=True)
        x = x / np.sqrt((x * x).mean(-1, keepdims=True) + 1e-5)
        return x * self.w[name + ".weight"] + self.w[name + ".bias"]

    def conv(self, name: str, x: np.ndarray, stride: int) -> np.ndarray:
        """Width-3 convolution over time; x is frames x channels."""
        weight = self.w[name + ".weight"]
        x = np.pad(x, ((1, 1), (0, 0)))
        return sum(x[k:len(x) - 2 + k][::stride] @ weight[:, :, k].T for k in range(3)) + self.w[name + ".bias"]

    def attention(self, name: str, x: np.ndarray) -> np.ndarray:
        frames, width = x.shape
        heads = width // 64
        q, k, v = (self.linear(f"{name}.{p}_proj", x).reshape(frames, heads, 64).transpose(1, 0, 2) for p in "qkv")
        out = softmax(q @ k.transpose(0, 2, 1) / np.float32(8)) @ v
        return self.linear(f"{name}.out_proj", out.transpose(1, 0, 2).reshape(frames, width))

    def logits(self, samples: np.ndarray) -> np.ndarray:
        enc = "backbone_model.encoder"
        x = gelu(self.conv(f"{enc}.conv1", log_mel(samples, self.bands).T, 1))
        x = gelu(self.conv(f"{enc}.conv2", x, 2)) + self.w[f"{enc}.embed_positions.weight"]
        for i in range(self.layers):
            layer = f"{enc}.layers.{i}"
            x = x + self.attention(f"{layer}.self_attn", self.norm(f"{layer}.self_attn_layer_norm", x))
            h = self.norm(f"{layer}.final_layer_norm", x)
            x = x + self.linear(f"{layer}.fc2", gelu(self.linear(f"{layer}.fc1", h)))
        x = self.norm(f"{enc}.layer_norm", x)
        for i in (0, 3, 6):
            x = x @ self.w[f"model_seq.{i}.weight"][:, :, 0].T + self.w[f"model_seq.{i}.bias"]
            if i < 6:
                x = np.maximum(x, 0)
        x = x[:(len(samples) // 160 - 1) // 2 + 1].mean(0)  # not over the padding
        x = np.maximum(self.linear("out_layer.0", x), 0)
        return self.linear("out_layer.2", x)


def identify(language: str, clips: list[np.ndarray], folder: str) -> list[tuple[str, float]]:
    """Varieties of `language` with their probability, averaged over the clips (16 kHz
    mono floats, 3 to 15 s each), most likely first."""
    model = Classifier(fetch(language, folder))
    scores = np.mean([softmax(model.logits(c[:WINDOW])) for c in clips], axis=0)
    return sorted(zip(MODELS[language][3], scores.tolist()), key=lambda kv: -kv[1])
