import Foundation
import Metal
import MetalPerformanceShaders
import UIKit
import CoreGraphics
import simd

enum MetalStitcherError: LocalizedError {
    case metalUnavailable
    case pipelineCreationFailed(String)
    case textureAllocationFailed
    case commandBufferFailed
    case imageExportFailed
    case cancelled

    var errorDescription: String? {
        switch self {
        case .metalUnavailable:
            return "Metal GPU or default shader library is unavailable."
        case .pipelineCreationFailed(let name):
            return "Failed to create Metal compute pipeline: \(name)"
        case .textureAllocationFailed:
            return "Failed to allocate GPU textures for panorama stitching."
        case .commandBufferFailed:
            return "Metal command buffer execution failed."
        case .imageExportFailed:
            return "Failed to export stitched equirectangular CGImage."
        case .cancelled:
            return "Stitching cancelled."
        }
    }
}

private struct TileProjectionUniforms {
    var worldToCamera: simd_float3x3
    var intrinsics: simd_float3x3
    var imageSize: SIMD2<Float>
    var outputSize: SIMD2<Float>
    var vignetteK1: Float
    var vignetteK2: Float
    var exposureGain: Float
    var _pad: Float = 0
    var camOffset: SIMD3<Float>
    var sceneDepth: Float
    var camHeight: Float
    var seamStart: Float = 0.84
    var _pad2: Float = 0
    var _pad3: Float = 0
}

private struct FinalizeUniforms {
    var sharpenStrength: Float
    var _pad0: Float = 0
    var _pad1: Float = 0
    var _pad2: Float = 0
}

/// Two-pass streaming GPU multi-band (Soft-Voronoi + 5-level Laplacian pyramid) equirectangular
/// stitcher using Metal and MetalPerformanceShaders (`MPSImageGaussianBlur`).
final class MetalStitcher {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue

    private let bestScorePipeline: MTLComputePipelineState
    private let projectPipeline: MTLComputePipelineState
    private let accumulateLaplacianPipeline: MTLComputePipelineState
    private let accumulateBasePipeline: MTLComputePipelineState
    private let downsamplePipeline: MTLComputePipelineState
    private let normalizeBasePipeline: MTLComputePipelineState
    private let collapsePipeline: MTLComputePipelineState
    private let finalizePipeline: MTLComputePipelineState
    private let clearFloatPipeline: MTLComputePipelineState

    private let pyramidLevels = 5

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary() else {
            return nil
        }

        self.device = device
        self.commandQueue = commandQueue

        func makePipeline(_ name: String) -> MTLComputePipelineState? {
            guard let fn = library.makeFunction(name: name) else { return nil }
            return try? device.makeComputePipelineState(function: fn)
        }

        guard let pBestScore = makePipeline("updateBestTileScore"),
              let pProject = makePipeline("projectTileToEquirect"),
              let pAccLap = makePipeline("accumulateLaplacianBand"),
              let pAccBase = makePipeline("accumulateBaseBand"),
              let pDown = makePipeline("downsample2xWrap"),
              let pNormBase = makePipeline("normalizeBaseBand"),
              let pCollapse = makePipeline("collapseLaplacianLevel"),
              let pFinal = makePipeline("finalizeEquirectOutput"),
              let pClearFloat = makePipeline("clearTextureFloat") else {
            return nil
        }

