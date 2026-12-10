"""Export the AudioSep text encoder and spectral mask for the Swift runtime."""
import argparse
import shutil
import sys
from pathlib import Path
from types import ModuleType

import coreai_torch
import torch
from torch import nn
from torch.nn import functional as F
from transformers import RobertaConfig, RobertaModel


def load_weights(module, checkpoint, prefix, excluded=()):
    state = {
        name.removeprefix(prefix): tensor
        for name, tensor in checkpoint.items()
        if name.startswith(prefix) and not name.removeprefix(prefix).startswith(excluded)
    }
    module.load_state_dict(state, strict=True, assign=True)


class TextEncoder(nn.Module):
    def __init__(self, checkpoint):
        super().__init__()
        config = RobertaConfig(vocab_size=50265, max_position_embeddings=514, type_vocab_size=1)
        config._attn_implementation = "eager"
        self.roberta = RobertaModel(config)
        self.projection = nn.Sequential(nn.Linear(768, 512), nn.ReLU(), nn.Linear(512, 512))
        load_weights(self.roberta, checkpoint, "query_encoder.model.text_branch.", ("embeddings.position_ids",))
        load_weights(self.projection, checkpoint, "query_encoder.model.text_projection.")

    def forward(self, token_ids, mask):
        pooled = self.roberta(input_ids=token_ids, attention_mask=mask, return_dict=False)[1]
        return F.normalize(self.projection(pooled), dim=-1)


def spectral_mask(source, checkpoint):
    # The checkpoint's STFT runs in Swift. These placeholders only permit
    # constructing the upstream module before replacing its PCM boundaries.
    class ExternalSTFT(nn.Module):
        def __init__(self, **kwargs):
            super().__init__()

        def forward(self, *args):
            raise RuntimeError("STFT must run outside the exported graph")

    torchlibrosa = ModuleType("torchlibrosa")
    stft = ModuleType("torchlibrosa.stft")
    stft.STFT = stft.ISTFT = ExternalSTFT
    stft.magphase = None
    sys.modules.update({"torchlibrosa": torchlibrosa, "torchlibrosa.stft": stft})
    sys.path.insert(0, str(source))
    from models.resunet import ResUNet30, ResUNet30_Base

    class SpectralInput(ResUNet30_Base):
        def wav_to_spectrogram_phase(self, magnitude):
            return magnitude, None, None

        def feature_maps_to_wav(self, input_tensor, **kwargs):
            return input_tensor

    class Mask(nn.Module):
        def __init__(self):
            super().__init__()
            self.separator = ResUNet30(input_channels=1, output_channels=1, condition_size=512)
            self.separator.base.__class__ = SpectralInput
            load_weights(self.separator, checkpoint, "ss_model.", ("base.stft.", "base.istft."))

        def forward(self, magnitude, condition):
            return self.separator({"mixture": magnitude, "condition": condition})["waveform"]

    return Mask()


def export(model, inputs, input_names, output, destination):
    with torch.no_grad():
        program = torch.export.export(model.eval().requires_grad_(False), inputs)
        program = program.run_decompositions(coreai_torch.get_decomp_table())
        asset = coreai_torch.TorchConverter().add_exported_program(
            program, input_names=input_names, output_names=[output]
        ).to_coreai()
        asset.save_asset(destination)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="AudioSep source checkout")
    parser.add_argument("checkpoint", type=Path)
    parser.add_argument("tokenizer", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()

    checkpoint = torch.load(args.checkpoint, mmap=True, map_location="cpu", weights_only=True)
    args.destination.mkdir(parents=True)
    ids = torch.ones((1, 512), dtype=torch.int32)
    ids[0, :4] = torch.tensor([0, 31375, 1536, 2], dtype=torch.int32)
    attention = (ids != 1).float()
    export(TextEncoder(checkpoint), (ids, attention), ["token_ids", "mask"],
           "condition", args.destination / "text.aimodel")
    magnitude = torch.ones((1, 1, 501, 1025), dtype=torch.float32)
    condition = torch.ones((1, 512), dtype=torch.float32)
    export(spectral_mask(args.source, checkpoint), (magnitude, condition),
           ["magnitude", "condition"], "mask", args.destination / "mask.aimodel")
    shutil.copyfile(args.tokenizer, args.destination / "tokenizer.json")


if __name__ == "__main__":
    main()
