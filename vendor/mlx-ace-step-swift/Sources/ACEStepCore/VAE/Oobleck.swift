// Oobleck.swift — diffusers `AutoencoderOobleck` as acestep/models/mlx/vae_model.py writes it (channels-last, weight norm
// folded at conversion, Snake with log-scale alpha/beta): 48 kHz stereo ↔ 64-d latents at 25 Hz (hop 1920). Decoder path
// gated here; the encoder is built and loaded for the key contract and the V3 inputs (reference / cover audio).
// `decodeChunked` = the handler's `_mlx_decode_single` (512-frame windows, 64 frames of overlap discarded, cache cleared
// every 4 windows) — the memory knob V0 measured (18 GB working set at 512 vs 34 GB at 2048).
import Foundation
import MLX
import MLXNN
import MLXRandom

/// `Snake1d`: `x + 1/(exp(β)+1e-9) · sin(exp(α)·x)²`, parameters `[C]`.
public final class Snake1d: Module, UnaryLayer {
    @ParameterInfo(key: "alpha") var alpha: MLXArray
    @ParameterInfo(key: "beta") var beta: MLXArray
    init(_ channels: Int) { _alpha.wrappedValue = MLXArray.zeros([channels]); _beta.wrappedValue = MLXArray.zeros([channels]) }
    public func callAsFunction(_ x: MLXArray) -> MLXArray {
        let a = exp(alpha), b = exp(beta)
        // Build 5 (decode peak): materialise the sin() result so the
        // `a * x` temporary is freed before pow() allocates its own —
        // in the decoder's final wide stage these temporaries are the
        // ~6.3 GB spike MEASUREMENTS.md traces. eval is numerically a
        // no-op (same pattern as the between-block evals below).
        let s = sin(a * x)
        eval(s)
        return x + reciprocal(b + 1e-9) * pow(s, 2)
    }
}

public final class OobleckResidualUnit: Module, UnaryLayer {
    @ModuleInfo(key: "snake1") var snake1: Snake1d
    @ModuleInfo(key: "conv1") var conv1: Conv1d
    @ModuleInfo(key: "snake2") var snake2: Snake1d
    @ModuleInfo(key: "conv2") var conv2: Conv1d
    init(_ dim: Int, dilation: Int) {
        _snake1.wrappedValue = Snake1d(dim)
        _conv1.wrappedValue = Conv1d(inputChannels: dim, outputChannels: dim, kernelSize: 7, padding: ((7 - 1) * dilation) / 2, dilation: dilation)
        _snake2.wrappedValue = Snake1d(dim)
        _conv2.wrappedValue = Conv1d(inputChannels: dim, outputChannels: dim, kernelSize: 1)
    }
    public func callAsFunction(_ x: MLXArray) -> MLXArray {
        let y = conv2(snake2(conv1(snake1(x))))
        let pad = (x.dim(1) - y.dim(1)) / 2
        return (pad > 0 ? x[0..., pad ..< (x.dim(1) - pad), 0...] : x) + y
    }
}

public final class OobleckEncoderBlock: Module, UnaryLayer {
    @ModuleInfo(key: "res_unit1") var resUnit1: OobleckResidualUnit
    @ModuleInfo(key: "res_unit2") var resUnit2: OobleckResidualUnit
    @ModuleInfo(key: "res_unit3") var resUnit3: OobleckResidualUnit
    @ModuleInfo(key: "snake1") var snake1: Snake1d
    @ModuleInfo(key: "conv1") var conv1: Conv1d
    init(input: Int, output: Int, stride: Int) {
        _resUnit1.wrappedValue = OobleckResidualUnit(input, dilation: 1)
        _resUnit2.wrappedValue = OobleckResidualUnit(input, dilation: 3)
        _resUnit3.wrappedValue = OobleckResidualUnit(input, dilation: 9)
        _snake1.wrappedValue = Snake1d(input)
        _conv1.wrappedValue = Conv1d(inputChannels: input, outputChannels: output, kernelSize: 2 * stride, stride: stride, padding: (stride + 1) / 2)
    }
    public func callAsFunction(_ x: MLXArray) -> MLXArray { conv1(snake1(resUnit3(resUnit2(resUnit1(x))))) }
}

