"""Export the trained T5 or DAC-VAE component using the reviewed official sources."""

import argparse
import ast
import hashlib
import importlib.util
import json
import math
import sys
import types
from pathlib import Path
from typing import List, Optional, Union

import numpy as np
import torch
from torch import nn
import coreai_torch


def codec_modules(source, settings, component):
    manifest = json.loads((source / "walavideo-source-manifest.json").read_text())
    for entry in manifest["files"]:
        if hashlib.sha256((source / entry["path"]).read_bytes()).hexdigest() != entry["sha256"]:
            raise ValueError(f"Source checksum changed: {entry['path']}")
    prefix = "_walavideo_dacvae"
    package = types.ModuleType(prefix)
    package.__path__ = [str(source / "dacvae" / "nn")]
    sys.modules[prefix] = package
    spec = importlib.util.spec_from_file_location(prefix + ".layers", source / "dacvae/nn/layers.py")
    layers = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = layers
    spec.loader.exec_module(layers)
    namespace = {"torch": torch, "nn": nn, "math": math, "np": np,
                 "List": List, "Optional": Optional, "Union": Union}
    namespace.update({name: getattr(layers, name) for name in
                      ("MsgProcessor", "NormConv1d", "NormConvTranspose1d", "Snake1d", "activation")})
    source_file = source / "dacvae/model/dacvae.py"
    tree = ast.parse(source_file.read_text())
    names = {"ResidualUnit", "EncoderBlock", "LSTMBlock", "Encoder", "DecoderBlock",
             "WatermarkEncoderBlock", "WatermarkDecoderBlock", "Watermarker", "Decoder"}
    constants = {"default_decoder_convtr_kwargs", "default_wm_encoder_kwargs"}
    body = [node for node in tree.body
            if (isinstance(node, ast.ClassDef) and node.name in names)
            or (isinstance(node, ast.Assign) and any(isinstance(target, ast.Name) and target.id in constants for target in node.targets))]
    exec(compile(ast.Module(body=body, type_ignores=[]), str(source_file), "exec"), namespace)

    class Projection(nn.Module):
        def __init__(self):
            super().__init__()
            self.in_proj = layers.NormConv1d(settings["latent_dim"], settings["codebook_dim"] * 2, kernel_size=1)
            self.out_proj = layers.NormConv1d(settings["codebook_dim"], settings["latent_dim"], kernel_size=1)

    class Codec(nn.Module):
        def __init__(self):
            super().__init__()
            self.quantizer = Projection()
            if component == "encoder":
                self.encoder = namespace["Encoder"](settings["encoder_dim"], settings["encoder_rates"], settings["latent_dim"])
            else:
                self.decoder = namespace["Decoder"](settings["latent_dim"], settings["decoder_dim"],
                                                       settings["decoder_rates"], [8, 5, 4, 2])

        def forward(self, tensor, message=None):
            if component == "encoder":
                return self.quantizer.in_proj(self.encoder(tensor)).chunk(2, dim=1)[0]
            return self.decoder(self.quantizer.out_proj(tensor), message=message)

    return Codec().eval().requires_grad_(False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("component", choices=["encoder", "decoder", "text"])
    parser.add_argument("--checkpoint", required=True, type=Path)
    parser.add_argument("--codec-source", type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--samples", type=int, default=96000)
    parser.add_argument("--backend", choices=["coreai", "coreml"], default="coreai")
    parser.add_argument("--dynamic-text", action="store_true")
    args = parser.parse_args()
    torch.set_num_threads(2)
    torch.manual_seed(491)
    if args.component == "text":
        from transformers import T5EncoderModel
        class TextEncoder(nn.Module):
            def __init__(self):
                super().__init__()
                self.model = T5EncoderModel.from_pretrained(args.checkpoint, local_files_only=True).eval()
            def forward(self, token_ids, mask):
                return self.model(input_ids=token_ids.to(torch.int64), attention_mask=mask, return_dict=False)[0]
        module = TextEncoder().eval().requires_grad_(False)
        inputs = (torch.tensor([[8355, 1] + [0] * 30], dtype=torch.int32), torch.tensor([[1, 1] + [0] * 30], dtype=torch.float32))
        names = ["token_ids", "mask"]
        license_text = "Apache-2.0; google-t5/t5-base. See https://huggingface.co/google-t5/t5-base"
    else:
        config = json.loads((args.checkpoint / "config.json").read_text())["audio_codec"]
        module = codec_modules(args.codec_source, config, args.component)
        checkpoint = torch.load(args.checkpoint / "checkpoint.pt", weights_only=True, map_location="cpu", mmap=True)
        keys = set(module.state_dict())
        module.load_state_dict({key.removeprefix("audio_codec."): value for key, value in checkpoint.items()
                               if key.startswith("audio_codec.") and key.removeprefix("audio_codec.") in keys}, strict=True)
        del checkpoint
        # Fold the stored normalization into the same trained convolution weights.
        for layer in module.modules():
            if hasattr(layer, "weight_g"):
                torch.nn.utils.remove_weight_norm(layer)
        hop = math.prod(config["encoder_rates"])
        if args.samples % hop:
            parser.error("samples must be a multiple of the codec hop length")
        if args.component == "encoder":
            time = torch.arange(args.samples) / config["sample_rate"]
            inputs = ((0.05 * torch.sin(time * (2 * math.pi * 440))).reshape(1, 1, -1),)
            names = ["audio"]
        else:
            inputs = (torch.randn(2, config["codebook_dim"], args.samples // hop) * 0.1,
                      torch.randint(0, 2, (2, 16), dtype=torch.float32))
            names = ["latent", "message"]
        license_text = (args.codec_source / "LICENSE").read_text() + "\n" + (args.checkpoint / "LICENSE").read_text()
    with torch.inference_mode():
        reference = module(*inputs).numpy()
    if not np.isfinite(reference).all():
        raise ValueError("Nonfinite reference output")
    args.output.mkdir(parents=True, exist_ok=True)
    entries = []
    for name, tensor in zip(names, inputs, strict=True):
        filename = "walavideo-" + name + ".bin"
        tensor.numpy().tofile(args.output / filename)
        entries.append({"name": name, "shape": list(tensor.shape), "dtype": str(tensor.numpy().dtype), "file": filename})
    reference.astype("<f4").tofile(args.output / "walavideo-reference.f32")
    if args.backend == "coreai":
        decompositions = coreai_torch.get_decomp_table()
        # Core AI's converter has no direct ELU lowering. Preserve its formula
        # using supported elementary operations, then check against the original.
        def elu(tensor, alpha=1, scale=1, input_scale=1):
            return torch.where(tensor > 0, tensor * scale,
                               (torch.exp(tensor * input_scale) - 1) * (alpha * scale))
        decompositions[torch.ops.aten.elu.default] = elu
        dynamic = None
        if args.dynamic_text:
            if args.component != "text":
                parser.error("dynamic-text applies only to the text encoder")
            length = torch.export.Dim("text_tokens", min=1, max=512)
            dynamic = ({1: length}, {1: length})
        exported = torch.export.export(module, inputs, dynamic_shapes=dynamic).run_decompositions(decompositions)
        program = coreai_torch.TorchConverter(mode=coreai_torch.TorchConverter.Mode.RELEASE).add_exported_program(
            exported, input_names=names, output_names=["output"]).to_coreai()
        asset_name = f"walavideo-{args.component}.aimodel"
        asset = program.save_asset(args.output / asset_name)
        asset.update_metadata(lambda metadata: (setattr(metadata, "license", license_text),
            setattr(metadata, "author", ("Google (T5)" if args.component == "text" else "Meta Platforms, Inc. and affiliates") + "; Walavideo conversion prototype")))
        output_name = "output"
    else:
        import coremltools as ct
        # Expand the decoder's LSTM into tensor operations accepted by this
        # frontend. Its reference above still uses the original native LSTM.
        decomposition = coreai_torch.get_decomp_table() if args.component == "decoder" else {}
        exported = torch.export.export(module, inputs).run_decompositions(decomposition)
        # Torch 2.13 emits identity alias nodes which Core ML Tools does not
        # import. This graph has no tensor mutation, so removing them preserves
        # both its computation and the contents of every output.
        for node in list(exported.graph.nodes):
            if node.op == "call_function" and node.target == torch.ops.aten.alias.default:
                for spec in exported.graph_signature.output_specs:
                    if hasattr(spec.arg, "name") and spec.arg.name == node.name:
                        spec.arg.name = node.args[0].name
                node.replace_all_uses_with(node.args[0])
                exported.graph.erase_node(node)
        exported.graph_module.recompile()
        model = ct.convert(exported, inputs=[ct.TensorType(name=name, shape=tuple(tensor.shape), dtype=tensor.numpy().dtype)
                                           for name, tensor in zip(names, inputs, strict=True)],
                           convert_to="mlprogram",
                           minimum_deployment_target=ct.target.macOS15, compute_precision=ct.precision.FLOAT32,
                           skip_model_load=True)
        asset_name = f"walavideo-{args.component}.mlpackage"
        model.license = license_text
        model.save(str(args.output / asset_name))
        output_name = model.get_spec().description.output[0].name
    manifest = {"asset": asset_name, "backend": args.backend, "component": args.component,
                "inputs": entries, "outputName": output_name, "outputShape": list(reference.shape), "reference": "walavideo-reference.f32",
                "parameterCount": sum(p.numel() for p in module.parameters())}
    manifest["dynamicText"] = args.dynamic_text and args.backend == "coreai"
    (args.output / "walavideo-component.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(json.dumps(manifest), flush=True)


if __name__ == "__main__":
    main()
