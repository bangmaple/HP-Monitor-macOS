// Frame processing: center crop to 16:9, Lanczos downscale, mild luma sharpen, optional noise reduction.
// Core Image only (no MetalFX, no custom shaders). IOSurface-backed buffers in, IOSurface-backed buffer out.
import Foundation
import CoreImage
import CoreVideo
import CoreGraphics

struct PipelineSettings {
    var sharpness: Float = 0.60   // CISharpenLuminance inputSharpness; 0 disables (doubled from 0.30 at user request)
    var sharpRadius: Float = 1.2
    var noiseReduction = false
    var noiseLevel: Float = 0.012
    var noiseSharpness: Float = 0.4
    var lanczos = true            // false: bilinear scaler, about half the GPU time (battery saver)
}

enum PipelineRenderer: String { case gpu, cpu }

final class FramePipeline {
    private(set) var renderer: PipelineRenderer
    var settings: PipelineSettings
    private var context: CIContext
    private(set) var consecutiveFailures = 0

    init(renderer: PipelineRenderer, settings: PipelineSettings = PipelineSettings()) {
        self.renderer = renderer
        self.settings = settings
        self.context = FramePipeline.makeContext(renderer)
    }

    static func makeContext(_ r: PipelineRenderer) -> CIContext {
        // NSNull working/output color space: no color-space conversion passes, values pass straight through
        // (the camera YCbCr -> RGB matrix conversion is still done by Core Image from the buffer attachments).
        var opts: [CIContextOption: Any] = [
            .workingColorSpace: NSNull(),
            .outputColorSpace: NSNull(),
            .cacheIntermediates: false,
        ]
        if r == .cpu { opts[.useSoftwareRenderer] = true }
        return CIContext(options: opts)
    }

    func setRenderer(_ r: PipelineRenderer) {
        guard r != renderer else { return }
        renderer = r
        context = FramePipeline.makeContext(r)
        consecutiveFailures = 0
    }

    /// Builds the (lazy) Core Image graph for one frame.
    func graph(for src: CVPixelBuffer, outWidth: Int, outHeight: Int, enhance: Bool, lanczos: Bool = true) -> CIImage {
        let img = CIImage(cvPixelBuffer: src)
        let w = img.extent.width, h = img.extent.height
        let aspect = CGFloat(outWidth) / CGFloat(outHeight)
        var cw = w, ch = (w / aspect).rounded()
        if ch > h { ch = h; cw = (h * aspect).rounded() }
        let cx = ((w - cw) / 2).rounded(.down), cy = ((h - ch) / 2).rounded(.down)
        var im = img.cropped(to: CGRect(x: cx, y: cy, width: cw, height: ch))
            .transformed(by: CGAffineTransform(translationX: -cx, y: -cy))
        let scale = CGFloat(outWidth) / cw
        if abs(scale - 1) > 0.0005 {
            if lanczos, let f = CIFilter(name: "CILanczosScaleTransform") {
                f.setValue(im, forKey: kCIInputImageKey)
                f.setValue(scale, forKey: kCIInputScaleKey)
                f.setValue(1.0, forKey: kCIInputAspectRatioKey)
                im = f.outputImage ?? im.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            } else {
                im = im.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }
        }
        im = im.cropped(to: CGRect(x: 0, y: 0, width: outWidth, height: outHeight))
        if enhance {
            if settings.noiseReduction, let f = CIFilter(name: "CINoiseReduction") {
                f.setValue(im, forKey: kCIInputImageKey)
                f.setValue(settings.noiseLevel, forKey: "inputNoiseLevel")
                f.setValue(settings.noiseSharpness, forKey: "inputSharpness")
                im = f.outputImage ?? im
            }
            if settings.sharpness > 0, let f = CIFilter(name: "CISharpenLuminance") {
                f.setValue(im, forKey: kCIInputImageKey)
                f.setValue(settings.sharpness, forKey: kCIInputSharpnessKey)
                f.setValue(settings.sharpRadius, forKey: kCIInputRadiusKey)
                im = f.outputImage ?? im
            }
        }
        return im.cropped(to: CGRect(x: 0, y: 0, width: outWidth, height: outHeight))
    }

    /// Renders crop+scale(+enhance) of `src` into `dst` (size taken from `dst`). Throws on a Core Image failure.
    func render(_ src: CVPixelBuffer, into dst: CVPixelBuffer, enhance: Bool = true, lanczos: Bool = true) throws {
        let ow = CVPixelBufferGetWidth(dst), oh = CVPixelBufferGetHeight(dst)
        let image = graph(for: src, outWidth: ow, outHeight: oh, enhance: enhance, lanczos: lanczos)
        let dest = CIRenderDestination(pixelBuffer: dst)
        dest.colorSpace = nil
        // CIRenderDestination(pixelBuffer:) with isFlipped=false wrote the image bottom-up (memory row 0 = image
        // bottom): upside-down video. Verified with a synthetic top-red buffer on both CPU and GPU renderers.
        dest.isFlipped = true
        do {
            let task = try context.startTask(toRender: image, to: dest)
            _ = try task.waitUntilCompleted()
            consecutiveFailures = 0
        } catch {
            consecutiveFailures += 1
            throw error
        }
        FramePipeline.tag(dst)
    }

    /// Renders the whole source frame unscaled into `dst` (same size as the source). Used by the offline tool.
    func renderFull(_ src: CVPixelBuffer, into dst: CVPixelBuffer) throws {
        let dest = CIRenderDestination(pixelBuffer: dst)
        dest.colorSpace = nil
        let task = try context.startTask(toRender: CIImage(cvPixelBuffer: src), to: dest)
        _ = try task.waitUntilCompleted()
        FramePipeline.tag(dst)
    }

    static func tag(_ pb: CVPixelBuffer) {
        CVBufferSetAttachment(pb, kCVImageBufferCGColorSpaceKey, CGColorSpace(name: CGColorSpace.sRGB)!, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
    }

    static func makePool(width: Int, height: Int, minCount: Int = 3) -> CVPixelBufferPool? {
        let poolAttrs: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: minCount]
        let bufAttrs: [CFString: Any] = [
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, bufAttrs as CFDictionary, &pool)
        return pool
    }
}
