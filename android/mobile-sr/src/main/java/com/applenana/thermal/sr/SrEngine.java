package com.applenana.thermal.sr;

import android.content.res.AssetManager;
import com.google.ai.edge.litert.*;
import java.util.*;

/** Use exclusively from the inference thread, including release. */
public final class SrEngine {
    private final AssetManager assets;
    private CompiledModel model;
    private List<TensorBuffer> inputs, outputs;
    private boolean gpu;
    private boolean compact;
    private final float[] transformed = new float[120 * 90];
    private String gpuFailure;

    public SrEngine(AssetManager assets) { this.assets = assets; }

    public Map<String,Object> infer(float[] x, String prefer, boolean realtime) throws Exception {
        if (x == null || x.length != 120 * 90 || !("gpu".equals(prefer) || "cpu".equals(prefer)))
            throw new IllegalArgumentException("需要 120×90 热像和有效的处理器选项");
        boolean wantGpu = "gpu".equals(prefer);
        if (!wantGpu) gpuFailure = null;
        if (wantGpu && gpuFailure == null) {
            try { return run(x, true, realtime); }
            catch (Exception | LinkageError e) {
                release();
                gpuFailure = e.toString();
            }
        }
        Map<String,Object> value = run(x, false, realtime);
        value.put("fallback", gpuFailure);
        return value;
    }

    private Map<String,Object> run(float[] x, boolean useGpu, boolean realtime) throws Exception {
        long begin = System.nanoTime();
        boolean lightweight = realtime && !useGpu;
        if (model == null || gpu != useGpu || compact != lightweight) {
            release();
            String file = lightweight ? "tiny3x.tflite" : "board3x.tflite";
            model = CompiledModel.create(assets, file,
                new CompiledModel.Options(useGpu ? Accelerator.GPU : Accelerator.CPU));
            inputs = model.createInputBuffers();
            outputs = model.createOutputBuffers();
            gpu = useGpu;
            compact = lightweight;
        }
        long loaded = System.nanoTime();
        int views = lightweight ? 1 : (realtime ? 2 : 4);
        float[] y = null;
        for (int view = 0; view < views; view++) {
            // Both polarities and 180-degree rotations keep the 120x90 geometry.
            boolean flip = (view & 2) != 0;
            boolean invert = (view & 1) != 0;
            if (view != 0) {
                for (int j = 0; j < x.length; j++) {
                    float v = x[flip ? x.length - 1 - j : j];
                    transformed[j] = invert ? 1f - v : v;
                }
            }
            inputs.get(0).writeFloat(view == 0 ? x : transformed);
            model.run(inputs, outputs);
            float[] raw = outputs.get(0).readFloat();
            if (raw.length != 360 * 270) throw new IllegalStateException("输出尺寸错误");
            if (view == 0) {
                y = raw;
                for (int j = 0; j < y.length; j++) y[j] = gray(y[j]);
                continue;
            }
            for (int j = 0; j < y.length; j++) {
                float v = gray(raw[flip ? y.length - 1 - j : j]);
                float sum = y[j] + (invert ? 1f - v : v);
                y[j] = view == views - 1 ? sum / views : sum;
            }
        }
        long end = System.nanoTime();
        Map<String,Object> result = new HashMap<>();
        result.put("output", y);
        result.put("device", useGpu ? "gpu" : "cpu");
        result.put("modelLoadMs", (loaded - begin) / 1000000);
        result.put("modelInferenceMs", (end - loaded) / 1000000);
        return result;
    }

    private static float gray(float value) {
        if (!Float.isFinite(value)) throw new IllegalStateException("输出包含无效灰度");
        return Math.max(0f, Math.min(1f, value));
    }

    public void release() {
        if (outputs != null) { for (TensorBuffer b : outputs) b.close(); outputs = null; }
        if (inputs != null) { for (TensorBuffer b : inputs) b.close(); inputs = null; }
        if (model != null) { model.close(); model = null; }
    }

}
