"""Prepare a fixed audio/text/noise fixture and its trained PyTorch reference."""

import argparse
import importlib.util
import json
import math
from pathlib import Path

import numpy as np
import torch
from scipy.io import wavfile
from transformers import T5EncoderModel, T5TokenizerFast


def load_tool(filename):
    path = Path(__file__).with_name(filename)
    spec = importlib.util.spec_from_file_location(filename.replace("-", "_"), path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--source", required=True, type=Path)
parser.add_argument("--codec-source", required=True, type=Path)
parser.add_argument("--checkpoint", required=True, type=Path)
parser.add_argument("--text-model", required=True, type=Path)
parser.add_argument("--speech", required=True, type=Path)
parser.add_argument("--output", required=True, type=Path)
args = parser.parse_args()
args.output.mkdir(parents=True, exist_ok=True)
torch.set_num_threads(2)
torch.manual_seed(491)
device = "mps"
config = json.loads((args.checkpoint / "config.json").read_text())
weights = torch.load(args.checkpoint / "checkpoint.pt", map_location="cpu", weights_only=True, mmap=True)
step = load_tool("walavideo-convert-step.py").make_step(args.source, config)
keys = set(step.state_dict())
step.load_state_dict({key: value for key, value in weights.items() if key in keys}, strict=True)
step.to(device)
codec_tool = load_tool("walavideo-convert-components.py")
codecs = {}
for component in ("encoder", "decoder"):
    model = codec_tool.codec_modules(args.codec_source, config["audio_codec"], component)
    keys = set(model.state_dict())
    model.load_state_dict({key.removeprefix("audio_codec."): value for key, value in weights.items()
                          if key.startswith("audio_codec.") and key.removeprefix("audio_codec.") in keys}, strict=True)
    for layer in model.modules():
        if hasattr(layer, "weight_g"):
            torch.nn.utils.remove_weight_norm(layer)
    codecs[component] = model.to(device)
del weights
text_model = T5EncoderModel.from_pretrained(args.text_model, local_files_only=True).eval().to(device)
tokenizer = T5TokenizerFast.from_pretrained(args.text_model, local_files_only=True)
sample_rate, speech = wavfile.read(args.speech)
if sample_rate != 48000 or speech.dtype != np.float32 or speech.ndim != 1:
    raise ValueError("The fixture speech must be 48 kHz mono float32 WAV")
samples = 480000
audio = np.zeros(samples, dtype=np.float32)
audio[:min(samples, len(speech))] = speech[:samples]
time = np.arange(samples) / sample_rate
# A reproducible synthetic harmonic background; not a demonstration of piano
# recognition or an input obtained from someone else's music recording.
background = np.zeros(samples, dtype=np.float64)
for frequency in (261.6256, 329.6276, 391.9954):
    envelope = np.exp(-np.mod(time, 0.5) * 6)
    background += 0.025 * envelope * np.sin(2 * math.pi * frequency * time)
audio += background.astype(np.float32)
description = "speech"
tokens = tokenizer(description, max_length=32, padding="max_length", truncation=True, return_tensors="pt")
token_ids = tokens["input_ids"].to(device)
text_mask = tokens["attention_mask"].to(device)
wave = torch.from_numpy(audio).reshape(1, 1, -1).to(device)


def save(name, tensor):
    data = tensor.detach().cpu().numpy()
    filename = "walavideo-" + name + (".i32" if data.dtype.kind in "iu" else ".f32")
    data = data.astype("<i4" if data.dtype.kind in "iu" else "<f4")
    data.tofile(args.output / filename)
    return {"file": filename, "shape": list(data.shape)}


with torch.inference_mode():
    encoded = codecs["encoder"](wave)
    text = text_model(input_ids=token_ids, attention_mask=text_mask, return_dict=False)[0]
    audio_features = torch.cat((encoded.transpose(1, 2), encoded.transpose(1, 2)), dim=2)
    torch.manual_seed(725)
    noise = torch.randn(audio_features.shape).to(device)
    message = torch.randint(0, 2, (2, 16), dtype=torch.float32).to(device)
    state = noise.clone()
    mask = torch.ones(1, encoded.shape[-1], device=device)
    for index in range(16):
        now = torch.tensor([index / 16], device=device)
        first = step(state, audio_features, text, now, text_mask, mask)
        middle = state + first * (1 / 32)
        second = step(middle, audio_features, text, now + (1 / 32), text_mask, mask)
        state = state + second * (1 / 16)
    latent = state.transpose(1, 2).reshape(2, 128, encoded.shape[-1])
    result = codecs["decoder"](latent, message)
    record = {"sampleRate": sample_rate, "sampleCount": samples, "description": description,
              "input": save("input", wave), "tokenIDs": save("token-ids", token_ids),
              "textMask": save("text-mask", text_mask), "noise": save("noise", noise),
              "message": save("message", message), "encodedReference": save("encoded-reference", encoded),
              "textReference": save("text-reference", text), "latentReference": save("latent-reference", latent),
              "waveReference": save("wave-reference", result)}
    wavfile.write(args.output / "walavideo-input.wav", sample_rate, audio)
    for index, name in enumerate(("target-reference", "residual-reference")):
        wavfile.write(args.output / ("walavideo-" + name + ".wav"), sample_rate,
                      result[index, 0].cpu().numpy())
(args.output / "walavideo-pipeline-fixture.json").write_text(json.dumps(record, indent=2) + "\n")
print(json.dumps(record), flush=True)