public final class OobleckDecoderBlock: Module, UnaryLayer {
    @ModuleInfo(key: "snake1") var snake1: Snake1d
    @ModuleInfo(key: "conv_t1") var convT1: ConvTransposed1d
    @ModuleInfo(key: "res_unit1") var resUnit1: OobleckResidualUnit
    @ModuleInfo(key: "res_unit2") var resUnit2: OobleckResidualUnit
    @ModuleInfo(key: "res_unit3") var resUnit3: OobleckResidualUnit
    init(input: Int, output: Int, stride: Int) {
        _snake1.wrappedValue = Snake1d(input)
        _convT1.wrappedValue = ConvTransposed1d(inputChannels: input, outputChannels: output, kernelSize: 2 * stride, stride: stride, padding: (stride + 1) / 2)
        _resUnit1.wrappedValue = OobleckResidualUnit(output, dilation: 1)
        _resUnit2.wrappedValue = OobleckResidualUnit(output, dilation: 3)
        _resUnit3.wrappedValue = OobleckResidualUnit(output, dilation: 9)
    }
    public func callAsFunction(_ x: MLXArray) -> MLXArray {
        // Build 5 (decode peak): evaluate between the residual units,
        // not just between blocks — the nested form keeps unit 1's
        // Snake/conv temporaries alive while units 2 and 3 allocate
        // theirs. Numerically a no-op, same rationale as
        // OobleckDecoder's between-block evals.
        var h = resUnit1(convT1(snake1(x)))
        eval(h)
        h = resUnit2(h)
        eval(h)
        return resUnit3(h)
    }
}

public final class OobleckEncoder: Module, UnaryLayer {
    @ModuleInfo(key: "conv1") var conv1: Conv1d
    @ModuleInfo(key: "block") var block: [OobleckEncoderBlock]
    @ModuleInfo(key: "snake1") var snake1: Snake1d
    @ModuleInfo(key: "conv2") var conv2: Conv1d
    init(_ c: OobleckConfig) {
        let cm = [1] + c.channel_multiples
        _conv1.wrappedValue = Conv1d(inputChannels: c.audio_channels, outputChannels: c.encoder_hidden_size, kernelSize: 7, padding: 3)
        _block.wrappedValue = c.downsampling_ratios.enumerated().map { i, s in
            OobleckEncoderBlock(input: c.encoder_hidden_size * cm[i], output: c.encoder_hidden_size * cm[i + 1], stride: s)
        }
        let d = c.encoder_hidden_size * cm.last!
        _snake1.wrappedValue = Snake1d(d)
        _conv2.wrappedValue = Conv1d(inputChannels: d, outputChannels: c.encoder_hidden_size, kernelSize: 3, padding: 1)
    }
    public func callAsFunction(_ x: MLXArray) -> MLXArray {
        var h = conv1(x)
        for b in block {
            h = b(h)
            eval(h)   // bound the live set as the decoder does: a 30 s window at 128 channels is 0.74 GB per temporary
        }
        return conv2(snake1(h))
    }
}

