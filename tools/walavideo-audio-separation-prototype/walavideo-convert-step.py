"""Export SAM Audio's text-conditioned step without its unused package dependencies.

The smoke command uses small random parameters. It tests conversion and native
numerics only; it does not perform or demonstrate audio source separation.
Official source files and weights are supplied locally, never downloaded here.
"""

import argparse
import ast
import hashlib
import importlib.util
import json
import math
import sys
import time
import types
from pathlib import Path
from typing import Optional, Tuple

import numpy as np
import torch
import coreai_torch


def definitions(path, names, namespace):
    tree = ast.parse(path.read_text(), filename=str(path))
    body = [node for node in tree.body if isinstance(node, (ast.ClassDef, ast.FunctionDef)) and node.name in names]
    if {node.name for node in body} != set(names):
        raise ValueError(f"Missing source definitions in {path}")
    exec(compile(ast.Module(body=body, type_ignores=[]), str(path), "exec"), namespace)


def load_source(source):
    """Keep the upstream class bodies; omit imports for unused visual/ranking code."""
    record = json.loads((source / "walavideo-source-manifest.json").read_text())
    for entry in record["files"]:
        if hashlib.sha256((source / entry["path"]).read_bytes()).hexdigest() != entry["sha256"]:
            raise ValueError(f"Source checksum changed: {entry['path']}")
    root = source / "sam_audio" / "model"
    prefix = "_walavideo_sam_audio"
    package = types.ModuleType(prefix)
    package.__path__ = [str(root)]
    sys.modules[prefix] = package
    config = types.ModuleType(prefix + ".config")
    config.__dict__.update({"Optional": Optional, "Tuple": Tuple, "np": np})
    config_tree = ast.parse((root / "config.py").read_text())
    # The Judge configuration alone requires an unrelated visual model type.
    config_names = [node.name for node in config_tree.body
                    if isinstance(node, (ast.ClassDef, ast.FunctionDef)) and node.name != "SAMAudioJudgeConfig"]
    definitions(root / "config.py", config_names, config.__dict__)
    sys.modules[config.__name__] = config
    for name in ("patcher", "rope", "align", "transformer"):
        spec = importlib.util.spec_from_file_location(prefix + "." + name, root / (name + ".py"))
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
    helpers = {"torch": torch, "math": math, "Optional": Optional}
    definitions(root / "model.py", ["SinusoidalEmbedding", "EmbedAnchors"], helpers)
    tree = ast.parse((root / "model.py").read_text())
    model = next(node for node in tree.body if isinstance(node, ast.ClassDef) and node.name == "SAMAudio")
    methods = [node for node in model.body if isinstance(node, ast.FunctionDef) and node.name in ("forward", "align_inputs")]
    if {node.name for node in methods} != {"forward", "align_inputs"}:
        raise ValueError("Missing official SAMAudio forward methods")
    exec(compile(ast.Module(body=methods, type_ignores=[]), str(root / "model.py"), "exec"), helpers)
    return config.SAMAudioConfig, sys.modules[prefix + ".transformer"].DiT, sys.modules[prefix + ".align"].AlignModalities, helpers


