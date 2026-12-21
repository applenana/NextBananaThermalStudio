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

    def op(name, kind, inputs, n, options, scale=1, size=None):
        if kind not in codes:
            code = s.OperatorCodeT()
            code.builtinCode = code.deprecatedBuiltinCode = kind
            codes[kind] = len(model.operatorCodes)
            model.operatorCodes.append(code)
        layer = s.OperatorT()
        layer.opcodeIndex = codes[kind]
        out = tensor(name, [1, *(size or [90 * scale, 120 * scale]), n])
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
    board = hasattr(net, "stats")
    inputs = [] if board else [x]
    for k in (3, 5, 9) if board else (3, 7):
        avg = s.Pool2DOptionsT()
        avg.filterWidth = avg.filterHeight = k
        avg.strideW = avg.strideH = 1
        avg.padding = s.Padding.SAME
        m = op(f"avg{k}", ops.AVERAGE_POOL_2D, [x], 1, avg)
        inputs.append(op(f"high{k}", ops.SUB, [x, m], 1, s.SubOptionsT()))
    cat = s.ConcatenationOptionsT()
    cat.axis = 3
    z = op("features", ops.CONCATENATION, inputs, 3, cat)

    def conv(a, layer, gain=1.0, scale=1.0, act=None):
        i = len(graph.operators) if board else len(graph.operators) - 5
        weight = layer.weight.detach().numpy().transpose(0, 2, 3, 1).copy()
        bias = layer.bias.detach().numpy().copy()
        weight *= gain
        weight *= scale
        bias *= scale
        kernel = tensor(f"kernel{i}", list(weight.shape), weight)
        b = tensor(f"bias{i}", list(bias.shape), bias)
        opts = s.Conv2DOptionsT()
        opts.strideW = opts.strideH = 1
        opts.dilationHFactor, opts.dilationWFactor = layer.dilation
        if layer.dilation != (1, 1):
            model.operatorCodes[codes[ops.CONV_2D]].version = 2
        opts.padding = s.Padding.SAME
        if act == "relu":
            opts.fusedActivationFunction = s.ActivationFunctionType.RELU
        size = graph.tensors[a].shape[1:3]
        out = op(f"conv{i}", ops.CONV_2D, [a, kernel, b], len(bias), opts, size=size)
        if act == "leaky":
            opts = s.LeakyReluOptionsT()
            opts.alpha = 0.1
            out = op(f"leaky{i}", ops.LEAKY_RELU, [out], len(bias), opts, size=size)
        return out

    def avgpool(a, height, width):
        opts = s.Pool2DOptionsT()
        opts.filterWidth = opts.strideW = width
        opts.filterHeight = opts.strideH = height
        opts.padding = s.Padding.VALID
        _, h, w, n = graph.tensors[a].shape
        return op(
            f"pool{len(graph.operators)}",
            ops.AVERAGE_POOL_2D,
            [a],
            n,
            opts,
            size=[h // height, w // width],
        )

    def add(a, b):
        return op(
            f"add{len(graph.operators)}",
            ops.ADD,
            [a, b],
            graph.tensors[a].shape[-1],
            s.AddOptionsT(),
        )

    if board:
        gain = [24.0, 12.0, 6.0]
        h = conv(z, net.stats[0], gain, act="relu")
        for layer in (net.stats[2], net.stats[4]):
            h = conv(h, layer, act="relu")
        r = avgpool(h, 1, 120)
        c = avgpool(h, 90, 1)
        cond = conv(conv(avgpool(r, 90, 1), net.cond[0], act="relu"), net.cond[2])
        z = add(conv(z, net.head, gain), cond)
        z = add(add(z, conv(r, net.row)), conv(c, net.col))
        for block in net.body:
            z = add(z, conv(conv(z, block[0], act="leaky"), block[2], scale=0.2))
        z = conv(conv(z, net.tail[0], act="leaky"), net.tail[2], scale=0.1)
    else:
        for i, layer in enumerate(net.layers):
            last = i == len(net.layers) - 1
            z = conv(
                z,
                layer,
                [1, 12, 6] if i == 0 else 1.0,
                0.1 if last else 1.0,
                None if last else "relu",
            )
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
    if "head.weight" in state:
        from train_board import board_model

        net = board_model(state)
    else:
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
        output = net(torch.from_numpy(a)[None, None])
        expected = (output[0] if isinstance(output, tuple) else output)[0, 0].numpy()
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
        if hasattr(net, "stats"):
            from compare_board import views
            from evaluate_mobile import runner

            lite = Path("android/app/src/main/assets/tiny3x.tflite")
            (probe / "tiny3x.tflite").write_bytes(lite.read_bytes())
            (probe / "board3x.tflite").write_bytes(blob)
            small = runner(lite)
            small(a).astype("<f4").tofile(probe / "cpu.f32")
            board = runner(output)
            views(board, a, 2).astype("<f4").tofile(probe / "gpu.f32")
            views(board, a, 4).astype("<f4").tofile(probe / "photo.f32")
            rt = Interpreter(model_path=str(lite), num_threads=1)
            rt.allocate_tensors()
            rt.set_tensor(rt.get_input_details()[0]["index"], a[None, :, :, None])
            rt.invoke()
            expected = rt.get_tensor(rt.get_output_details()[0]["index"])[0, :, :, 0]
        else:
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