public final class OobleckDecoder: Module, UnaryLayer {
    /// Diagnostic switch (V4b Q8-S): the between-block evals change the graph's fusion, not its maths; off reproduces the V2b-era
    /// graph for a sample-exact comparison. Leave on.
    nonisolated(unsafe) public static var evalBetweenBlocks = true
    @ModuleInfo(key: "conv1") var conv1: Conv1d
    @ModuleInfo(key: "block") var block: [OobleckDecoderBlock]
    @ModuleInfo(key: "snake1") var snake1: Snake1d
    @ModuleInfo(key: "conv2") var conv2: Conv1d
    init(_ c: OobleckConfig) {
        let cm = [1] + c.channel_multiples
        let strides = Array(c.downsampling_ratios.reversed())
        _conv1.wrappedValue = Conv1d(inputChannels: c.decoder_input_channels, outputChannels: c.decoder_channels * cm.last!, kernelSize: 7, padding: 3)
        _block.wrappedValue = strides.enumerated().map { i, s in
            OobleckDecoderBlock(input: c.decoder_channels * cm[strides.count - i], output: c.decoder_channels * cm[strides.count - i - 1], stride: s)
        }
        _snake1.wrappedValue = Snake1d(c.decoder_channels)
        _conv2.wrappedValue = Conv1d(inputChannels: c.decoder_channels, outputChannels: c.audio_channels, kernelSize: 7, padding: 3, bias: false)
    }
    public func callAsFunction(_ x: MLXArray) -> MLXArray {
        var h = conv1(x)
        for b in block {
            h = b(h)
            // Bound the live set: evaluating between blocks frees a block's Snake / conv temporaries before the next, wider
            // block allocates its own (the final 128-channel stage on a 640-frame window is 0.6 GB per temporary). Numerically
            // a no-op; the V3 memory trace is the receipt.
            if Self.evalBetweenBlocks { eval(h) }
        }
        // Build 5 (decode peak): evaluate inside the final stage —
        // snake1's output is materialised (and its sin/pow temporaries
        // freed) before conv2 allocates, instead of the whole
        // conv2(snake1(h)) graph staying live at once.
        let s = snake1(h)
        eval(s)
        return conv2(s)
    }
}

public final class AutoencoderOobleck: Module {
    public let config: OobleckConfig
    @ModuleInfo(key: "encoder") public var encoder: OobleckEncoder
    @ModuleInfo(key: "decoder") public var decoder: OobleckDecoder
    public init(_ c: OobleckConfig) { config = c; _encoder.wrappedValue = OobleckEncoder(c); _decoder.wrappedValue = OobleckDecoder(c) }
    public var dtype: DType { decoder.conv1.weight.dtype }

    /// `encode_mean`: audio `[B, S, 2]` → the posterior mean `[B, T, 64]`.
    public func encodeMean(_ audio: MLXArray) -> MLXArray { split(encode(audio), parts: 2, axis: -1)[0] }

    /// The encoder's raw output `[B, T, 128]` = `mean ‖ scale` (diffusers' `OobleckDiagonalGaussianDistribution.parameters`).
    public func encode(_ audio: MLXArray) -> MLXArray { encoder(audio.asType(dtype)) }

    /// `softplus` as vae_model.py writes it: `where(x > 20, x, log(1 + exp(x)))`.
    public static func softplus(_ x: MLXArray) -> MLXArray { MLX.where(x .> Float(20), x, log(1 + exp(x))) }

    /// `encode_and_sample`'s sampling step on an encoder output: `mean + (softplus(scale) + 1e-4)·noise`, the noise drawn from
    /// `key` (upstream draws it unseeded — the V3b declared divergence; the oracle lane hooks the same keyed draw).
    public func sample(_ h: MLXArray, key: MLXArray) -> MLXArray {
        let parts = split(h, parts: 2, axis: -1)
        let std = Self.softplus(parts[1]) + Float(1e-4)
        return parts[0] + std * MLXRandom.normal(parts[0].shape, key: key).asType(parts[0].dtype)
    }

    public static let encodeWindowSamples = 48000 * 30
    public static let encodeOverlapSamples = 48000 * 2

