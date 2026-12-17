//
//  Renderer.swift
//  VrrDemo
//
//  Created by 吳文元 on 2026/12/17.
//

// Renderer that drives its own render thread so frames can be presented at arbitrary
// (non display-link aligned) intervals — this is what lets a VRR / Adaptive-Sync display
// actually change its refresh rate to follow the app.
//
// Two submission paths are provided so display-pipeline issues can be bisected:
//  * Metal 4: MTL4CommandQueue + waitForDrawable/signalDrawable + drawable.present()
//  * Metal 3: MTLCommandQueue + MTLCommandBuffer.present(_:)

import Metal
import MetalKit
import QuartzCore
import simd
import os

nonisolated let maxBuffersInFlight = 3

nonisolated enum RendererError: Error {
    case badVertexDescriptor
    case resourceCreationFailed(String)
}

nonisolated final class Renderer: @unchecked Sendable {
    // All mutable state below is only touched by the render thread after `start()`,
    // except where it is guarded by a lock.

    let device: MTLDevice
    let metalLayer: CAMetalLayer
    let pacing: FramePacingState

    /// Metal 4 submission objects; nil when launched with `-metal4 NO`.
    private struct Metal4Context {
        let commandQueue: MTL4CommandQueue
        let commandBuffer: MTL4CommandBuffer
        let commandAllocators: [MTL4CommandAllocator]
        let residencySet: MTLResidencySet
        let vertexArgumentTable: MTL4ArgumentTable
        let fragmentArgumentTable: MTL4ArgumentTable
        let pipelineState: MTLRenderPipelineState
        let overlayPipelineState: MTLRenderPipelineState
        let overlayVertexArgumentTable: MTL4ArgumentTable
        let overlayFragmentArgumentTable: MTL4ArgumentTable
    }
    private let mtl4: Metal4Context?
    let options: LaunchOptions

    // Metal 3 submission objects.
    private let legacyQueue: MTLCommandQueue
    private let legacyPipelineState: MTLRenderPipelineState
    private let legacyOverlayPipelineState: MTLRenderPipelineState

    // Status overlay drawn into the frame itself (used in full screen instead of the SwiftUI HUD,
    // because an updating overlay layer above a direct-to-display Metal layer hangs the display driver).
    static let overlayWidth = 1200
    static let overlayHeight = 200
    private struct OverlayState {
        var version = 0
        var pixels: [UInt8]?
    }
    private let overlayState = OSAllocatedUnfairLock(initialState: OverlayState())
    private let overlayTextures: [MTLTexture]          // one per frame slot
    private var overlaySlotVersions = [Int](repeating: -1, count: maxBuffersInFlight)
    private let overlayDepthState: MTLDepthStencilState

    // Shared between both paths: signalled with `frameIndex` when the GPU finishes a frame.
    private let endFrameEvent: MTLSharedEvent
    private var frameIndex = 0

    private let depthState: MTLDepthStencilState
    private let colorMap: MTLTexture
    private let mesh: MTKMesh
    private var depthTexture: MTLTexture?

    // Per-frame dynamic data (one slot per frame in flight).
    private let uniformBuffer: MTLBuffer
    private let instanceBuffer: MTLBuffer
    private let alignedUniformsSize = (MemoryLayout<Uniforms>.stride + 0xFF) & -0x100
    private let instancesPerFrameSize: Int

    // Scene layout.
    private static let gridHalfExtent = 12               // 25 x 25 pillars
    private static let floatingCubeCount = 8
    private let instanceCount: Int

    private var projectionMatrix = matrix_identity_float4x4

    // Thread control.
    private let running = OSAllocatedUnfairLock(initialState: false)
    private let pendingDrawableSize = OSAllocatedUnfairLock<CGSize?>(initialState: nil)
    private var renderThread: Thread?
    private var appliedDisplaySync: Bool

    @MainActor
    init(device: MTLDevice, layer: CAMetalLayer, pacing: FramePacingState, options: LaunchOptions) throws {
        self.device = device
        self.metalLayer = layer
        self.pacing = pacing
        self.options = options

        layer.device = device
        switch options.pixelFormat {
        case .srgb:
            layer.pixelFormat = .bgra8Unorm_srgb
        case .unorm:
            layer.pixelFormat = .bgra8Unorm
            layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        }
        layer.framebufferOnly = true
        // Only touch displaySyncEnabled when the user changes it from the system default.
        appliedDisplaySync = layer.displaySyncEnabled

        guard let legacyQueue = device.makeCommandQueue(maxCommandBufferCount: maxBuffersInFlight + 1) else {
            throw RendererError.resourceCreationFailed("command queue")
        }
        self.legacyQueue = legacyQueue

        guard let event = device.makeSharedEvent() else {
            throw RendererError.resourceCreationFailed("shared event")
        }
        self.endFrameEvent = event
        frameIndex = maxBuffersInFlight
        endFrameEvent.signaledValue = UInt64(frameIndex - 1)

        instanceCount = (Self.gridHalfExtent * 2 + 1) * (Self.gridHalfExtent * 2 + 1) + Self.floatingCubeCount + 1
        instancesPerFrameSize = (MemoryLayout<InstanceData>.stride * instanceCount + 0xFF) & -0x100

        guard let uniformBuffer = device.makeBuffer(length: alignedUniformsSize * maxBuffersInFlight,
                                                    options: .storageModeShared),
              let instanceBuffer = device.makeBuffer(length: instancesPerFrameSize * maxBuffersInFlight,
                                                     options: .storageModeShared) else {
            throw RendererError.resourceCreationFailed("dynamic buffers")
        }
        uniformBuffer.label = "Uniforms"
        instanceBuffer.label = "Instances"
        self.uniformBuffer = uniformBuffer
        self.instanceBuffer = instanceBuffer

        let vertexDescriptor = Renderer.buildMetalVertexDescriptor()
        legacyPipelineState = try Renderer.buildLegacyRenderPipeline(device: device,
                                                                     colorPixelFormat: layer.pixelFormat,
                                                                     vertexDescriptor: vertexDescriptor)
        legacyOverlayPipelineState = try Renderer.buildLegacyOverlayPipeline(device: device,
                                                                             colorPixelFormat: layer.pixelFormat)

        let depthStateDescriptor = MTLDepthStencilDescriptor()
        depthStateDescriptor.depthCompareFunction = .less
        depthStateDescriptor.isDepthWriteEnabled = true
        let overlayDepthDescriptor = MTLDepthStencilDescriptor()
        overlayDepthDescriptor.depthCompareFunction = .always
        overlayDepthDescriptor.isDepthWriteEnabled = false
        guard let depthState = device.makeDepthStencilState(descriptor: depthStateDescriptor),
              let overlayDepthState = device.makeDepthStencilState(descriptor: overlayDepthDescriptor) else {
            throw RendererError.resourceCreationFailed("depth state")
        }
        self.depthState = depthState
        self.overlayDepthState = overlayDepthState

        // Overlay textures match the drawable's encoding so blending happens in the same space.
        let overlayDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: layer.pixelFormat == .bgra8Unorm_srgb ? .bgra8Unorm_srgb : .bgra8Unorm,
            width: Self.overlayWidth,
            height: Self.overlayHeight,
            mipmapped: false)
        overlayDescriptor.usage = .shaderRead
        overlayDescriptor.storageMode = .shared
        overlayTextures = try (0..<maxBuffersInFlight).map { index in
            guard let texture = device.makeTexture(descriptor: overlayDescriptor) else {
                throw RendererError.resourceCreationFailed("overlay texture")
            }
            texture.label = "Overlay \(index)"
            return texture
        }

        mesh = try Renderer.buildMesh(device: device, vertexDescriptor: vertexDescriptor)
        colorMap = try Renderer.loadTexture(device: device, textureName: "ColorMap")

        if options.metal4 {
            guard let queue = device.makeMTL4CommandQueue(),
                  let commandBuffer = device.makeCommandBuffer() else {
                throw RendererError.resourceCreationFailed("Metal 4 command queue")
            }
            let allocators = try (0..<maxBuffersInFlight).map { _ in
                guard let allocator = device.makeCommandAllocator() else {
                    throw RendererError.resourceCreationFailed("command allocator")
                }
                return allocator
            }

            let argTableDesc = MTL4ArgumentTableDescriptor()
            argTableDesc.maxBufferBindCount = 4
            let vertexArgumentTable = try device.makeArgumentTable(descriptor: argTableDesc)
            argTableDesc.maxTextureBindCount = 1
            let fragmentArgumentTable = try device.makeArgumentTable(descriptor: argTableDesc)

            let pipelineState = try Renderer.buildRenderPipeline(device: device,
                                                                 colorPixelFormat: layer.pixelFormat,
                                                                 vertexDescriptor: vertexDescriptor)
            let overlayPipelineState = try Renderer.buildOverlayPipeline(device: device,
                                                                         colorPixelFormat: layer.pixelFormat)

            let overlayTableDesc = MTL4ArgumentTableDescriptor()
            overlayTableDesc.maxBufferBindCount = BufferIndex.uniforms.rawValue + 1
            let overlayVertexArgumentTable = try device.makeArgumentTable(descriptor: overlayTableDesc)
            overlayTableDesc.maxTextureBindCount = 1
            let overlayFragmentArgumentTable = try device.makeArgumentTable(descriptor: overlayTableDesc)

            let residencySetDesc = MTLResidencySetDescriptor()
            residencySetDesc.initialCapacity = mesh.vertexBuffers.count + mesh.submeshes.count + 8
            let residencySet = try device.makeResidencySet(descriptor: residencySetDesc)
            residencySet.addAllocations(mesh.vertexBuffers.map { $0.buffer })
            residencySet.addAllocations(mesh.submeshes.map { $0.indexBuffer.buffer })
            residencySet.addAllocations([colorMap, uniformBuffer, instanceBuffer])
            residencySet.addAllocations(overlayTextures)
            residencySet.commit()
            queue.addResidencySet(residencySet)
            // Metal 4-only layer feature: the drawables' residency set.
            queue.addResidencySet(layer.residencySet)

            mtl4 = Metal4Context(commandQueue: queue,
                                 commandBuffer: commandBuffer,
                                 commandAllocators: allocators,
                                 residencySet: residencySet,
                                 vertexArgumentTable: vertexArgumentTable,
                                 fragmentArgumentTable: fragmentArgumentTable,
                                 pipelineState: pipelineState,
                                 overlayPipelineState: overlayPipelineState,
                                 overlayVertexArgumentTable: overlayVertexArgumentTable,
                                 overlayFragmentArgumentTable: overlayFragmentArgumentTable)
        } else {
            mtl4 = nil
        }
    }

    // MARK: - Thread control

    /// Starts rendering. With `ownThread` a dedicated, CPU-paced render thread is spawned;
    /// otherwise the caller drives frames by calling `renderTick(paced: false)` (e.g. from a display link).
    func start(ownThread: Bool = true) {
        let alreadyRunning = running.withLock { value -> Bool in
            defer { value = true }
            return value
        }
        guard !alreadyRunning else { return }

        let now = CACurrentMediaTime()
        loopStartTime = now
        nextDeadline = now
        lastFrameStart = now
        guard ownThread else { return }

        let thread = Thread { [self] in
            self.renderLoop()
        }
        thread.name = "VrrDemo.RenderThread"
        thread.qualityOfService = .userInteractive
        renderThread = thread
        thread.start()
    }

    func stop() {
        running.withLock { $0 = false }
    }

    /// Queues a layer resize to be applied on the render thread (used when
    /// "resize on main thread" is off; otherwise the view sets `drawableSize` itself).
    /// Supplies the status overlay bitmap (BGRA, premultiplied, `overlayWidth` x `overlayHeight`,
    /// top row first). Pass nil to stop drawing the overlay. Callable from any thread.
    func setOverlay(pixels: [UInt8]?) {
        precondition(pixels == nil || pixels?.count == Self.overlayWidth * Self.overlayHeight * 4)
        overlayState.withLock { state in
            state.version += 1
            state.pixels = pixels
        }
    }

    func setDrawableSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        pendingDrawableSize.withLock { $0 = size }
    }

    // MARK: - Render loop

    // Loop state, owned by whichever single thread drives frames.
    private var loopStartTime: CFTimeInterval = 0
    private var nextDeadline: CFTimeInterval = 0
    private var lastFrameStart: CFTimeInterval = 0
    private var cameraAngle: Double = 0

    private func renderLoop() {
        while running.withLock({ $0 }) {
            autoreleasepool {
                renderTick(paced: true)
            }
        }
    }

    /// Renders one frame. When `paced` is true the CPU sleeps until the next frame deadline
    /// (render-thread driver); otherwise the caller (a display link) owns the timing.
    func renderTick(paced: Bool) {
        guard running.withLock({ $0 }) else { return }

        let settings = pacing.settings
        applyLayerSettings(settings)

        // --- Frame pacing -------------------------------------------------------
        let now = CACurrentMediaTime()
        let targetFPS = paced ? FramePacingState.targetFPS(for: settings, at: now - loopStartTime) : 0
        let interval = targetFPS > 0 ? 1.0 / targetFPS : 0

        if interval > 0 {
            nextDeadline += interval
            // If we fell more than a frame behind (heavy frame, window occluded, ...),
            // re-anchor instead of trying to catch up with a burst of frames.
            if nextDeadline < now - interval {
                nextDeadline = now
            }
            if nextDeadline > now {
                Self.wait(until: nextDeadline)
            }
        } else {
            nextDeadline = now
        }

        let frameStart = CACurrentMediaTime()
        let dt = min(frameStart - lastFrameStart, 0.25)
        lastFrameStart = frameStart
        cameraAngle += dt * settings.cameraSpeed

        // Optional synthetic load, useful to push the frame rate below the VRR window (LFC testing).
        if settings.extraWorkMS > 0 {
            let busyUntil = frameStart + settings.extraWorkMS / 1000
            while CACurrentMediaTime() < busyUntil {}
        }

        pacing.updateStats { stats in
            stats.appendCPU(dt * 1000)
            stats.currentTargetFPS = targetFPS
        }

        renderFrame(time: frameStart - loopStartTime,
                    cameraAngle: cameraAngle,
                    presentInterval: interval,
                    settings: settings)
    }

    /// Sleeps the thread until the given `CACurrentMediaTime()` timestamp using the precise Mach clock.
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    private static func wait(until seconds: CFTimeInterval) {
        let nanos = seconds * 1_000_000_000
        let ticks = nanos * Double(timebase.denom) / Double(timebase.numer)
        mach_wait_until(UInt64(ticks))
    }

    private func applyLayerSettings(_ settings: PacingSettings) {
        let newSize = pendingDrawableSize.withLock { value -> CGSize? in
            defer { value = nil }
            return value
        }
        let syncChanged = appliedDisplaySync != settings.displaySyncEnabled
        guard newSize != nil || syncChanged else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if syncChanged {
            metalLayer.displaySyncEnabled = settings.displaySyncEnabled
            appliedDisplaySync = settings.displaySyncEnabled
        }
        if let newSize {
            metalLayer.drawableSize = newSize
        }
        CATransaction.commit()
    }

    /// Recreates the depth buffer to match the drawable we actually received, so the
    /// attachments can never mismatch regardless of which thread resized the layer.
    private func ensureDepthTexture(width: Int, height: Int) {
        if let depthTexture, depthTexture.width == width, depthTexture.height == height { return }

        // Make sure the GPU is done with the old depth texture before we drop it.
        endFrameEvent.wait(untilSignaledValue: UInt64(frameIndex - 1), timeoutMS: 1000)

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float,
                                                            width: width,
                                                            height: height,
                                                            mipmapped: false)
        desc.usage = .renderTarget
        desc.storageMode = .private
        guard let texture = device.makeTexture(descriptor: desc) else { return }
        texture.label = "Depth"

        if let residencySet = mtl4?.residencySet {
            if let old = depthTexture {
                residencySet.removeAllocation(old)
            }
            residencySet.addAllocation(texture)
            residencySet.commit()
        }
        depthTexture = texture

        projectionMatrix = matrix_perspective_right_hand(fovyRadians: radians_from_degrees(65),
                                                         aspectRatio: Float(width) / Float(height),
                                                         nearZ: 0.1,
                                                         farZ: 300)
        let size = CGSize(width: width, height: height)
        pacing.updateStats { $0.drawableSize = size }
    }

    // MARK: - Frame

    private func renderFrame(time: Double, cameraAngle: Double, presentInterval: Double, settings: PacingSettings) {
        guard let drawable = metalLayer.nextDrawable() else { return }

        ensureDepthTexture(width: drawable.texture.width, height: drawable.texture.height)
        guard let depthTexture else { return }

        // Wait for the GPU to release the slot we are about to overwrite.
        let previousValueToWaitFor = UInt64(frameIndex - maxBuffersInFlight)
        while !endFrameEvent.wait(untilSignaledValue: previousValueToWaitFor, timeoutMS: 100) {
            if !running.withLock({ $0 }) { return }
        }

        let slot = frameIndex % maxBuffersInFlight
        let uniformOffset = alignedUniformsSize * slot
        let instanceOffset = instancesPerFrameSize * slot

        updateScene(time: Float(time),
                    cameraAngle: Float(cameraAngle),
                    uniformOffset: uniformOffset,
                    instanceOffset: instanceOffset)

        // Record when each frame actually hit the glass; this is what VRR QA cares about.
        // Optional: it relies on per-frame presentation feedback from the display driver.
        let pacing = self.pacing
        if settings.presentedHandler {
            drawable.addPresentedHandler { presented in
                let presentedTime = presented.presentedTime
                pacing.updateStats { stats in
                    if presentedTime == 0 {
                        stats.framesDropped += 1
                        return
                    }
                    if stats.lastPresentedTime > 0 {
                        stats.appendPresented((presentedTime - stats.lastPresentedTime) * 1000)
                    }
                    stats.lastPresentedTime = presentedTime
                    stats.framesRendered += 1
                }
            }
        } else {
            pacing.updateStats { $0.framesRendered += 1 }
        }

        let minimumDuration = settings.presentAfterMinimumDuration && presentInterval > 0 ? presentInterval : nil
        let overlayTexture = prepareOverlay(slot: slot, uniformOffset: uniformOffset,
                                            drawableWidth: drawable.texture.width,
                                            drawableHeight: drawable.texture.height)

        if settings.submissionAPI == .metal4, let mtl4 {
            submitMetal4(mtl4, drawable: drawable, depthTexture: depthTexture, slot: slot,
                         uniformOffset: uniformOffset, instanceOffset: instanceOffset,
                         overlayTexture: overlayTexture, minimumDuration: minimumDuration)
        } else {
            submitMetal3(drawable: drawable, depthTexture: depthTexture,
                         uniformOffset: uniformOffset, instanceOffset: instanceOffset,
                         overlayTexture: overlayTexture, minimumDuration: minimumDuration)
        }
        frameIndex += 1
    }

    private func configure(_ attachments: (color: MTLRenderPassColorAttachmentDescriptor,
                                           depth: MTLRenderPassDepthAttachmentDescriptor),
                           drawable: CAMetalDrawable, depthTexture: MTLTexture) {
        attachments.color.texture = drawable.texture
        attachments.color.loadAction = .clear
        attachments.color.storeAction = .store
        // Same as the shader's fog colour; pre-encoded when the target isn't an _srgb format.
        attachments.color.clearColor = options.pixelFormat == .unorm
            ? MTLClearColor(red: 0.248, green: 0.270, blue: 0.330, alpha: 1)
            : MTLClearColor(red: 0.05, green: 0.06, blue: 0.09, alpha: 1)
        attachments.depth.texture = depthTexture
        attachments.depth.loadAction = .clear
        attachments.depth.storeAction = .dontCare
        attachments.depth.clearDepth = 1
    }

    /// Uploads the latest overlay bitmap into this slot's texture (the slot is already free on the GPU)
    /// and positions it in the top-left corner at 1:1 pixel scale. Returns nil when no overlay is set.
    private func prepareOverlay(slot: Int, uniformOffset: Int, drawableWidth: Int, drawableHeight: Int) -> MTLTexture? {
        let (version, pixels) = overlayState.withLock { ($0.version, $0.pixels) }
        guard let pixels else { return nil }

        let texture = overlayTextures[slot]
        if overlaySlotVersions[slot] != version {
            pixels.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return }
                texture.replace(region: MTLRegionMake2D(0, 0, Self.overlayWidth, Self.overlayHeight),
                                mipmapLevel: 0,
                                withBytes: base,
                                bytesPerRow: Self.overlayWidth * 4)
            }
            overlaySlotVersions[slot] = version
        }

        let w = Float(drawableWidth), h = Float(drawableHeight)
        let margin: Float = 24
        let left = -1 + 2 * margin / w
        let top = 1 - 2 * margin / h
        let uniforms = (uniformBuffer.contents() + uniformOffset).bindMemory(to: Uniforms.self, capacity: 1)
        uniforms.pointee.overlayRect = SIMD4<Float>(left, top,
                                                    left + 2 * Float(Self.overlayWidth) / w,
                                                    top - 2 * Float(Self.overlayHeight) / h)
        return texture
    }

    /// Metal 4 path: explicit drawable synchronisation on the MTL4CommandQueue.
    private func submitMetal4(_ context: Metal4Context, drawable: CAMetalDrawable, depthTexture: MTLTexture, slot: Int,
                              uniformOffset: Int, instanceOffset: Int, overlayTexture: MTLTexture?,
                              minimumDuration: Double?) {
        let commandQueue = context.commandQueue
        let commandBuffer = context.commandBuffer
        let vertexArgumentTable = context.vertexArgumentTable
        let fragmentArgumentTable = context.fragmentArgumentTable
        let pipelineState = context.pipelineState

        let allocator = context.commandAllocators[slot]
        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)

        let passDescriptor = MTL4RenderPassDescriptor()
        configure((passDescriptor.colorAttachments[0], passDescriptor.depthAttachment),
                  drawable: drawable, depthTexture: depthTexture)

        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) {
            encoder.label = "Scene (Metal 4)"
            encoder.setCullMode(.back)
            encoder.setFrontFacing(.counterClockwise)
            encoder.setRenderPipelineState(pipelineState)
            encoder.setDepthStencilState(depthState)
            encoder.setArgumentTable(vertexArgumentTable, stages: .vertex)
            encoder.setArgumentTable(fragmentArgumentTable, stages: .fragment)

            let uniformAddress = uniformBuffer.gpuAddress + UInt64(uniformOffset)
            vertexArgumentTable.setAddress(uniformAddress, index: BufferIndex.uniforms.rawValue)
            vertexArgumentTable.setAddress(instanceBuffer.gpuAddress + UInt64(instanceOffset),
                                           index: BufferIndex.instances.rawValue)
            fragmentArgumentTable.setAddress(uniformAddress, index: BufferIndex.uniforms.rawValue)
            fragmentArgumentTable.setTexture(colorMap.gpuResourceID, index: TextureIndex.color.rawValue)

            for (index, element) in mesh.vertexDescriptor.layouts.enumerated() {
                guard let layout = element as? MDLVertexBufferLayout, layout.stride != 0 else { continue }
                let buffer = mesh.vertexBuffers[index]
                vertexArgumentTable.setAddress(buffer.buffer.gpuAddress + UInt64(buffer.offset), index: index)
            }

            for submesh in mesh.submeshes {
                encoder.drawIndexedPrimitives(primitiveType: submesh.primitiveType,
                                              indexCount: submesh.indexCount,
                                              indexType: submesh.indexType,
                                              indexBuffer: submesh.indexBuffer.buffer.gpuAddress + UInt64(submesh.indexBuffer.offset),
                                              indexBufferLength: submesh.indexBuffer.buffer.length - submesh.indexBuffer.offset,
                                              instanceCount: instanceCount)
            }

            if let overlayTexture {
                encoder.setRenderPipelineState(context.overlayPipelineState)
                encoder.setDepthStencilState(overlayDepthState)
                encoder.setCullMode(.none)
                encoder.setArgumentTable(context.overlayVertexArgumentTable, stages: .vertex)
                encoder.setArgumentTable(context.overlayFragmentArgumentTable, stages: .fragment)
                context.overlayVertexArgumentTable.setAddress(uniformAddress, index: BufferIndex.uniforms.rawValue)
                context.overlayFragmentArgumentTable.setTexture(overlayTexture.gpuResourceID,
                                                                index: TextureIndex.color.rawValue)
                encoder.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
            encoder.endEncoding()
        }
        commandBuffer.endCommandBuffer()

        commandQueue.waitForDrawable(drawable)
        commandQueue.commit([commandBuffer])
        commandQueue.signalDrawable(drawable)
        commandQueue.signalEvent(endFrameEvent, value: UInt64(frameIndex))

        if let minimumDuration {
            drawable.present(afterMinimumDuration: minimumDuration)
        } else {
            drawable.present()
        }
    }

    /// Metal 3 path: classic command buffer that schedules the present itself.
    private func submitMetal3(drawable: CAMetalDrawable, depthTexture: MTLTexture,
                              uniformOffset: Int, instanceOffset: Int, overlayTexture: MTLTexture?,
                              minimumDuration: Double?) {
        guard let commandBuffer = legacyQueue.makeCommandBuffer() else { return }
        commandBuffer.label = "Frame (Metal 3)"

        let passDescriptor = MTLRenderPassDescriptor()
        configure((passDescriptor.colorAttachments[0], passDescriptor.depthAttachment),
                  drawable: drawable, depthTexture: depthTexture)

        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) {
            encoder.label = "Scene (Metal 3)"
            encoder.setCullMode(.back)
            encoder.setFrontFacing(.counterClockwise)
            encoder.setRenderPipelineState(legacyPipelineState)
            encoder.setDepthStencilState(depthState)
            encoder.setVertexBuffer(uniformBuffer, offset: uniformOffset, index: BufferIndex.uniforms.rawValue)
            encoder.setVertexBuffer(instanceBuffer, offset: instanceOffset, index: BufferIndex.instances.rawValue)
            encoder.setFragmentBuffer(uniformBuffer, offset: uniformOffset, index: BufferIndex.uniforms.rawValue)
            encoder.setFragmentTexture(colorMap, index: TextureIndex.color.rawValue)

            for (index, element) in mesh.vertexDescriptor.layouts.enumerated() {
                guard let layout = element as? MDLVertexBufferLayout, layout.stride != 0 else { continue }
                let buffer = mesh.vertexBuffers[index]
                encoder.setVertexBuffer(buffer.buffer, offset: buffer.offset, index: index)
            }

            for submesh in mesh.submeshes {
                encoder.drawIndexedPrimitives(type: submesh.primitiveType,
                                              indexCount: submesh.indexCount,
                                              indexType: submesh.indexType,
                                              indexBuffer: submesh.indexBuffer.buffer,
                                              indexBufferOffset: submesh.indexBuffer.offset,
                                              instanceCount: instanceCount)
            }

            if let overlayTexture {
                encoder.setRenderPipelineState(legacyOverlayPipelineState)
                encoder.setDepthStencilState(overlayDepthState)
                encoder.setCullMode(.none)
                encoder.setVertexBuffer(uniformBuffer, offset: uniformOffset, index: BufferIndex.uniforms.rawValue)
                encoder.setFragmentTexture(overlayTexture, index: TextureIndex.color.rawValue)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
            encoder.endEncoding()
        }

        commandBuffer.encodeSignalEvent(endFrameEvent, value: UInt64(frameIndex))
        if let minimumDuration {
            commandBuffer.present(drawable, afterMinimumDuration: minimumDuration)
        } else {
            commandBuffer.present(drawable)
        }
        commandBuffer.commit()
    }

    private func updateScene(time: Float, cameraAngle: Float, uniformOffset: Int, instanceOffset: Int) {
        // Camera: orbit around the field with a gentle radius / height wobble.
        let radius: Float = 26 + 6 * sin(cameraAngle * 0.7)
        let height: Float = 9 + 4 * sin(cameraAngle * 1.3)
        let eye = SIMD3<Float>(radius * cos(cameraAngle), height, radius * sin(cameraAngle))
        let target = SIMD3<Float>(0, 2, 0)
        let viewMatrix = matrix_look_at_right_hand(eye: eye, target: target, up: SIMD3<Float>(0, 1, 0))

        let uniforms = (uniformBuffer.contents() + uniformOffset).bindMemory(to: Uniforms.self, capacity: 1)
        uniforms.pointee.projectionMatrix = projectionMatrix
        uniforms.pointee.viewMatrix = viewMatrix
        uniforms.pointee.lightDirection = SIMD4<Float>(normalize(SIMD3<Float>(0.4, 1.0, 0.3)), 0)
        uniforms.pointee.cameraPosition = SIMD4<Float>(eye, 1)
        uniforms.pointee.outputParams = SIMD4<Float>(options.pixelFormat == .unorm ? 1 : 0, 0, 0, 0)

        let instances = (instanceBuffer.contents() + instanceOffset).bindMemory(to: InstanceData.self,
                                                                                capacity: instanceCount)
        var i = 0

        // Ground plane.
        instances[i] = InstanceData(modelMatrix: matrix4x4_translation(0, -0.1, 0) * matrix4x4_scale(200, 0.2, 200),
                                    color: SIMD4<Float>(0.18, 0.19, 0.22, 1))
        i += 1

        // Field of animated pillars — lots of vertical edges make judder/tearing easy to spot.
        let n = Self.gridHalfExtent
        let spacing: Float = 2.0
        for gz in -n...n {
            for gx in -n...n {
                let x = Float(gx) * spacing
                let z = Float(gz) * spacing
                let wave = sin(x * 0.35 + time * 1.6) * cos(z * 0.3 + time * 1.1)
                let h = max(0.3, 2.2 + 1.8 * wave)
                let model = matrix4x4_translation(x, h * 0.5, z) * matrix4x4_scale(1.4, h, 1.4)
                let hue = Float(gx + gz + 2 * n) / Float(4 * n)
                instances[i] = InstanceData(modelMatrix: model, color: palette(hue))
                i += 1
            }
        }

        // Floating cubes spinning around the centre.
        for c in 0..<Self.floatingCubeCount {
            let phase = Float(c) / Float(Self.floatingCubeCount) * 2 * .pi
            let angle = phase + time * 0.8
            let pos = SIMD3<Float>(8 * cos(angle), 8 + 1.5 * sin(time * 2 + phase), 8 * sin(angle))
            let rotation = matrix4x4_rotation(radians: time * 2 + phase, axis: SIMD3<Float>(1, 1, 0))
            let model = matrix4x4_translation(pos.x, pos.y, pos.z) * rotation * matrix4x4_scale(1.6, 1.6, 1.6)
            instances[i] = InstanceData(modelMatrix: model, color: SIMD4<Float>(1, 1, 1, 1))
            i += 1
        }
    }

    /// Smooth cosine colour palette.
    private func palette(_ t: Float) -> SIMD4<Float> {
        let r = 0.5 + 0.5 * cos(2 * .pi * (t + 0.00))
        let g = 0.5 + 0.5 * cos(2 * .pi * (t + 0.33))
        let b = 0.5 + 0.5 * cos(2 * .pi * (t + 0.67))
        return SIMD4<Float>(r, g, b, 1)
    }

    // MARK: - Resource creation

    class func buildMetalVertexDescriptor() -> MTLVertexDescriptor {
        let descriptor = MTLVertexDescriptor()

        descriptor.attributes[VertexAttribute.position.rawValue].format = .float3
        descriptor.attributes[VertexAttribute.position.rawValue].offset = 0
        descriptor.attributes[VertexAttribute.position.rawValue].bufferIndex = BufferIndex.meshPositions.rawValue

        descriptor.attributes[VertexAttribute.texcoord.rawValue].format = .float2
        descriptor.attributes[VertexAttribute.texcoord.rawValue].offset = 0
        descriptor.attributes[VertexAttribute.texcoord.rawValue].bufferIndex = BufferIndex.meshGenerics.rawValue

        descriptor.attributes[VertexAttribute.normal.rawValue].format = .float3
        descriptor.attributes[VertexAttribute.normal.rawValue].offset = 8
        descriptor.attributes[VertexAttribute.normal.rawValue].bufferIndex = BufferIndex.meshGenerics.rawValue

        descriptor.layouts[BufferIndex.meshPositions.rawValue].stride = 12
        descriptor.layouts[BufferIndex.meshPositions.rawValue].stepRate = 1
        descriptor.layouts[BufferIndex.meshPositions.rawValue].stepFunction = .perVertex

        descriptor.layouts[BufferIndex.meshGenerics.rawValue].stride = 20
        descriptor.layouts[BufferIndex.meshGenerics.rawValue].stepRate = 1
        descriptor.layouts[BufferIndex.meshGenerics.rawValue].stepFunction = .perVertex

        return descriptor
    }

    class func buildRenderPipeline(device: MTLDevice,
                                   colorPixelFormat: MTLPixelFormat,
                                   vertexDescriptor: MTLVertexDescriptor) throws -> MTLRenderPipelineState {
        let library = device.makeDefaultLibrary()
        let compiler = try device.makeCompiler(descriptor: MTL4CompilerDescriptor())

        let vertexFunctionDescriptor = MTL4LibraryFunctionDescriptor()
        vertexFunctionDescriptor.library = library
        vertexFunctionDescriptor.name = "vertexShader"
        let fragmentFunctionDescriptor = MTL4LibraryFunctionDescriptor()
        fragmentFunctionDescriptor.library = library
        fragmentFunctionDescriptor.name = "fragmentShader"

        let pipelineDescriptor = MTL4RenderPipelineDescriptor()
        pipelineDescriptor.label = "ScenePipeline (Metal 4)"
        pipelineDescriptor.vertexFunctionDescriptor = vertexFunctionDescriptor
        pipelineDescriptor.fragmentFunctionDescriptor = fragmentFunctionDescriptor
        pipelineDescriptor.vertexDescriptor = vertexDescriptor
        pipelineDescriptor.colorAttachments[0].pixelFormat = colorPixelFormat

        return try compiler.makeRenderPipelineState(descriptor: pipelineDescriptor)
    }

    /// Configures premultiplied-alpha blending: result = src + dst * (1 - srcAlpha).
    private static func configureOverlayBlending(_ attachment: MTL4RenderPipelineColorAttachmentDescriptor) {
        attachment.blendingState = .enabled
        attachment.sourceRGBBlendFactor = .one
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
    }

    class func buildOverlayPipeline(device: MTLDevice, colorPixelFormat: MTLPixelFormat) throws -> MTLRenderPipelineState {
        let library = device.makeDefaultLibrary()
        let compiler = try device.makeCompiler(descriptor: MTL4CompilerDescriptor())

        let vertexFunctionDescriptor = MTL4LibraryFunctionDescriptor()
        vertexFunctionDescriptor.library = library
        vertexFunctionDescriptor.name = "overlayVertex"
        let fragmentFunctionDescriptor = MTL4LibraryFunctionDescriptor()
        fragmentFunctionDescriptor.library = library
        fragmentFunctionDescriptor.name = "overlayFragment"

        let pipelineDescriptor = MTL4RenderPipelineDescriptor()
        pipelineDescriptor.label = "OverlayPipeline (Metal 4)"
        pipelineDescriptor.vertexFunctionDescriptor = vertexFunctionDescriptor
        pipelineDescriptor.fragmentFunctionDescriptor = fragmentFunctionDescriptor
        pipelineDescriptor.colorAttachments[0].pixelFormat = colorPixelFormat
        configureOverlayBlending(pipelineDescriptor.colorAttachments[0])

        return try compiler.makeRenderPipelineState(descriptor: pipelineDescriptor)
    }

    class func buildLegacyOverlayPipeline(device: MTLDevice, colorPixelFormat: MTLPixelFormat) throws -> MTLRenderPipelineState {
        guard let library = device.makeDefaultLibrary() else {
            throw RendererError.resourceCreationFailed("default library")
        }
        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.label = "OverlayPipeline (Metal 3)"
        pipelineDescriptor.vertexFunction = library.makeFunction(name: "overlayVertex")
        pipelineDescriptor.fragmentFunction = library.makeFunction(name: "overlayFragment")
        pipelineDescriptor.depthAttachmentPixelFormat = .depth32Float
        let attachment = pipelineDescriptor.colorAttachments[0]!
        attachment.pixelFormat = colorPixelFormat
        attachment.isBlendingEnabled = true
        attachment.sourceRGBBlendFactor = .one
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try device.makeRenderPipelineState(descriptor: pipelineDescriptor)
    }

    class func buildLegacyRenderPipeline(device: MTLDevice,
                                         colorPixelFormat: MTLPixelFormat,
                                         vertexDescriptor: MTLVertexDescriptor) throws -> MTLRenderPipelineState {
        guard let library = device.makeDefaultLibrary() else {
            throw RendererError.resourceCreationFailed("default library")
        }
        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.label = "ScenePipeline (Metal 3)"
        pipelineDescriptor.vertexFunction = library.makeFunction(name: "vertexShader")
        pipelineDescriptor.fragmentFunction = library.makeFunction(name: "fragmentShader")
        pipelineDescriptor.vertexDescriptor = vertexDescriptor
        pipelineDescriptor.colorAttachments[0].pixelFormat = colorPixelFormat
        pipelineDescriptor.depthAttachmentPixelFormat = .depth32Float
        return try device.makeRenderPipelineState(descriptor: pipelineDescriptor)
    }

    class func buildMesh(device: MTLDevice, vertexDescriptor: MTLVertexDescriptor) throws -> MTKMesh {
        let allocator = MTKMeshBufferAllocator(device: device)
        let mdlMesh = MDLMesh.newBox(withDimensions: SIMD3<Float>(1, 1, 1),
                                     segments: SIMD3<UInt32>(1, 1, 1),
                                     geometryType: .triangles,
                                     inwardNormals: false,
                                     allocator: allocator)

        let mdlVertexDescriptor = MTKModelIOVertexDescriptorFromMetal(vertexDescriptor)
        guard let attributes = mdlVertexDescriptor.attributes as? [MDLVertexAttribute] else {
            throw RendererError.badVertexDescriptor
        }
        attributes[VertexAttribute.position.rawValue].name = MDLVertexAttributePosition
        attributes[VertexAttribute.texcoord.rawValue].name = MDLVertexAttributeTextureCoordinate
        attributes[VertexAttribute.normal.rawValue].name = MDLVertexAttributeNormal
        mdlMesh.vertexDescriptor = mdlVertexDescriptor

        return try MTKMesh(mesh: mdlMesh, device: device)
    }

    class func loadTexture(device: MTLDevice, textureName: String) throws -> MTLTexture {
        let textureLoader = MTKTextureLoader(device: device)
        let options: [MTKTextureLoader.Option: Any] = [
            .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
            .textureStorageMode: NSNumber(value: MTLStorageMode.private.rawValue)
        ]
        return try textureLoader.newTexture(name: textureName, scaleFactor: 1.0, bundle: nil, options: options)
    }
}

