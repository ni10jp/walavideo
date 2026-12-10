"""Convert the pretrained TIGER-DnR spectral branches to Core AI."""
import argparse
import json
from pathlib import Path
import sys
from types import ModuleType

import coreai_torch
from coreai_opt.casting import cast_fp32_to_fp16
import torch
from safetensors.torch import load_file
from torch import nn

SAMPLE_RATE = 44100
WINDOW_SECONDS = 6
WINDOW = 2048
HOP = 512

class StemSpectrum(nn.Module):
    """Expose the official model's complex output spectrum as real tensors."""
    def __init__(self, stem, index):
        super().__init__()
        self.stem = stem
        self.index = index

    def forward(self, spectrum):
        features = []
        start = 0
        for width, block in zip(self.stem.band_width, self.stem.BN):
            band = spectrum[:, :, start:start + width]
            features.append(block(band.reshape(1, 2 * width, -1)))
            start += width
        separated = self.stem.separator(torch.stack(features, dim=1))
        output = []
        start = 0
        for index, (width, block) in enumerate(zip(self.stem.band_width, self.stem.mask)):
            params = block(separated[:, index]).reshape(1, 2, 2, self.stem.num_output, width, -1)
            masks = params[:, 0] * params[:, 1].sigmoid()
            real = masks[:, 0, self.index] - (masks[:, 0].sum(1) - 1) / self.stem.num_output
            imag = masks[:, 1, self.index] - masks[:, 1].sum(1) / self.stem.num_output
            xr, xi = spectrum[:, 0, start:start + width], spectrum[:, 1, start:start + width]
            output.append(torch.stack((xr * real - xi * imag, xr * imag + xi * real), dim=1))
            start += width
        return torch.cat(output, dim=2)

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("weights", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    torch.set_num_threads(4)
    for name, path in [
        ("look2hear", args.source / "look2hear"),
        ("look2hear.models", args.source / "look2hear/models"),
        ("look2hear.layers", args.source / "look2hear/layers"),
    ]:
        # Load only the inference modules, without training-only dependencies.
        package = ModuleType(name)
        package.__path__ = [str(path)]
        sys.modules[name] = package
    from look2hear.models.tiger_dnr import TIGERDNR
    from look2hear.layers.normalizations import LayerNormalization4D

    def normalize(self, x):
        centered = x - x.mean(dim=self.dim, keepdim=True)
        std = (centered.square().mean(dim=self.dim, keepdim=True) + self.eps).sqrt()
        return (centered / std) * self.gamma + self.beta

    LayerNormalization4D.forward = normalize

    model = TIGERDNR(**json.loads((args.weights / "config.json").read_text()))
    model.load_state_dict(load_file(args.weights / "model.safetensors"))
    model.eval().requires_grad_(False)
    args.destination.mkdir(parents=True, exist_ok=True)
    samples = SAMPLE_RATE * WINDOW_SECONDS
    frames = samples // HOP + 1
    example = torch.zeros(1, 2, WINDOW // 2 + 1, frames)
    targets = {"music": (model.music, 0), "effects": (model.effect, 1), "speech": (model.dialog, 2)}
    for key, (branch, index) in targets.items():
        adapter = StemSpectrum(branch, index).eval()
        print("Exporting", key, frames, flush=True)
        with torch.no_grad():
            program = torch.export.export(adapter, (example,))
            program = program.run_decompositions(coreai_torch.get_decomp_table())
            program = cast_fp32_to_fp16(program)
            coreai_torch.TorchConverter().add_exported_program(
                program, input_names=["spectrum"], output_names=["estimate"]
            ).to_coreai().save_asset(args.destination / f"{key}.aimodel")
        print("Saved", key, flush=True)

if __name__ == "__main__":
    main()