        self.bestScorePipeline = pBestScore
        self.projectPipeline = pProject
        self.accumulateLaplacianPipeline = pAccLap
        self.accumulateBasePipeline = pAccBase
        self.downsamplePipeline = pDown
        self.normalizeBasePipeline = pNormBase
        self.collapsePipeline = pCollapse
        self.finalizePipeline = pFinal
        self.clearFloatPipeline = pClearFloat
    }

    /// Stitches all captured tiles into an equirectangular `UIImage` using a fast two-pass
    /// Soft-Voronoi seam solver + 5-level Burt-Adelson multi-band Laplacian pyramid in linear light.
    func stitch(
        tiles: [CapturedTile],
        outputWidth: Int = 4096,
        outputHeight: Int = 2048,
        vignetteStrength: Float = 0.16,
        sharpenStrength: Float = 0.0,
        enableGainCompensation: Bool = true,
        enableParallax: Bool = true,
        seamStart: Float = 0.84,
        shouldCancel: @escaping () -> Bool = { false },
        progressHandler: @escaping (Float, String) -> Void
    ) -> Result<UIImage, Error> {
        guard !tiles.isEmpty else {
            return .failure(MetalStitcherError.imageExportFailed)
        }

        progressHandler(0.03, "Allocating GPU multi-band pyramid...")

        guard let bestScoreTex = makeTexture(width: outputWidth, height: outputHeight, pixelFormat: .r16Float) else {
            return .failure(MetalStitcherError.textureAllocationFailed)
        }

        var accumBands: [MTLTexture] = []
        var tileColorLevels: [MTLTexture] = []
        var blurColorLevels: [MTLTexture] = []
        var tileWeightLevels: [MTLTexture] = []
        var blurWeightLevels: [MTLTexture] = []

        for level in 0..<pyramidLevels {
            let w = max(16, outputWidth >> level)
            let h = max(8, outputHeight >> level)

            guard let accTex = makeTexture(width: w, height: h, pixelFormat: .rgba16Float),
                  let colTex = makeTexture(width: w, height: h, pixelFormat: .rgba16Float),
                  let blurColTex = makeTexture(width: w, height: h, pixelFormat: .rgba16Float),
                  let wTex = makeTexture(width: w, height: h, pixelFormat: .r16Float),
                  let blurWTex = makeTexture(width: w, height: h, pixelFormat: .r16Float) else {
                return .failure(MetalStitcherError.textureAllocationFailed)
            }

            accumBands.append(accTex)
            tileColorLevels.append(colTex)
            blurColorLevels.append(blurColTex)
            tileWeightLevels.append(wTex)
            blurWeightLevels.append(blurWTex)
        }

        guard let finalRGBA8 = makeTexture(width: outputWidth, height: outputHeight, pixelFormat: .rgba8Unorm, storageMode: .shared) else {
            return .failure(MetalStitcherError.textureAllocationFailed)
        }

        // Precompute uniforms for each tile
        let refEV = max(1e-6, Double(tiles[0].iso) * tiles[0].exposureDuration)
        var tileUniformsList: [TileProjectionUniforms] = []
        tileUniformsList.reserveCapacity(tiles.count)

        // Parallax: pivot = average camera position; scene depth = median of the per-shot estimates.
        let positions: [SIMD3<Float>] = tiles.map {
            SIMD3<Float>($0.cameraTransform.columns.3.x, $0.cameraTransform.columns.3.y, $0.cameraTransform.columns.3.z)
        }
        let pivot: SIMD3<Float> = enableParallax
            ? positions.reduce(SIMD3<Float>(repeating: 0), +) / Float(positions.count)
            : SIMD3<Float>(repeating: 0)
        let sortedDepths = tiles.map { $0.sceneDepth }.sorted()
        let sceneDepth = sortedDepths[sortedDepths.count / 2]
        let assumedCameraHeight: Float = 1.4

        for (tileIndex, tile) in tiles.enumerated() {
            var camOffset = enableParallax ? (positions[tileIndex] - pivot) : SIMD3<Float>(repeating: 0)
            let offsetLength = simd_length(camOffset)
            if offsetLength > 1.0 { camOffset /= offsetLength }   // ignore tracking glitches
            let c0 = tile.cameraTransform.columns.0
            let c1 = tile.cameraTransform.columns.1
            let c2 = tile.cameraTransform.columns.2
            let camToWorld3x3 = simd_float3x3(
                SIMD3<Float>(c0.x, c0.y, c0.z),
                SIMD3<Float>(c1.x, c1.y, c1.z),
                SIMD3<Float>(c2.x, c2.y, c2.z)
            )
            let worldToCam3x3 = camToWorld3x3.transpose

            var expGain: Float = 1.0
            if enableGainCompensation {
                let tileEV = max(1e-6, Double(tile.iso) * tile.exposureDuration)
                expGain = Float(max(0.85, min(1.18, refEV / tileEV)))
            }

            tileUniformsList.append(TileProjectionUniforms(
                worldToCamera: worldToCam3x3,
                intrinsics: tile.intrinsics,
                imageSize: SIMD2<Float>(Float(tile.yWidth), Float(tile.yHeight)),
                outputSize: SIMD2<Float>(Float(outputWidth), Float(outputHeight)),
                vignetteK1: vignetteStrength,
                vignetteK2: vignetteStrength * 0.30,
                exposureGain: expGain,
                camOffset: camOffset,
                sceneDepth: sceneDepth,
                camHeight: assumedCameraHeight,
                seamStart: seamStart
            ))
        }

        // PASS 1: Clear accumulators & compute global Soft-Voronoi peak score map
        progressHandler(0.06, "Solving Soft-Voronoi seams...")

        guard let pass1CmdBuf = commandQueue.makeCommandBuffer() else {
            return .failure(MetalStitcherError.commandBufferFailed)
        }
        encodeClearFloat(commandBuffer: pass1CmdBuf, texture: bestScoreTex)
        for band in accumBands {
            encodeClearFloat(commandBuffer: pass1CmdBuf, texture: band)
        }

        for index in 0..<tiles.count {
            var uniforms = tileUniformsList[index]
            if let enc = pass1CmdBuf.makeComputeCommandEncoder() {
                enc.setComputePipelineState(bestScorePipeline)
                enc.setTexture(bestScoreTex, index: 0)
                enc.setBytes(&uniforms, length: MemoryLayout<TileProjectionUniforms>.stride, index: 0)
                dispatch2D(encoder: enc, pipeline: bestScorePipeline, width: outputWidth, height: outputHeight)
                enc.endEncoding()
            }
        }
        pass1CmdBuf.commit()
        pass1CmdBuf.waitUntilCompleted()
        if let error = pass1CmdBuf.error {
            return .failure(error)
        }

        // Configure MPS Gaussian blur kernels for 5-level multi-band separation
        let colorBlur = MPSImageGaussianBlur(device: device, sigma: 2.0)
        colorBlur.edgeMode = .clamp
        let weightBlur = MPSImageGaussianBlur(device: device, sigma: 2.2)
        weightBlur.edgeMode = .clamp

        // PASS 2: Stream each tile through projection -> Gaussian/Laplacian pyramid -> band accumulation
        var stitchError: Error?
        for (index, tile) in tiles.enumerated() {
            autoreleasepool {
                if stitchError != nil { return }
                if shouldCancel() {
                    stitchError = MetalStitcherError.cancelled
                    return
                }
                let frac = 0.08 + 0.78 * (Float(index) / Float(max(1, tiles.count)))
                progressHandler(frac, "Blending tile \(index + 1) of \(tiles.count)...")

                guard let yTex = makePlaneTexture(
                        data: tile.yPlaneData,
                        width: tile.yWidth,
                        height: tile.yHeight,
                        bytesPerRow: tile.yBytesPerRow,
                        pixelFormat: .r8Unorm
                      ),
                      let cbcrTex = makePlaneTexture(
                        data: tile.cbcrPlaneData,
                        width: tile.cbcrWidth,
                        height: tile.cbcrHeight,
                        bytesPerRow: tile.cbcrBytesPerRow,
                        pixelFormat: .rg8Unorm
                      ),
                      let cmdBuf = commandQueue.makeCommandBuffer() else {
                    return
                }

                var uniforms = tileUniformsList[index]

                // 0. Mip chain for the source planes
                if let blit = cmdBuf.makeBlitCommandEncoder() {
                    blit.generateMipmaps(for: yTex)
                    blit.generateMipmaps(for: cbcrTex)
                    blit.endEncoding()
                }

                // 1. Project tile onto level-0 equirectangular canvas with Soft-Voronoi weight
                if let enc = cmdBuf.makeComputeCommandEncoder() {
                    enc.setComputePipelineState(projectPipeline)
                    enc.setTexture(yTex, index: 0)
                    enc.setTexture(cbcrTex, index: 1)
                    enc.setTexture(bestScoreTex, index: 2)
                    enc.setTexture(tileColorLevels[0], index: 3)
                    enc.setTexture(tileWeightLevels[0], index: 4)
                    enc.setBytes(&uniforms, length: MemoryLayout<TileProjectionUniforms>.stride, index: 0)
                    dispatch2D(encoder: enc, pipeline: projectPipeline, width: outputWidth, height: outputHeight)
                    enc.endEncoding()
                }

                // 2. Build 5-level Gaussian/Laplacian pyramid and accumulate each frequency band
                for level in 0..<(pyramidLevels - 1) {
                    let srcCol = tileColorLevels[level]
                    let blurCol = blurColorLevels[level]
                    let srcW = tileWeightLevels[level]
                    let blurW = blurWeightLevels[level]

                    colorBlur.encode(commandBuffer: cmdBuf, sourceTexture: srcCol, destinationTexture: blurCol)
                    weightBlur.encode(commandBuffer: cmdBuf, sourceTexture: srcW, destinationTexture: blurW)

                    if let enc = cmdBuf.makeComputeCommandEncoder() {
                        enc.setComputePipelineState(accumulateLaplacianPipeline)
                        enc.setTexture(srcCol, index: 0)
                        enc.setTexture(blurCol, index: 1)
                        enc.setTexture(srcW, index: 2)
                        enc.setTexture(accumBands[level], index: 3)
                        dispatch2D(encoder: enc, pipeline: accumulateLaplacianPipeline, width: srcCol.width, height: srcCol.height)
                        enc.endEncoding()
                    }

                    encodeDownsample(commandBuffer: cmdBuf, source: blurCol, destination: tileColorLevels[level + 1])
                    encodeDownsample(commandBuffer: cmdBuf, source: blurW, destination: tileWeightLevels[level + 1])
                }

                // 3. Accumulate coarsest low-frequency base band
                let coarsest = pyramidLevels - 1
                if let enc = cmdBuf.makeComputeCommandEncoder() {
                    enc.setComputePipelineState(accumulateBasePipeline)
                    enc.setTexture(tileColorLevels[coarsest], index: 0)
                    enc.setTexture(tileWeightLevels[coarsest], index: 1)
                    enc.setTexture(accumBands[coarsest], index: 2)
                    dispatch2D(
                        encoder: enc,
                        pipeline: accumulateBasePipeline,
                        width: accumBands[coarsest].width,
                        height: accumBands[coarsest].height
                    )
                    enc.endEncoding()
                }

                cmdBuf.commit()
                cmdBuf.waitUntilCompleted()
                if let error = cmdBuf.error {
                    stitchError = error
                }
            }
        }
        if let stitchError {
            return .failure(stitchError)
        }

        // 4. Reconstruct final panorama by collapsing the 5-level pyramid
        progressHandler(0.88, "Collapsing multi-band pyramid...")

        guard let reconCmdBuf = commandQueue.makeCommandBuffer() else {
            return .failure(MetalStitcherError.commandBufferFailed)
        }

        let coarsest = pyramidLevels - 1
        if let enc = reconCmdBuf.makeComputeCommandEncoder() {
            enc.setComputePipelineState(normalizeBasePipeline)
            enc.setTexture(accumBands[coarsest], index: 0)
            enc.setTexture(blurColorLevels[coarsest], index: 1)
            dispatch2D(
                encoder: enc,
                pipeline: normalizeBasePipeline,
                width: blurColorLevels[coarsest].width,
                height: blurColorLevels[coarsest].height
            )
            enc.endEncoding()
        }

        for level in stride(from: coarsest - 1, through: 0, by: -1) {
            if let enc = reconCmdBuf.makeComputeCommandEncoder() {
                enc.setComputePipelineState(collapsePipeline)
                enc.setTexture(accumBands[level], index: 0)
                enc.setTexture(blurColorLevels[level + 1], index: 1)
                enc.setTexture(blurColorLevels[level], index: 2)
                dispatch2D(
                    encoder: enc,
                    pipeline: collapsePipeline,
                    width: blurColorLevels[level].width,
                    height: blurColorLevels[level].height
                )
                enc.endEncoding()
            }
        }

        // 5. Linear-to-sRGB finalize
        var finalizeUniforms = FinalizeUniforms(sharpenStrength: sharpenStrength)
        if let enc = reconCmdBuf.makeComputeCommandEncoder() {
            enc.setComputePipelineState(finalizePipeline)
            enc.setTexture(blurColorLevels[0], index: 0)
            enc.setTexture(finalRGBA8, index: 1)
            enc.setBytes(&finalizeUniforms, length: MemoryLayout<FinalizeUniforms>.stride, index: 0)
            dispatch2D(encoder: enc, pipeline: finalizePipeline, width: outputWidth, height: outputHeight)
            enc.endEncoding()
        }

        reconCmdBuf.commit()
        reconCmdBuf.waitUntilCompleted()

        if let error = reconCmdBuf.error {
            return .failure(error)
        }

        progressHandler(0.95, "Encoding 360° image...")

        guard let uiImage = makeUIImage(from: finalRGBA8) else {
            return .failure(MetalStitcherError.imageExportFailed)
        }

        return .success(uiImage)
    }

    // MARK: - Metal Helpers

    private func makeTexture(
        width: Int,
        height: Int,
        pixelFormat: MTLPixelFormat,
        storageMode: MTLStorageMode = .private
    ) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = storageMode
        return device.makeTexture(descriptor: desc)
    }

    private func makePlaneTexture(
        data: Data,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        pixelFormat: MTLPixelFormat
    ) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            mipmapped: true
        )
        desc.usage = [.shaderRead, .renderTarget]
        desc.storageMode = .shared

        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        data.withUnsafeBytes { rawBuf in
            guard let baseAddress = rawBuf.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: baseAddress,
                bytesPerRow: bytesPerRow
            )
        }
        return texture
    }

    private func encodeClearFloat(commandBuffer: MTLCommandBuffer, texture: MTLTexture) {
        guard let enc = commandBuffer.makeComputeCommandEncoder() else { return }
        enc.setComputePipelineState(clearFloatPipeline)
        enc.setTexture(texture, index: 0)
        dispatch2D(encoder: enc, pipeline: clearFloatPipeline, width: texture.width, height: texture.height)
        enc.endEncoding()
    }

    private func encodeDownsample(commandBuffer: MTLCommandBuffer, source: MTLTexture, destination: MTLTexture) {
        guard let enc = commandBuffer.makeComputeCommandEncoder() else { return }
        enc.setComputePipelineState(downsamplePipeline)
        enc.setTexture(source, index: 0)
        enc.setTexture(destination, index: 1)
        dispatch2D(encoder: enc, pipeline: downsamplePipeline, width: destination.width, height: destination.height)
        enc.endEncoding()
    }

    private func dispatch2D(
        encoder: MTLComputeCommandEncoder,
        pipeline: MTLComputePipelineState,
        width: Int,
        height: Int
    ) {
        let w = pipeline.threadExecutionWidth
        let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
        let threadsPerGroup = MTLSize(width: w, height: h, depth: 1)
        let threadsPerGrid = MTLSize(width: width, height: height, depth: 1)
        encoder.dispatchThreads(threadsPerGrid, threadsPerThreadgroup: threadsPerGroup)
    }

    private func makeUIImage(from texture: MTLTexture) -> UIImage? {
        let width = texture.width
        let height = texture.height
        let bytesPerRow = width * 4
        let byteCount = bytesPerRow * height

        var pixelBytes = Data(count: byteCount)
        pixelBytes.withUnsafeMutableBytes { rawBuf in
            guard let baseAddress = rawBuf.baseAddress else { return }
            texture.getBytes(
                baseAddress,
                bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0
            )
        }

        guard let provider = CGDataProvider(data: pixelBytes as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let cgImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            return nil
        }

        return UIImage(cgImage: cgImage)
    }
}
