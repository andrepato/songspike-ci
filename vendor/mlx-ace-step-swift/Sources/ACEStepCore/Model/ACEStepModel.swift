// ACEStepModel.swift — `AceStepConditionGenerationModel` as one module tree with the checkpoint's names: decoder (the DiT),
// encoder (conditions), tokenizer (FSQ), detokenizer, null_condition_emb (CFG only on the base models; kept for the key
// contract). Loaded from the V1 bundle (Tools/convert/convert.py), cast to the requested dtype, with the silence latent beside.
import Foundation
import MLX
import MLXNN

public final class ACEStepModel: Module {
    public let config: ACEStepConfig
    @ModuleInfo(key: "decoder") public var decoder: AceStepDiTModel
    @ModuleInfo(key: "encoder") public var encoder: AceStepConditionEncoder
    @ModuleInfo(key: "tokenizer") public var tokenizer: AceStepAudioTokenizer
    @ModuleInfo(key: "detokenizer") public var detokenizer: AudioTokenDetokenizer
    @ParameterInfo(key: "null_condition_emb") public var nullConditionEmb: MLXArray

    public init(_ c: ACEStepConfig) {
        config = c
        _decoder.wrappedValue = AceStepDiTModel(c)
        _encoder.wrappedValue = AceStepConditionEncoder(c)
        _tokenizer.wrappedValue = AceStepAudioTokenizer(c)
        _detokenizer.wrappedValue = AudioTokenDetokenizer(c)
        _nullConditionEmb.wrappedValue = MLXArray.zeros([1, 1, c.hidden_size])
    }
    public var dtype: DType { decoder.conditionEmbedder.weight.dtype }

    /// `_decode_audio_codes_to_latents`: codes `[T5]` → 25 Hz hints `[1, T5·5, 64]`.
    public func hints(codes: [Int]) -> MLXArray {
        let ids = MLXArray(codes.map { Int32($0) }).reshaped(1, -1)
        return detokenizer(tokenizer.quantizer.output(fromIndices: ids, dtype: dtype))
    }

    /// `AceStepConditionGenerationModel.tokenize` (its key mask aside): latents `[1, T, 64]`, padded to a multiple of 5 with the
    /// silence latent, as `[1, T/5, 5, 64]` patches through the tokenizer → (quantized `[1, T/5, 2048]`, FSQ indices `[1, T/5]`).
    public func tokenize(_ latents: MLXArray, silence: MLXArray) -> (MLXArray, MLXArray) {
        var x = latents.asType(dtype)
        let p = config.pool_window_size
        let pad = (p - x.dim(1) % p) % p
        if pad > 0 { x = concatenated([x, broadcast(silence[..<pad].asType(dtype).expandedDimensions(axis: 0), to: [x.dim(0), pad, x.dim(2)])], axis: 1) }
        return tokenizer(x.reshaped(x.dim(0), x.dim(1) / p, p, x.dim(2)))
    }

    /// `prepare_condition`'s cover branch: tokenize → detokenize, cropped back to the source's frames (the 25 Hz "LM hints" of
    /// the source audio itself).
    public func coverHints(_ latents: MLXArray, silence: MLXArray) -> MLXArray {
        let (quantized, _) = tokenize(latents, silence: silence)
        return detokenizer(quantized)[0..., ..<latents.dim(1), 0...]
    }

    /// `quantizeLayers`: the DiT's Linears (V2b tiers); encoders, FSQ and the detokenizer stay as loaded.
    public func quantizeDiT(groupSize: Int, bits: Int) {
        quantize(model: self, groupSize: groupSize, bits: bits) { path, m in m is Linear && path.hasPrefix("decoder.layers.") }
    }

    /// The bundle shipped pre-quantised (`config.json` carries mlx-lm's `quantization` block): its decoder Linears were
    /// built as `QuantizedLinear` before the weights landed, so a quantise-at-load must not be applied on top.
    public var isPreQuantized: Bool { config.quantization != nil }

