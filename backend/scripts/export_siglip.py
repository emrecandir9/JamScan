"""Export the SigLIP-base-patch16-224 image tower to ONNX for the server.

Whole-frame recognition uses it for low-texture covers (see docs/S3-03.md).
This is a one-off development step that needs PyTorch and Transformers,
which are not backend dependencies:

    python -m pip install torch transformers
    python -m scripts.export_siglip

The output takes ``(batch, 3, 224, 224)`` pixels scaled to [-1, 1] and returns
the pooled image embedding ``(batch, 768)`` (not normalised).
"""

import argparse
from pathlib import Path

DEFAULT_OUTPUT = Path("models/siglip-base-patch16-224.onnx")
MODEL_NAME = "google/siglip-base-patch16-224"  # Apache-2.0
MODEL_REVISION = "7fd15f0689c79d79e38b1c2e2e2370a7bf2761ed"


def export(output: Path) -> None:
    import torch
    from transformers import SiglipVisionModel

    model = SiglipVisionModel.from_pretrained(MODEL_NAME, revision=MODEL_REVISION)
    model.eval()

    class Pooled(torch.nn.Module):
        def __init__(self) -> None:
            super().__init__()
            self.model = model

        def forward(self, pixel_values: torch.Tensor) -> torch.Tensor:
            return self.model(pixel_values=pixel_values).pooler_output

    output.parent.mkdir(parents=True, exist_ok=True)
    torch.onnx.export(
        Pooled(),
        (torch.zeros(1, 3, 224, 224),),
        str(output),
        input_names=["pixel_values"],
        output_names=["pooled"],
        dynamic_axes={"pixel_values": {0: "batch"}, "pooled": {0: "batch"}},
        opset_version=17,
        dynamo=False,
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    args = parser.parse_args()
    export(args.output)
    print(f"Model saved to {args.output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
