"""Turn preprocessed cover images into L2-normalised embedding vectors."""

from pathlib import Path
from typing import Protocol

import numpy as np
from PIL import Image

from app.recognition.preprocess import square_crop, to_model_input


class Embedder(Protocol):
    """Anything that maps an image to a unit-length vector."""

    model_id: str
    dimension: int

    def embed(self, image: Image.Image) -> np.ndarray: ...


def l2_normalise(vectors: np.ndarray) -> np.ndarray:
    norms = np.linalg.norm(vectors, axis=-1, keepdims=True)
    return vectors / np.maximum(norms, 1e-12)


class OnnxDinoEmbedder:
    """DINOv2-small through ONNX Runtime on the CPU.

    The vector is the final class token. On the development set it separated
    correct covers from the closest wrong cover as well as adding the mean of
    the patch tokens, at half the size.
    """

    model_id = "dinov2-small/cls/v1"
    dimension = 384

    def __init__(self, model_path: Path) -> None:
        import onnxruntime

        if not model_path.is_file():
            raise FileNotFoundError(
                f"Model not found at {model_path}; run scripts.download_model."
            )
        self._session = onnxruntime.InferenceSession(
            str(model_path), providers=["CPUExecutionProvider"]
        )
        self._input_name = self._session.get_inputs()[0].name

    def embed(self, image: Image.Image) -> np.ndarray:
        (hidden,) = self._session.run(None, {self._input_name: to_model_input(image)})
        return l2_normalise(hidden[0, 0].astype(np.float32))


SIGLIP_INPUT_SIZE = 224


class OnnxSiglipEmbedder:
    """SigLIP-base-patch16-224 image tower through ONNX Runtime on the CPU.

    Used by whole-frame recognition to compare a warped cover region with
    reference art when local features alone are too few (low-texture covers).
    On aligned warps it separated right from wrong albums far better than
    DINOv2-small (see docs/S3-03.md).
    """

    model_id = "siglip-base-patch16-224/pooled/v1"
    dimension = 768

    def __init__(self, model_path: Path) -> None:
        import onnxruntime

        if not model_path.is_file():
            raise FileNotFoundError(
                f"Model not found at {model_path}; run scripts.export_siglip."
            )
        self._session = onnxruntime.InferenceSession(
            str(model_path), providers=["CPUExecutionProvider"]
        )
        self._input_name = self._session.get_inputs()[0].name

    def embed_many(self, images: list[Image.Image]) -> np.ndarray:
        if not images:
            return np.zeros((0, self.dimension), np.float32)
        batch = np.concatenate([siglip_input(image) for image in images])
        (pooled,) = self._session.run(None, {self._input_name: batch})
        return l2_normalise(pooled.astype(np.float32))

    def embed(self, image: Image.Image) -> np.ndarray:
        return self.embed_many([image])[0]


def siglip_input(image: Image.Image) -> np.ndarray:
    """``(1, 3, 224, 224)`` float32 in [-1, 1], as SigLIP's processor makes."""
    resized = square_crop(image.convert("RGB")).resize(
        (SIGLIP_INPUT_SIZE, SIGLIP_INPUT_SIZE), Image.Resampling.BICUBIC
    )
    pixels = np.asarray(resized, dtype=np.float32) / 127.5 - 1.0
    return pixels.transpose(2, 0, 1)[np.newaxis]