def make_step(source, config):
    SAMAudioConfig, DiT, AlignModalities, helpers = load_source(source)
    config = SAMAudioConfig(**config)
    transformer_config = config.transformer
    visual_dim = config.vision_encoder.dim

    class Step(torch.nn.Module):
        align_inputs = helpers["align_inputs"]

        def __init__(self):
            super().__init__()
            self.transformer = DiT(transformer_config)
            self.proj = torch.nn.Linear(config.in_channels, transformer_config.dim)
            self.align_masked_video = AlignModalities(visual_dim, transformer_config.dim)
            self.embed_anchors = helpers["EmbedAnchors"](config.num_anchors, config.anchor_embedding_dim, transformer_config.dim)
            self.memory_proj = torch.nn.Linear(config.text_encoder.dim, transformer_config.dim)
            self.timestep_emb = helpers["SinusoidalEmbedding"](transformer_config.dim)

        def forward(self, noisy_audio, audio_features, text_features, time, text_mask, audio_pad_mask):
            # The official text-only path passes zero visual features into the
            # alignment module. Its bias and normalization still contribute.
            visual = audio_features.new_zeros(audio_features.shape[0], visual_dim, audio_features.shape[1])
            return helpers["forward"](self, noisy_audio, audio_features, text_features, time,
                                      masked_video_features=visual, text_mask=text_mask > 0,
                                      audio_pad_mask=audio_pad_mask > 0)

    return Step().eval().requires_grad_(False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["smoke", "checkpoint"])
    parser.add_argument("--source", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--checkpoint", type=Path)
    parser.add_argument("--reference-device", choices=["cpu", "mps"], default="cpu")
    parser.add_argument("--backend", choices=["coreai", "coreml"], default="coreai")
    parser.add_argument("--precision", choices=["float32", "float16"], default="float32")
    parser.add_argument("--dynamic-text", action="store_true")
    args = parser.parse_args()
    source_record = json.loads((args.source / "walavideo-source-manifest.json").read_text())
    torch.manual_seed(491)
    torch.set_num_threads(2)
    if args.mode == "smoke":
        if args.checkpoint is not None:
            parser.error("smoke does not load trained parameters")
        config = {"transformer": {"dim": 32, "n_heads": 4, "n_layers": 2,
                  "max_positions": 128, "frequency_embedding_dim": 16,
                  "context_dim": 32, "out_channels": 16, "multiple_of": 8},
                  "in_channels": 48, "vision_encoder": {"dim": 12},
                  "text_encoder": {"dim": 24}, "num_anchors": 3, "anchor_embedding_dim": 8}
        frames, text_tokens = 32, 9
    else:
        if args.checkpoint is None:
            parser.error("checkpoint mode requires --checkpoint")
        config = json.loads((args.checkpoint / "config.json").read_text())
        frames, text_tokens = 250, 32
    step = make_step(args.source, config)
    if args.mode == "smoke":
        # Exercise the zero-visual alignment's bias and normalization too; the
        # upstream initializer otherwise sets this contribution's gate to zero.
        with torch.no_grad():
            step.align_masked_video.gate.fill_(0.25)
    if args.mode == "checkpoint":
        checkpoint = torch.load(args.checkpoint / "checkpoint.pt", map_location="cpu", weights_only=True, mmap=True)
        keys = set(step.state_dict())
        step.load_state_dict({key: value for key, value in checkpoint.items() if key in keys}, strict=True)
        del checkpoint
    channels = step.transformer.output.out_features
    inputs = [torch.randn(1, frames, channels) * 0.1,
              torch.randn(1, frames, channels) * 0.1,
              torch.randn(1, text_tokens, step.memory_proj.in_features) * 0.1,
              torch.tensor([0.375]), torch.ones(1, text_tokens), torch.ones(1, frames)]
    inputs[-2][0, -2:] = 0
    inputs[-1][0, -3:] = 0
    names = ["noisy_audio", "audio_features", "text_features", "time", "text_mask", "audio_pad_mask"]
    step.to(args.reference_device)
    inputs = [tensor.to(args.reference_device) for tensor in inputs]
    initial = tuple(inputs)
    with torch.inference_mode():
        reference = step(*inputs).cpu().numpy()
        state = inputs[0].clone()
        steps = 16
        dt = 1.0 / steps
        for index in range(steps):
            inputs[3] = torch.tensor([index * dt], device=args.reference_device)
            inputs[0] = state
            midpoint = state + step(*inputs) * (dt * 0.5)
            inputs[0] = midpoint
            inputs[3] = torch.tensor([(index + 0.5) * dt], device=args.reference_device)
            state = state + step(*inputs) * dt
        trajectory = state.cpu().numpy()
    step.cpu()
    initial = tuple(tensor.cpu() for tensor in initial)
    if args.reference_device == "mps":
        torch.mps.empty_cache()
    args.output.mkdir(parents=True, exist_ok=True)
    reference.astype("<f4").tofile(args.output / "walavideo-reference.f32")
    trajectory.astype("<f4").tofile(args.output / "walavideo-trajectory-reference.f32")
    entries = []
    for name, tensor in zip(names, initial, strict=True):
        filename = "walavideo-" + name + ".f32"
        tensor.numpy().astype("<f4").tofile(args.output / filename)
        entries.append({"name": name, "shape": list(tensor.shape), "file": filename})
    started = time.perf_counter()
    if args.backend == "coreai":
        dynamic = None
        if args.dynamic_text:
            length = torch.export.Dim("text_tokens", min=1, max=512)
            dynamic = (None, None, {1: length}, None, {1: length}, None)
        exported = torch.export.export(step, initial, dynamic_shapes=dynamic).run_decompositions(coreai_torch.get_decomp_table())
        if args.precision == "float16":
            from coreai_opt.casting import cast_fp32_to_fp16
            exported = cast_fp32_to_fp16(exported)
        program = coreai_torch.TorchConverter(mode=coreai_torch.TorchConverter.Mode.RELEASE).add_exported_program(
            exported, input_names=names, output_names=["velocity"]).to_coreai()
        asset_name = "walavideo-sam-audio-step.aimodel"
        asset = program.save_asset(args.output / asset_name)
        asset.update_metadata(lambda metadata: (
            setattr(metadata, "author", "Meta Platforms, Inc. and affiliates; Walavideo conversion prototype"),
            setattr(metadata, "license", (args.source / "LICENSE").read_text()),
            setattr(metadata, "model_description", "SAM Audio step; random parameter smoke test" if args.mode == "smoke" else "SAM Audio trained step; intermediate features only")))
        output_name = "velocity"
    else:
        import coremltools as ct
        # The official RoPE uses a rank-6 intermediate. Core ML accepts rank at
        # most 5, so express the same 2x2 rotation using its even/odd components.
        def rope_forward(rope, tensor, bhle=False, **kwargs):
            length = tensor.shape[2] if bhle else tensor.shape[1]
            cosine = rope.freqs_cis[0, :length, 0, :, 0, 0]
            sine = rope.freqs_cis[0, :length, 0, :, 1, 0]
            shape = (1, 1, length, -1) if bhle else (1, length, 1, -1)
            cosine, sine = cosine.reshape(shape), sine.reshape(shape)
            even, odd = tensor[..., 0::2], tensor[..., 1::2]
            return torch.stack((even * cosine - odd * sine,
                                even * sine + odd * cosine), dim=-1).flatten(-2).type_as(tensor)
        step.transformer.rope_embeddings.forward = types.MethodType(rope_forward, step.transformer.rope_embeddings)
        exported = torch.export.export(step, initial).run_decompositions({})
        model = ct.convert(exported, inputs=[ct.TensorType(name=name, shape=tuple(tensor.shape), dtype=np.float32)
                                            for name, tensor in zip(names, initial, strict=True)],
                           convert_to="mlprogram", compute_precision=ct.precision.FLOAT32 if args.precision == "float32" else ct.precision.FLOAT16,
                           minimum_deployment_target=ct.target.macOS15, skip_model_load=True)
        asset_name = "walavideo-sam-audio-step.mlpackage"
        model.license = (args.source / "LICENSE").read_text()
        model.save(str(args.output / asset_name))
        output_name = model.get_spec().description.output[0].name
    manifest = {"asset": asset_name, "inputs": entries, "steps": steps,
                "reference": "walavideo-reference.f32", "trajectoryReference": "walavideo-trajectory-reference.f32",
                "trained": args.mode == "checkpoint", "sourceRevision": source_record["revision"],
                "sourceFiles": [{"path": item["path"], "sha256": item["sha256"]} for item in source_record["files"]],
                "convertSeconds": time.perf_counter() - started,
                "parameterCount": sum(parameter.numel() for parameter in step.parameters()),
                "torchVersion": torch.__version__, "converterVersion": coreai_torch.__version__}
    manifest["referenceDevice"] = args.reference_device
    manifest["backend"] = args.backend
    manifest["precision"] = args.precision
    manifest["dynamicText"] = args.dynamic_text and args.backend == "coreai"
    (args.output / "walavideo-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    (args.output / "walavideo-SAM-LICENSE.txt").write_bytes((args.source / "LICENSE").read_bytes())
    component = {"asset": asset_name, "backend": args.backend, "component": "step",
                 "inputs": [dict(entry, dtype="float32") for entry in entries],
                 "outputName": output_name, "outputShape": list(reference.shape),
                 "reference": "walavideo-reference.f32", "precision": args.precision}
    (args.output / "walavideo-component.json").write_text(json.dumps(component, indent=2) + "\n")
    print(json.dumps({key: manifest[key] for key in ("trained", "sourceRevision", "parameterCount", "convertSeconds")}), flush=True)


if __name__ == "__main__":
    main()
