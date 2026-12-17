// DecodeWindowGeometry.swift — the pure window arithmetic of
// `AutoencoderOobleck.decodeChunked`, extracted (Build 31) so the
// geometry is testable without MLX: this file imports Foundation
// only, and the app's Linux host suite compiles it directly.
//
// The contract chunked decode relies on: every KEPT (core) frame's
// full receptive field lies inside its window, because each window
// carries `overlap` frames of context on both sides of its core
// and only the core is kept. Two (chunk, overlap) pairs with the
// same stride therefore produce the same kept cores — the property
// the Build 31 window shrink (192/64 → 128/32) stands on.
//
// Receptive field, from the shipped VAE config
// (mlx-community/ACE-Step-1.5-vae-fp32 config.json:
// downsampling_ratios [2, 4, 4, 6, 10], decoder_channels 128):
// summing (kernel − 1) × jump through conv1 (k7), the five decoder
// blocks (transposed conv k2s/s, then residual units with k7
// dilations 1/3/9 at the block's output rate) and the final k7
// conv gives a total width of ≈ 17.7 latent frames — a one-sided
// reach of ≈ 9–10 frames. The historical overlap of 64 is ~6×
// that; 32 keeps a ≥ 3× margin while shrinking the window.
import Foundation

public enum DecodeWindowGeometry {

    /// One decode window: the core frames it contributes to the
    /// output, the (wider) input range actually decoded, and the
    /// frames-worth of decoded output trimmed from each side.
    public struct Window: Equatable, Sendable {
        public var coreStart: Int
        public var coreEnd: Int
        public var winStart: Int
        public var winEnd: Int
        /// Input frames decoded but discarded on the left
        /// (coreStart − winStart) — 0 at the sequence start, where
        /// the window begins at the true edge exactly as an
        /// unchunked decode would see it.
        public var trimStartFrames: Int { coreStart - winStart }
        /// Same on the right (winEnd − coreEnd).
        public var trimEndFrames: Int { winEnd - coreEnd }
    }

    /// The smallest chunk a (chunk, overlap) pair may take: the
    /// core stride (chunk − 2·overlap) must stay positive.
    public static func effectiveChunk(chunk: Int, overlap: Int) -> Int {
        max(2 * overlap + 1, chunk)
    }

    /// The windows covering `frames` latent frames. A sequence no
    /// longer than one effective chunk is a single window over the
    /// whole input (the unchunked path, trims 0).
    public static func windows(frames: Int, chunk: Int, overlap: Int) -> [Window] {
        guard frames > 0 else { return [] }
        let mlxChunk = effectiveChunk(chunk: chunk, overlap: overlap)
        if frames <= mlxChunk {
            return [Window(coreStart: 0, coreEnd: frames, winStart: 0, winEnd: frames)]
        }
        let stride = mlxChunk - 2 * overlap
        let steps = (frames + stride - 1) / stride
        return (0 ..< steps).map { i in
            let coreStart = i * stride
            let coreEnd = min(coreStart + stride, frames)
            return Window(
                coreStart: coreStart, coreEnd: coreEnd,
                winStart: max(0, coreStart - overlap),
                winEnd: min(frames, coreEnd + overlap))
        }
    }
}