    /// `_mlx_encode_single`: audio `[1, S, 2]` → sampled latents `[1, S / 1920, 64]`; one encoder call when S ≤ 30 s, else 30 s
    /// windows with 2 s of overlap discarded on each side (`int(round(added / factor))`, half to even as Python rounds).
    /// `key(i)` is the sampling key of window i; `onWindow(done, total)` runs after every window and rethrows what it throws.
    public func encodeChunked(_ audio: MLXArray, key: (Int) -> MLXArray, onWindow: ((Int, Int) throws -> Void)? = nil) throws -> MLXArray {
        let samples = audio.dim(1)
        let window = Self.encodeWindowSamples, overlap = Self.encodeOverlapSamples
        if samples <= window {
            let z = sample(encode(audio), key: key(0)); eval(z)
            try onWindow?(1, 1)
            return z
        }
        let stride = window - 2 * overlap
        let steps = (samples + stride - 1) / stride
        var parts: [MLXArray] = []
        var factor: Double? = nil
        for i in 0 ..< steps {
            let coreStart = i * stride, coreEnd = min(coreStart + stride, samples)
            let winStart = max(0, coreStart - overlap), winEnd = min(samples, coreEnd + overlap)
            let chunk = audio[0..., winStart ..< winEnd, 0...]
            let z = sample(encode(chunk), key: key(i)); eval(z)
            let f = factor ?? Double(chunk.dim(1)) / Double(z.dim(1))
            factor = f
            let trimStart = Int((Double(coreStart - winStart) / f).rounded(.toNearestOrEven))
            let trimEnd = Int((Double(winEnd - coreEnd) / f).rounded(.toNearestOrEven))
            let endIdx = trimEnd > 0 ? z.dim(1) - trimEnd : z.dim(1)
            parts.append(z[0..., trimStart ..< endIdx, 0...])
            try onWindow?(i + 1, steps)
        }
        let out = concatenated(parts, axis: 1); eval(out)
        return out
    }

    /// Full decode: latents `[B, T, 64]` → audio `[B, 1920·T, 2]`.
    public func decode(_ latents: MLXArray) -> MLXArray { decoder(latents.asType(dtype)) }

    /// `_mlx_decode_single`: windows of `chunk` frames with `overlap` frames each side discarded; cache cleared every 4.
    /// `onWindow(done, total)` runs after every window; whatever it throws (a cancellation) is rethrown unchanged.
    ///
    /// Build 31: the window geometry lives in `DecodeWindowGeometry`
    /// (pure, host-tested) and the historical `max(192, chunk)` clamp
    /// is gone — the only floor is a positive core stride
    /// (chunk > 2·overlap). The clamp was never a correctness bound:
    /// what correctness needs is `overlap` ≥ the decoder's one-sided
    /// receptive-field reach, ≈ 9–10 latent frames for the shipped
    /// config (see DecodeWindowGeometry.swift for the sum). The app
    /// now decodes at chunk 128 / overlap 32 — the same 64-frame
    /// core stride as the old 192/64, every kept frame's receptive
    /// field inside its window with a ≥ 3× margin, and per-window
    /// temporaries a third smaller.
    public func decodeChunked(_ latents: MLXArray, chunk: Int = 512, overlap: Int = 64, onWindow: ((Int, Int) throws -> Void)? = nil) throws -> MLXArray {
        let z = latents.asType(dtype)
        let frames = z.dim(1)
        let windows = DecodeWindowGeometry.windows(frames: frames, chunk: chunk, overlap: overlap)
        if windows.count <= 1 {
            let y = decode(z); eval(y); try onWindow?(1, 1); return y
        }
        var parts: [MLXArray] = []
        var factor: Double? = nil
        for (i, w) in windows.enumerated() {
            let piece = decode(z[0..., w.winStart ..< w.winEnd, 0...])
            eval(piece)
            let f = factor ?? Double(piece.dim(1)) / Double(w.winEnd - w.winStart)
            factor = f
            let trimStart = Int((Double(w.trimStartFrames) * f).rounded(.toNearestOrEven))
            let trimEnd = Int((Double(w.trimEndFrames) * f).rounded(.toNearestOrEven))
            let endIdx = trimEnd > 0 ? piece.dim(1) - trimEnd : piece.dim(1)
            let trimmed = piece[0..., trimStart ..< endIdx, 0...]
            eval(trimmed)
            parts.append(trimmed)
            if (i + 1) % 4 == 0 { Memory.clearCache() }
            try onWindow?(i + 1, windows.count)
        }
        return concatenated(parts, axis: 1)
    }

    public static func load(_ dir: URL, dtype: DType?) throws -> AutoencoderOobleck {
        let c = try ConfigIO.load(OobleckConfig.self, from: dir.appendingPathComponent("config.json"))
        let m = AutoencoderOobleck(c)
        let arrays = try WeightIO.load(dir.appendingPathComponent("model.safetensors"), dtype: dtype)
        try WeightIO.apply(arrays, to: m, component: dir.lastPathComponent)
        return m
    }
}