    /// Loads `ACE-Step-1.5-turbo-<dtype>/` (model.safetensors + config.json + silence_latent.safetensors).
    /// A pre-quantised bundle (the phone tier's 4-bit DiT, Build 23) has its decoder Linears replaced by
    /// `QuantizedLinear`s of the config's group size / bits FIRST, so the key contract then expects `weight`
    /// (packed uint32) + `scales` + `biases` per Linear — the layout the package's quantise-at-load path
    /// (`quantizeDiT`) produces and the offline quantiser writes (the Qwen3LM pre-quantised-planner pattern).
    public static func load(_ dir: URL, dtype: DType?) throws -> (ACEStepModel, MLXArray) {
        let c = try ConfigIO.load(ACEStepConfig.self, from: dir.appendingPathComponent("config.json"))
        let m = ACEStepModel(c)
        if let q = c.quantization {
            guard q.mode == nil || q.mode == "affine" else { throw ACEStepError.badConfig("quantization mode \(q.mode!) is not handled (affine only)") }
            m.quantizeDiT(groupSize: q.group_size, bits: q.bits)
        }
        let arrays = try WeightIO.load(dir.appendingPathComponent("model.safetensors"), dtype: dtype)
        try WeightIO.apply(arrays, to: m, component: dir.lastPathComponent)
        let sil = try WeightIO.load(dir.appendingPathComponent("silence_latent.safetensors"), dtype: nil)
        guard let silence = sil["silence_latent"] else { throw ACEStepError.badConfig("silence_latent.safetensors has no 'silence_latent'") }
        return (m, silence)       // [15000, 64] fp32
    }
}

// MARK: - Build 29: the split turbo bundle (phone tier)
//
// The 4-bit turbo bundle split in two (offline, `split_bundle.py`;
// every tensor byte-identical to the whole bundle's). The whole
// bundle is 2,617 MB and `WeightIO.load` evaluates all of it, so it
// was fully resident at the DiT load — ≈2.85–2.95 GB with baseline
// against the 4 GB iPhone's ≈2,462 MB limit (REVIEW-SYNTHESIS
// 2026-12-13, Cause 1). The two part models below are the two
// halves' module trees, shaped so each half's file satisfies
// `WeightIO.apply`'s 0-missing / 0-unused contract EXACTLY, the
// same machinery as the whole model:
//
//   conditions (≈1,427 MB): encoder + detokenizer + the FSQ
//     quantizer — everything the one-tap conditions phase reads.
//     The tokenizer's attention pooler + acoustic projection
//     (≈210 MB, cover/edit only) are not in the file and not in
//     this tree.
//   decoder (≈980 MB): the DiT + null_condition_emb (a
//     key-contract parameter the turbo forward never reads).
//
// The pipeline loads conditions → evaluates `enc`/`ctx` → releases
// → loads decoder → denoises: the halves are never resident
// together. Cover/repaint keep using the whole bundle (the iPad
// tier); the split path refuses them (see ACEStepPipeline).

/// The FSQ quantizer alone under the `tokenizer` key — the only
/// tokenizer piece the one-tap hints path reads
/// (`tokenizer.quantizer.output(fromIndices:)`).
public final class ACEStepQuantizerOnlyTokenizer: Module {
    @ModuleInfo(key: "quantizer") public var quantizer: ResidualFSQ
    init(_ c: ACEStepConfig) {
        _quantizer.wrappedValue = ResidualFSQ(c)
    }
}

/// The CONDITIONS half of the split bundle, with the silence latent
/// beside it (the decoder half carries no silence file: the
/// one-tap decoder phase never reads it).
public final class ACEStepConditionsModel: Module {
    public let config: ACEStepConfig
    @ModuleInfo(key: "encoder") public var encoder: AceStepConditionEncoder
    @ModuleInfo(key: "detokenizer") public var detokenizer: AudioTokenDetokenizer
    @ModuleInfo(key: "tokenizer") public var tokenizer: ACEStepQuantizerOnlyTokenizer