// MARK: - Matrix math

nonisolated func matrix4x4_rotation(radians: Float, axis: SIMD3<Float>) -> matrix_float4x4 {
    let unitAxis = normalize(axis)
    let ct = cosf(radians)
    let st = sinf(radians)
    let ci = 1 - ct
    let x = unitAxis.x, y = unitAxis.y, z = unitAxis.z
    return matrix_float4x4(columns: (vector_float4(    ct + x * x * ci, y * x * ci + z * st, z * x * ci - y * st, 0),
                                     vector_float4(x * y * ci - z * st,     ct + y * y * ci, z * y * ci + x * st, 0),
                                     vector_float4(x * z * ci + y * st, y * z * ci - x * st,     ct + z * z * ci, 0),
                                     vector_float4(                  0,                   0,                   0, 1)))
}

nonisolated func matrix4x4_translation(_ translationX: Float, _ translationY: Float, _ translationZ: Float) -> matrix_float4x4 {
    return matrix_float4x4(columns: (vector_float4(1, 0, 0, 0),
                                     vector_float4(0, 1, 0, 0),
                                     vector_float4(0, 0, 1, 0),
                                     vector_float4(translationX, translationY, translationZ, 1)))
}

nonisolated func matrix4x4_scale(_ sx: Float, _ sy: Float, _ sz: Float) -> matrix_float4x4 {
    return matrix_float4x4(diagonal: SIMD4<Float>(sx, sy, sz, 1))
}

nonisolated func matrix_look_at_right_hand(eye: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float>) -> matrix_float4x4 {
    let z = normalize(eye - target)
    let x = normalize(cross(up, z))
    let y = cross(z, x)
    return matrix_float4x4(columns: (vector_float4(x.x, y.x, z.x, 0),
                                     vector_float4(x.y, y.y, z.y, 0),
                                     vector_float4(x.z, y.z, z.z, 0),
                                     vector_float4(-dot(x, eye), -dot(y, eye), -dot(z, eye), 1)))
}

nonisolated func matrix_perspective_right_hand(fovyRadians fovy: Float, aspectRatio: Float, nearZ: Float, farZ: Float) -> matrix_float4x4 {
    let ys = 1 / tanf(fovy * 0.5)
    let xs = ys / aspectRatio
    let zs = farZ / (nearZ - farZ)
    return matrix_float4x4(columns: (vector_float4(xs,  0, 0,   0),
                                     vector_float4( 0, ys, 0,   0),
                                     vector_float4( 0,  0, zs, -1),
                                     vector_float4( 0,  0, zs * nearZ, 0)))
}

nonisolated func radians_from_degrees(_ degrees: Float) -> Float {
    return (degrees / 180) * .pi
}
