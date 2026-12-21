"""Serialize sensor-grid CNNs to FP32 LiteRT, checking NHWC and subpixel order."""

import argparse
from pathlib import Path

import flatbuffers
import numpy as np
import torch
from ai_edge_litert import schema_py_generated as s
from ai_edge_litert.interpreter import Interpreter
from train_mobile import MobileSR


def encode(net):
    model, graph = s.ModelT(), s.SubGraphT()
    model.version, model.subgraphs = 3, [graph]
    model.buffers, model.operatorCodes = [s.BufferT()], []
    graph.name, graph.tensors, graph.operators = "thermal3x", [], []

    def tensor(name, shape, weights=None):
        item = s.TensorT()
        item.type, item.shape, item.name = s.TensorType.FLOAT32, shape, name
        if weights is not None:
            item.buffer = len(model.buffers)
            buf = s.BufferT()
            buf.data = np.frombuffer(weights.astype("<f4").tobytes(), np.uint8)
            model.buffers.append(buf)
        graph.tensors.append(item)
        return len(graph.tensors) - 1

    codes = {}

    def op(name, kind, inputs, n, options, scale=1):
        if kind not in codes:
            code = s.OperatorCodeT()
            code.builtinCode = code.deprecatedBuiltinCode = kind
            codes[kind] = len(model.operatorCodes)
            model.operatorCodes.append(code)
        layer = s.OperatorT()
        layer.opcodeIndex = codes[kind]
        out = tensor(name, [1, 90 * scale, 120 * scale, n])
        layer.inputs, layer.outputs = inputs, [out]
        layer.builtinOptions = options
        layer.builtinOptionsType = getattr(
            s.BuiltinOptions, type(options).__name__[:-1]
        )
        graph.operators.append(layer)
        return out

    ops = s.BuiltinOperator
    x = tensor("field", [1, 90, 120, 1])
    graph.inputs = [x]
    inputs = [x]
    for k in (3, 7):
        avg = s.Pool2DOptionsT()
        avg.filterWidth = avg.filterHeight = k
        avg.strideW = avg.strideH = 1
        avg.padding = s.Padding.SAME
        m = op(f"avg{k}", ops.AVERAGE_POOL_2D, [x], 1, avg)
        inputs.append(op(f"high{k}", ops.SUB, [x, m], 1, s.SubOptionsT()))
    cat = s.ConcatenationOptionsT()
    cat.axis = 3
    z = op("features", ops.CONCATENATION, inputs, 3, cat)
    for i, layer in enumerate(net.layers):
        weight = layer.weight.detach().numpy().transpose(0, 2, 3, 1).copy()
        bias = layer.bias.detach().numpy().copy()
        # Fold feature and residual gains into adjacent convolution weights.
        if i == 0:
            weight *= [1, 12, 6]
        last = i == len(net.layers) - 1
        if last:
            weight *= 0.1
            bias *= 0.1
        kernel = tensor(f"kernel{i}", list(weight.shape), weight)
        b = tensor(f"bias{i}", list(bias.shape), bias)
        opts = s.Conv2DOptionsT()
        opts.strideW = opts.strideH = 1
        opts.padding = s.Padding.SAME
        if not last:
            opts.fusedActivationFunction = s.ActivationFunctionType.RELU
        z = op(f"conv{i}", ops.CONV_2D, [z, kernel, b], len(bias), opts)
    z = op("residual", ops.ADD, [z, x], 9, s.AddOptionsT())
    opt = s.DepthToSpaceOptionsT()
    opt.blockSize = 3
    graph.outputs = [op("enhanced", ops.DEPTH_TO_SPACE, [z], 1, opt, 3)]
    builder = flatbuffers.Builder(65536)
    builder.Finish(model.Pack(builder), file_identifier=b"TFL3")
    return bytes(builder.Output())


@torch.inference_mode()
def export(path, probe=None):
    state = torch.load(path, map_location="cpu", weights_only=True)
    net = MobileSR(len(state["layers.0.bias"]), len(state) // 2)
    net.load_state_dict(state)
    net.eval()
    blob = encode(net)
    rt = Interpreter(model_content=blob, num_threads=1)
    rt.allocate_tensors()
    test = np.random.default_rng(198).random((90, 120), dtype=np.float32)
    ramp = np.linspace(0, 1, 10800, dtype="f").reshape(90, 120)
    edge = np.zeros_like(ramp)
    edge[::11, ::9] = 1
    # A reproducible, non-private test signal for the optional Android probe.
    pattern = 0.12 + 0.46 * ramp + 0.20 * (ramp > 0.4) + 0.16 * edge + 0.02 * test
    err = 0
    for a in (test, ramp, edge, np.full_like(test, 0.5), pattern.astype("f")):
        expected = net(torch.from_numpy(a)[None, None])[0, 0].numpy()
        rt.set_tensor(rt.get_input_details()[0]["index"], a[None, :, :, None])
        rt.invoke()
        out = rt.get_tensor(rt.get_output_details()[0]["index"])[0, :, :, 0]
        np.testing.assert_allclose(out, expected, atol=2e-5, rtol=1e-5)
        err = max(err, np.max(np.abs(out - expected)))
    output = path.with_suffix(".tflite")
    # LiteRT can hold an active mapping of the previous export on Windows.
    if not output.exists() or output.read_bytes() != blob:
        output.write_bytes(blob)
    print(path.name, len(blob), "bytes, max error", err, flush=True)
    if probe:
        probe.mkdir(parents=True, exist_ok=True)
        (probe / "tiny3x.tflite").write_bytes(blob)
        a.astype("<f4").tofile(probe / "input.f32")
        expected.astype("<f4").tofile(probe / "reference.f32")


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("checkpoint", type=Path)
    p.add_argument("--probe", type=Path)
    args = p.parse_args()
    torch.set_num_threads(4)
    export(args.checkpoint, args.probe)