    public init(_ c: ACEStepConfig) {
        config = c
        _encoder.wrappedValue = AceStepConditionEncoder(c)
        _detokenizer.wrappedValue = AudioTokenDetokenizer(c)
        _tokenizer.wrappedValue = ACEStepQuantizerOnlyTokenizer(c)
    }
    public var dtype: DType { encoder.textProjector.weight.dtype }

    /// `ACEStepModel.hints`, against this half's modules.
    public func hints(codes: [Int]) -> MLXArray {
        let ids = MLXArray(codes.map { Int32($0) }).reshaped(1, -1)
        return detokenizer(tokenizer.quantizer.output(fromIndices: ids, dtype: dtype))
    }

    /// Loads the conditions half (model.safetensors + config.json +
    /// silence_latent.safetensors), mirroring `ACEStepModel.load`
    /// minus the decoder quantisation (this half has no quantized
    /// Linears — its tensors are the bundle's bf16 passthrough).
    public static func load(_ dir: URL, dtype: DType?) throws -> (ACEStepConditionsModel, MLXArray) {
        let c = try ConfigIO.load(ACEStepConfig.self, from: dir.appendingPathComponent("config.json"))
        let m = ACEStepConditionsModel(c)
        let arrays = try WeightIO.load(dir.appendingPathComponent("model.safetensors"), dtype: dtype)
        try WeightIO.apply(arrays, to: m, component: dir.lastPathComponent)
        let sil = try WeightIO.load(dir.appendingPathComponent("silence_latent.safetensors"), dtype: nil)
        guard let silence = sil["silence_latent"] else { throw ACEStepError.badConfig("silence_latent.safetensors has no 'silence_latent'") }
        return (m, silence)       // [15000, 64] fp32
    }
}

/// The DECODER half of the split bundle: the DiT itself plus the
/// top-level `null_condition_emb` parameter, so this half's key
/// contract is exact too.
public final class ACEStepDecoderModel: Module {
    public let config: ACEStepConfig
    @ModuleInfo(key: "decoder") public var decoder: AceStepDiTModel
    @ParameterInfo(key: "null_condition_emb") public var nullConditionEmb: MLXArray

    public init(_ c: ACEStepConfig) {
        config = c
        _decoder.wrappedValue = AceStepDiTModel(c)
        _nullConditionEmb.wrappedValue = MLXArray.zeros([1, 1, c.hidden_size])
    }
    public var dtype: DType { decoder.conditionEmbedder.weight.dtype }

    /// `ACEStepModel.quantizeDiT`'s predicate, rooted at this tree
    /// (the flattened paths are the same `decoder.layers.*`).
    public func quantizeDecoder(groupSize: Int, bits: Int) {
        quantize(model: self, groupSize: groupSize, bits: bits) { path, m in m is Linear && path.hasPrefix("decoder.layers.") }
    }

    /// Loads the decoder half (model.safetensors + config.json),
    /// mirroring `ACEStepModel.load`: a pre-quantised half has its
    /// decoder Linears replaced by `QuantizedLinear`s FIRST, from
    /// the config's quantization block.
    public static func load(_ dir: URL, dtype: DType?) throws -> ACEStepDecoderModel {
        let c = try ConfigIO.load(ACEStepConfig.self, from: dir.appendingPathComponent("config.json"))
        let m = ACEStepDecoderModel(c)
        if let q = c.quantization {
            guard q.mode == nil || q.mode == "affine" else { throw ACEStepError.badConfig("quantization mode \(q.mode!) is not handled (affine only)") }
            m.quantizeDecoder(groupSize: q.group_size, bits: q.bits)
        }
        let arrays = try WeightIO.load(dir.appendingPathComponent("model.safetensors"), dtype: dtype)
        try WeightIO.apply(arrays, to: m, component: dir.lastPathComponent)
        return m
    }
}
