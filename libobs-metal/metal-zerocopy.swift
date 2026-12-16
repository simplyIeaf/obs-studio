import CoreVideo
import Foundation
import IOSurface
import Metal

final class MetalZeroCopy {
    let device: MetalDevice
    let yTexture: MetalTexture
    let uvTexture: MetalTexture
    private let pool: CVPixelBufferPool

    init?(device: MetalDevice, width: Int, height: Int, fullRange: Bool) {
        let format =
            fullRange
            ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        let bufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(format),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        let poolAttributes: [String: Any] = [kCVPixelBufferPoolMinimumBufferCountKey as String: 4]

        var createdPool: CVPixelBufferPool?
        guard
            CVPixelBufferPoolCreate(
                kCFAllocatorDefault, poolAttributes as CFDictionary, bufferAttributes as CFDictionary, &createdPool)
                == kCVReturnSuccess,
            let createdPool,
            let buffer = MetalZeroCopy.makeBuffer(pool: createdPool),
            let yMetal = MetalZeroCopy.planeTexture(device: device, buffer: buffer, plane: 0),
            let uvMetal = MetalZeroCopy.planeTexture(device: device, buffer: buffer, plane: 1),
            let yTexture = MetalTexture(device: device, texture: yMetal),
            let uvTexture = MetalTexture(device: device, texture: uvMetal)
        else {
            return nil
        }

        self.device = device
        self.pool = createdPool
        self.yTexture = yTexture
        self.uvTexture = uvTexture
    }

    private static func makeBuffer(pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let auxiliary: [String: Any] = [kCVPixelBufferPoolAllocationThresholdKey as String: 12]

        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
            kCFAllocatorDefault, pool, auxiliary as CFDictionary, &buffer)

        return status == kCVReturnSuccess ? buffer : nil
    }

    private static func planeTexture(device: MetalDevice, buffer: CVPixelBuffer, plane: Int) -> MTLTexture? {
        guard let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else {
            return nil
        }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: plane == 0 ? .r8Unorm : .rg8Unorm,
            width: CVPixelBufferGetWidthOfPlane(buffer, plane),
            height: CVPixelBufferGetHeightOfPlane(buffer, plane),
            mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead, .pixelFormatView]

        return device.device.makeTexture(descriptor: descriptor, iosurface: surface, plane: plane)
    }

    func acquire() -> CVPixelBuffer? {
        guard
            let buffer = MetalZeroCopy.makeBuffer(pool: pool),
            let yMetal = MetalZeroCopy.planeTexture(device: device, buffer: buffer, plane: 0),
            let uvMetal = MetalZeroCopy.planeTexture(device: device, buffer: buffer, plane: 1)
        else {
            return nil
        }

        yTexture.texture = yMetal
        yTexture.updateSRGBView()
        uvTexture.texture = uvMetal
        uvTexture.updateSRGBView()

        return buffer
    }

    func waitForGPU() {
        device.finishPendingCommands()

        guard let buffer = device.commandQueue.makeCommandBuffer() else {
            return
        }

        buffer.commit()
        buffer.waitUntilCompleted()
    }
}

@_cdecl("device_zerocopy_create")
public func device_zerocopy_create(device: UnsafeRawPointer, width: UInt32, height: UInt32, fullRange: Bool)
    -> UnsafeMutableRawPointer?
{
    let device: MetalDevice = unretained(device)

    guard let zeroCopy = MetalZeroCopy(device: device, width: Int(width), height: Int(height), fullRange: fullRange)
    else {
        return nil
    }

    return Unmanaged.passRetained(zeroCopy).toOpaque()
}

@_cdecl("device_zerocopy_destroy")
public func device_zerocopy_destroy(zerocopy: UnsafeRawPointer) {
    let _ = retained(zerocopy) as MetalZeroCopy
}

@_cdecl("device_zerocopy_get_texture")
public func device_zerocopy_get_texture(zerocopy: UnsafeRawPointer, plane: UInt32) -> OpaquePointer? {
    let zeroCopy: MetalZeroCopy = unretained(zerocopy)

    return plane == 0 ? zeroCopy.yTexture.getRetained() : zeroCopy.uvTexture.getRetained()
}

@_cdecl("device_zerocopy_acquire")
public func device_zerocopy_acquire(zerocopy: UnsafeRawPointer) -> UnsafeMutableRawPointer? {
    let zeroCopy: MetalZeroCopy = unretained(zerocopy)

    guard let buffer = zeroCopy.acquire() else {
        return nil
    }

    return Unmanaged.passRetained(buffer).toOpaque()
}

@_cdecl("device_zerocopy_wait")
public func device_zerocopy_wait(zerocopy: UnsafeRawPointer) {
    let zeroCopy: MetalZeroCopy = unretained(zerocopy)

    zeroCopy.waitForGPU()
}

@_cdecl("device_zerocopy_get_data")
public func device_zerocopy_get_data(
    pixelBuffer: UnsafeRawPointer, data: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    linesize: UnsafeMutablePointer<UInt32>
) -> Bool {
    let buffer = Unmanaged<CVPixelBuffer>.fromOpaque(pixelBuffer).takeUnretainedValue()

    guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
        return false
    }

    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

    for plane in 0..<2 {
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else {
            return false
        }

        data[plane] = base
        linesize[plane] = UInt32(CVPixelBufferGetBytesPerRowOfPlane(buffer, plane))
    }

    return true
}
