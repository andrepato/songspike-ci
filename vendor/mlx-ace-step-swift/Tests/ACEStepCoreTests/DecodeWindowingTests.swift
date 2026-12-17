// DecodeWindowingTests.swift — Build 31: the decode-window shrink
// (192 frames / 64 overlap → 128 / 32) must not change the audio.
//
// Two layers:
//  - geometry: the pure window arithmetic (also pinned by the
//    app's Linux host suite, which compiles
//    DecodeWindowGeometry.swift directly);
//  - numerical: a randomly-initialised AutoencoderOobleck decoded
//    three ways — unchunked, the historical 192/64, and Build 31's
//    128/32 — must agree to float tolerance. Random weights are
//    fine: the network is a well-defined function of them, and
//    chunking is a claim about that function's locality (every
//    kept frame's receptive field inside its window), not about
//    any particular weights.
//
// These tests eval arrays, so they need the MLX metallib: run
// them on macOS with `swift test`. They are NOT part of the app's
// Linux host suites or its CI build.
import Testing
import MLX
import MLXRandom
@testable import ACEStepCore

@Test func decodeWindowGeometryMatchesHistoricalStride() {
    // 192/64 and 128/32 share the 64-frame core stride: same
    // window count, same kept cores, different window widths.
    let old = DecodeWindowGeometry.windows(frames: 1500, chunk: 192, overlap: 64)
    let new = DecodeWindowGeometry.windows(frames: 1500, chunk: 128, overlap: 32)
    #expect(old.count == new.count)
    for (o, n) in zip(old, new) {
        #expect(o.coreStart == n.coreStart && o.coreEnd == n.coreEnd)
        #expect(n.winEnd - n.winStart == 128 || n.coreEnd == 1500)
        #expect(n.trimStartFrames == 32 || n.coreStart == 0)
        #expect(n.trimEndFrames == 32 || n.coreEnd == 1500)
    }
    // Coverage: cores tile the whole sequence exactly once.
    #expect(new.first?.coreStart == 0)
    #expect(new.last?.coreEnd == 1500)
    for (a, b) in zip(new, new.dropFirst()) {
        #expect(a.coreEnd == b.coreStart)
    }
}

@Test func decodeWindowGeometryEdges() {
    // Shorter than one chunk: a single untrimmed window.
    #expect(DecodeWindowGeometry.windows(frames: 100, chunk: 128, overlap: 32)
        == [DecodeWindowGeometry.Window(coreStart: 0, coreEnd: 100, winStart: 0, winEnd: 100)])
    // The stride floor: chunk ≤ 2·overlap is raised, never zero-stride.
    #expect(DecodeWindowGeometry.effectiveChunk(chunk: 64, overlap: 32) == 65)
    #expect(DecodeWindowGeometry.effectiveChunk(chunk: 128, overlap: 32) == 128)
    #expect(DecodeWindowGeometry.windows(frames: 0, chunk: 128, overlap: 32).isEmpty)
}

@Test func chunkedDecodeEqualsUnchunked() throws {
    // A small Oobleck (hop 4) with random weights — the locality
    // claim is config-independent, and a small config keeps the
    // test fast while still exercising transposed-conv edges.
    let config = OobleckConfig(
        audio_channels: 2,
        channel_multiples: [1, 2],
        decoder_channels: 16,
        decoder_input_channels: 8,
        downsampling_ratios: [2, 2],
        encoder_hidden_size: 8,
        sampling_rate: 48000)
    let vae = AutoencoderOobleck(config)
    let latents = MLXRandom.normal([1, 400, 8], key: MLXRandom.key(31))

    let full = try vae.decodeChunked(latents, chunk: 4096, overlap: 32)
    let historical = try vae.decodeChunked(latents, chunk: 192, overlap: 64)
    let build31 = try vae.decodeChunked(latents, chunk: 128, overlap: 32)
    eval(full, historical, build31)
    #expect(full.shape == historical.shape && full.shape == build31.shape)
    // Same kept samples from the same local computation: agreement
    // to float tolerance (conv reduction order can differ across
    // tensor shapes; the values must not).
    let tol: Float = 1e-4
    #expect((abs(historical - full) .<= tol).all().item(Bool.self))
    #expect((abs(build31 - full) .<= tol).all().item(Bool.self))
}
