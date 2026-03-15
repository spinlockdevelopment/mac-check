#!/usr/bin/env python3
"""
generate_model.py — Generate a minimal CoreML model for ANE stress testing.

This creates a small convolutional neural network model that the Apple Neural
Engine (ANE) will prefer to schedule. The model performs two convolution + ReLU
operations on a 224x224 input tensor.

Requirements:
    pip3 install coremltools numpy

Usage:
    python3 generate_model.py

Output:
    ./ane_stress_model.mlpackage   (source model)
    Prints base64-encoded .mlmodelc tarball for embedding in mac-check.sh
"""

import os
import sys
import subprocess
import tempfile
import tarfile
import base64
import io

try:
    import coremltools as ct
    from coremltools.models.neural_network import NeuralNetworkBuilder
    import numpy as np
except ImportError:
    print("Error: Required packages not found.")
    print("Install with: pip3 install coremltools numpy")
    sys.exit(1)


def build_model():
    """Build a small conv model optimized for ANE execution."""

    # Input: 1x3x224x224 (image-like tensor — ANE prefers these shapes)
    # Two conv layers ensure the ANE scheduler picks this up
    builder = NeuralNetworkBuilder(
        input_features=[("input", ct.models.datatypes.Array(3, 224, 224))],
        output_features=[("output", ct.models.datatypes.Array(32, 56, 56))],
    )

    # Conv1: 3 -> 16 channels, 3x3, stride 2
    w1 = np.random.randn(16, 3, 3, 3).astype(np.float32) * 0.1
    b1 = np.zeros(16, dtype=np.float32)
    builder.add_convolution(
        name="conv1",
        kernel_channels=3,
        output_channels=16,
        height=3,
        width=3,
        stride_height=2,
        stride_width=2,
        border_mode="same",
        groups=1,
        W=w1,
        b=b1,
        has_bias=True,
        input_name="input",
        output_name="conv1_out",
    )
    builder.add_activation(
        name="relu1",
        non_linearity="RELU",
        input_name="conv1_out",
        output_name="relu1_out",
    )

    # Conv2: 16 -> 32 channels, 3x3, stride 2
    w2 = np.random.randn(32, 16, 3, 3).astype(np.float32) * 0.1
    b2 = np.zeros(32, dtype=np.float32)
    builder.add_convolution(
        name="conv2",
        kernel_channels=16,
        output_channels=32,
        height=3,
        width=3,
        stride_height=2,
        stride_width=2,
        border_mode="same",
        groups=1,
        W=w2,
        b=b2,
        has_bias=True,
        input_name="relu1_out",
        output_name="conv2_out",
    )
    builder.add_activation(
        name="relu2",
        non_linearity="RELU",
        input_name="conv2_out",
        output_name="output",
    )

    model = ct.models.MLModel(builder.spec)
    return model


def compile_model(model_path, output_dir):
    """Compile .mlpackage to .mlmodelc using xcrun coremlc."""
    result = subprocess.run(
        ["xcrun", "coremlc", "compile", model_path, output_dir],
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        print(f"Compilation error: {result.stderr}")
        return None

    # Find the compiled model directory
    compiled_name = os.path.splitext(os.path.basename(model_path))[0] + ".mlmodelc"
    compiled_path = os.path.join(output_dir, compiled_name)
    if os.path.isdir(compiled_path):
        return compiled_path
    return None


def encode_model_b64(compiled_path):
    """Tar + gzip + base64 encode the compiled model directory."""
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tar:
        tar.add(compiled_path, arcname=os.path.basename(compiled_path))
    return base64.b64encode(buf.getvalue()).decode("ascii")


def main():
    script_dir = os.path.dirname(os.path.abspath(__file__))

    print("Building CoreML model...")
    model = build_model()

    model_path = os.path.join(script_dir, "ane_stress_model.mlpackage")
    model.save(model_path)
    print(f"Saved: {model_path}")

    # Compile
    print("Compiling model...")
    with tempfile.TemporaryDirectory() as tmpdir:
        compiled_path = compile_model(model_path, tmpdir)
        if compiled_path is None:
            print("Could not compile model (xcrun coremlc not found?).")
            print("The .mlpackage is saved — compile manually on a Mac with:")
            print(f"  xcrun coremlc compile {model_path} .")
            return

        print(f"Compiled: {compiled_path}")

        # Encode for embedding
        b64_data = encode_model_b64(compiled_path)
        print(f"\nBase64 encoded model ({len(b64_data)} chars)")
        print("To embed in mac-check.sh, replace the ANE_MODEL_B64 placeholder:\n")
        print(f'ANE_MODEL_B64="{b64_data}"')

        # Also save the base64 to a file
        b64_file = os.path.join(script_dir, "ane_stress_model.b64")
        with open(b64_file, "w") as f:
            f.write(b64_data)
        print(f"\nBase64 also saved to: {b64_file}")


if __name__ == "__main__":
    main()
