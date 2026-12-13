import Foundation
import CWayland
import CWlrScreencopy
import CPipeWire
import Glibc

/// Captures one complete output through zwlr_screencopy_manager_v1. This is
/// intentionally compositor-specific; the XDG Portal/PipeWire backend remains
/// available for compositors which don't expose this protocol.
final class WlrScreencopy {
    private var display: OpaquePointer?
    private var registry: OpaquePointer?
    private var output: OpaquePointer?
    private var shm: OpaquePointer?
    private var manager: OpaquePointer?
    private var frame: OpaquePointer?
    private var buffer: OpaquePointer?
    private var mapping: UnsafeMutableRawPointer?
    private var mappingSize = 0
    private var width = 0
    private var height = 0
    private var stride = 0
    private var shmFormat: UInt32 = 0
    private var ready = false
    private var failed = false
    private var yInverted = false
    private let outputIndex: Int
    private var seenOutputs = 0
    private(set) var outputCount = 0
    private(set) var outputX = 0
    private(set) var outputY = 0
    private(set) var outputTransform: Int32 = 0
    private(set) var outputScale = 1
    private(set) var outputIsActive = false

    init(outputIndex: Int = 0) throws {
        self.outputIndex = outputIndex
        guard let display = wl_display_connect(nil) else { throw CaptureError("Could not connect to Wayland for wlr-screencopy") }
        self.display = display
        guard let registry = wl_display_get_registry(display) else { throw CaptureError("Could not get screencopy registry") }
        self.registry = registry
        wl_registry_add_listener(registry, &screencopyRegistryListener, Unmanaged.passUnretained(self).toOpaque())
        guard wl_display_roundtrip(display) >= 0, output != nil, shm != nil, manager != nil else {
            throw CaptureError("Compositor must advertise wl_output, wl_shm, and zwlr_screencopy_manager_v1")
        }
        guard wl_display_roundtrip(display) >= 0 else { throw CaptureError("Could not read output layout from Wayland") }
        guard outputIndex < outputCount else { throw CaptureError("No output at index \(outputIndex)") }
        guard outputIsActive else { return }
        guard let manager, let output,
              let frame = zwlr_screencopy_manager_v1_capture_output(manager, 0, output) else {
            throw CaptureError("Could not request an output screencopy")
        }
        self.frame = frame
        zwlr_screencopy_frame_v1_add_listener(frame, &screencopyFrameListener, Unmanaged.passUnretained(self).toOpaque())
        while !ready && !failed {
            guard wl_display_dispatch(display) >= 0 else { throw CaptureError("Wayland disconnected during screencopy") }
        }
        guard !failed, let mapping else { throw CaptureError("Compositor failed the wlr-screencopy frame") }
        guard shmFormat == UInt32(WL_SHM_FORMAT_XRGB8888.rawValue) || shmFormat == UInt32(WL_SHM_FORMAT_ARGB8888.rawValue) else {
            throw CaptureError("Unsupported wlr-screencopy shm format \(shmFormat)")
        }
        // XRGB8888/ARGB8888 memory on little-endian Linux is B,G,R,X/A.
        frameData = Data(bytes: mapping, count: mappingSize)
    }

    private(set) var frameData = Data()
    var frameWidth: Int { width }
    var frameHeight: Int { height }
    var frameStride: Int { stride }
    var spaPixelFormat: UInt32 {
        shmFormat == UInt32(WL_SHM_FORMAT_ARGB8888.rawValue)
            ? UInt32(SPA_VIDEO_FORMAT_BGRA.rawValue)
            : UInt32(SPA_VIDEO_FORMAT_BGRx.rawValue)
    }

    deinit {
        if let frame { zwlr_screencopy_frame_v1_destroy(frame) }
        if let buffer { wl_buffer_destroy(buffer) }
        if let mapping { _ = munmap(mapping, mappingSize) }
        if let manager { zwlr_screencopy_manager_v1_destroy(manager) }
        if let shm { wl_shm_destroy(shm) }
        if let output { wl_output_destroy(output) }
        if let registry { wl_registry_destroy(registry) }
        if let display { wl_display_disconnect(display) }
    }

    fileprivate func bind(registry: OpaquePointer, name: UInt32, interface: String, version: UInt32) {
        if interface == "wl_output" {
            let index = seenOutputs
            seenOutputs += 1
            outputCount = seenOutputs
            if index == outputIndex, output == nil,
               let api = screencopyInterface("wl_output_interface"),
               let raw = wl_registry_bind(registry, name, api, min(version, 2)) {
                output = OpaquePointer(raw)
                wl_output_add_listener(output, &screencopyOutputListener, Unmanaged.passUnretained(self).toOpaque())
            }
        } else if interface == "wl_shm", shm == nil,
                  let api = screencopyInterface("wl_shm_interface"),
                  let raw = wl_registry_bind(registry, name, api, 1) {
            shm = OpaquePointer(raw)
        } else if interface == "zwlr_screencopy_manager_v1", manager == nil,
                  let api = screencopyInterface("zwlr_screencopy_manager_v1_interface"),
                  let raw = wl_registry_bind(registry, name, api, min(version, 3)) {
            manager = OpaquePointer(raw)
        }
    }

    fileprivate func setBuffer(format: UInt32, width: UInt32, height: UInt32, stride: UInt32) {
        shmFormat = format
        self.width = Int(width)
        self.height = Int(height)
        self.stride = Int(stride)
    }

    fileprivate func setOutputGeometry(x: Int32, y: Int32, transform: Int32) {
        outputX = Int(x); outputY = Int(y); outputTransform = transform
    }
    fileprivate func setOutputScale(_ scale: Int32) { outputScale = max(1, Int(scale)) }
    fileprivate func setOutputMode(flags: UInt32) { if flags & 1 != 0 { outputIsActive = true } }

    fileprivate func copyFrame() {
        guard let frame, let shm, width > 0, height > 0, stride >= width * 4,
              stride <= Int.max / height else { failed = true; return }
        mappingSize = stride * height
        var template = Array("/tmp/zoomer-frame-XXXXXX\0".utf8).map { CChar(bitPattern: $0) }
        let fd = template.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
        guard fd >= 0 else { failed = true; return }
        _ = unlink(template.withUnsafeBufferPointer { $0.baseAddress! })
        guard ftruncate(fd, off_t(mappingSize)) == 0 else { _ = close(fd); failed = true; return }
        guard let pool = wl_shm_create_pool(shm, fd, Int32(mappingSize)) else { _ = close(fd); failed = true; return }
        mapping = mmap(nil, mappingSize, PROT_READ, MAP_SHARED, fd, 0)
        _ = close(fd)
        if mapping == MAP_FAILED { mapping = nil; wl_shm_pool_destroy(pool); failed = true; return }
        defer { wl_shm_pool_destroy(pool) }
        guard let buffer = wl_shm_pool_create_buffer(pool, 0, Int32(width), Int32(height),
                Int32(stride), shmFormat) else { failed = true; return }
        self.buffer = buffer
        zwlr_screencopy_frame_v1_copy(frame, buffer)
    }

    fileprivate func markReady() { ready = true }
    fileprivate func markFailed() { failed = true }
    fileprivate func setFrameFlags(_ flags: UInt32) { yInverted = flags & 1 != 0 }
    fileprivate var frameIsYInverted: Bool { yInverted }
}

func composeWlrOutputs(_ outputs: [WlrScreencopy]) throws -> (pixels: Data, width: Int, height: Int, stride: Int) {
    guard !outputs.isEmpty else { throw CaptureError("No outputs were captured") }
    let bounds = outputs.map { output -> (x: Double, y: Double, w: Double, h: Double) in
        let quarterTurn = output.outputTransform == 1 || output.outputTransform == 3 ||
            output.outputTransform == 5 || output.outputTransform == 7
        let w = Double(quarterTurn ? output.frameHeight : output.frameWidth) / Double(output.outputScale)
        let h = Double(quarterTurn ? output.frameWidth : output.frameHeight) / Double(output.outputScale)
        return (Double(output.outputX), Double(output.outputY), w, h)
    }
    let minX = bounds.map(\.x).min() ?? 0
    let minY = bounds.map(\.y).min() ?? 0
    let scale = outputs.map(\.outputScale).max() ?? 1
    let width = Int(ceil(bounds.map { ($0.x - minX + $0.w) * Double(scale) }.max() ?? 0))
    let height = Int(ceil(bounds.map { ($0.y - minY + $0.h) * Double(scale) }.max() ?? 0))
    guard width > 0, height > 0, width <= Int.max / 4, height <= Int.max / (width * 4) else {
        throw CaptureError("Combined output dimensions are invalid")
    }
    let stride = width * 4
    var canvas = Data(repeating: 0, count: stride * height)
    canvas.withUnsafeMutableBytes { destinationRaw in
        guard let destination = destinationRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
        for output in outputs {
            let quarterTurn = output.outputTransform == 1 || output.outputTransform == 3 ||
                output.outputTransform == 5 || output.outputTransform == 7
            let rotatedWidth = quarterTurn ? output.frameHeight : output.frameWidth
            let rotatedHeight = quarterTurn ? output.frameWidth : output.frameHeight
            let ratio = Double(scale) / Double(output.outputScale)
            let destWidth = max(1, Int((Double(rotatedWidth) * ratio).rounded()))
            let destHeight = max(1, Int((Double(rotatedHeight) * ratio).rounded()))
            let originX = Int(((Double(output.outputX) - minX) * Double(scale)).rounded())
            let originY = Int(((Double(output.outputY) - minY) * Double(scale)).rounded())
            output.frameData.withUnsafeBytes { sourceRaw in
                guard let source = sourceRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for dy in 0..<destHeight {
                    for dx in 0..<destWidth {
                        let u = min(rotatedWidth - 1, Int(Double(dx) / ratio))
                        let v = min(rotatedHeight - 1, Int(Double(dy) / ratio))
                        var sx = 0
                        var sy = 0
                        switch output.outputTransform {
                        // wlr-screencopy's buffer uses the inverse of wl_output's
                        // compensation transform to produce the monitor's visible orientation.
                        case 1: (sx, sy) = (v, output.frameHeight - 1 - u)
                        case 2: (sx, sy) = (output.frameWidth - 1 - u, output.frameHeight - 1 - v)
                        case 3: (sx, sy) = (output.frameWidth - 1 - v, u)
                        case 4: (sx, sy) = (output.frameWidth - 1 - u, v)
                        case 5: (sx, sy) = (output.frameWidth - 1 - v, output.frameHeight - 1 - u)
                        case 6: (sx, sy) = (u, output.frameHeight - 1 - v)
                        case 7: (sx, sy) = (v, u)
                        default: (sx, sy) = (u, v)
                        }
                        if output.frameIsYInverted { sy = output.frameHeight - 1 - sy }
                        let sourceOffset = sy * output.frameStride + sx * 4
                        let targetOffset = (originY + dy) * stride + (originX + dx) * 4
                        destination[targetOffset] = source[sourceOffset]
                        destination[targetOffset + 1] = source[sourceOffset + 1]
                        destination[targetOffset + 2] = source[sourceOffset + 2]
                        destination[targetOffset + 3] = 255
                    }
                }
            }
        }
    }
    return (canvas, width, height, stride)
}

private func screencopyInterface(_ name: String) -> UnsafePointer<wl_interface>? {
    guard let address = dlsym(nil, name) else { return nil }
    return UnsafePointer(address.assumingMemoryBound(to: wl_interface.self))
}

private var screencopyRegistryListener = wl_registry_listener(global: screencopyGlobal, global_remove: screencopyGlobalRemove)
private var screencopyOutputListener = wl_output_listener(geometry: screencopyOutputGeometry, mode: screencopyOutputMode,
    done: screencopyOutputDone, scale: screencopyOutputScale, name: screencopyOutputName, description: screencopyOutputDescription)
private var screencopyFrameListener: zwlr_screencopy_frame_v1_listener = {
    var listener = zwlr_screencopy_frame_v1_listener()
    listener.buffer = screencopyBuffer
    listener.flags = screencopyFlags
    listener.ready = screencopyReady
    listener.failed = screencopyFailed
    listener.damage = screencopyDamage
    listener.linux_dmabuf = screencopyDMABuf
    listener.buffer_done = screencopyBufferDone
    return listener
}()

private func screencopyGlobal(_ data: UnsafeMutableRawPointer?, _ registry: OpaquePointer?, _ name: UInt32,
                              _ interface: UnsafePointer<CChar>?, _ version: UInt32) {
    guard let data, let registry, let interface else { return }
    Unmanaged<WlrScreencopy>.fromOpaque(data).takeUnretainedValue()
        .bind(registry: registry, name: name, interface: String(cString: interface), version: version)
}
private func screencopyGlobalRemove(_ data: UnsafeMutableRawPointer?, _ registry: OpaquePointer?, _ name: UInt32) {}
private func screencopyOutputGeometry(_ data: UnsafeMutableRawPointer?, _ output: OpaquePointer?, _ x: Int32, _ y: Int32, _ pw: Int32, _ ph: Int32, _ subpixel: Int32, _ make: UnsafePointer<CChar>?, _ model: UnsafePointer<CChar>?, _ transform: Int32) {
    guard let data else { return }
    Unmanaged<WlrScreencopy>.fromOpaque(data).takeUnretainedValue().setOutputGeometry(x: x, y: y, transform: transform)
}
private func screencopyOutputMode(_ data: UnsafeMutableRawPointer?, _ output: OpaquePointer?, _ flags: UInt32, _ width: Int32, _ height: Int32, _ refresh: Int32) {
    guard let data else { return }
    Unmanaged<WlrScreencopy>.fromOpaque(data).takeUnretainedValue().setOutputMode(flags: flags)
}
private func screencopyOutputDone(_ data: UnsafeMutableRawPointer?, _ output: OpaquePointer?) {}
private func screencopyOutputScale(_ data: UnsafeMutableRawPointer?, _ output: OpaquePointer?, _ scale: Int32) {
    guard let data else { return }
    Unmanaged<WlrScreencopy>.fromOpaque(data).takeUnretainedValue().setOutputScale(scale)
}
private func screencopyOutputName(_ data: UnsafeMutableRawPointer?, _ output: OpaquePointer?, _ name: UnsafePointer<CChar>?) {}
private func screencopyOutputDescription(_ data: UnsafeMutableRawPointer?, _ output: OpaquePointer?, _ description: UnsafePointer<CChar>?) {}
private func screencopyBuffer(_ data: UnsafeMutableRawPointer?, _ frame: OpaquePointer?, _ format: UInt32, _ width: UInt32, _ height: UInt32, _ stride: UInt32) {
    guard let data else { return }
    Unmanaged<WlrScreencopy>.fromOpaque(data).takeUnretainedValue().setBuffer(format: format, width: width, height: height, stride: stride)
}
private func screencopyFlags(_ data: UnsafeMutableRawPointer?, _ frame: OpaquePointer?, _ flags: UInt32) {
    guard let data else { return }
    Unmanaged<WlrScreencopy>.fromOpaque(data).takeUnretainedValue().setFrameFlags(flags)
}
private func screencopyReady(_ data: UnsafeMutableRawPointer?, _ frame: OpaquePointer?, _ hi: UInt32, _ lo: UInt32, _ ns: UInt32) {
    guard let data else { return }
    Unmanaged<WlrScreencopy>.fromOpaque(data).takeUnretainedValue().markReady()
}
private func screencopyFailed(_ data: UnsafeMutableRawPointer?, _ frame: OpaquePointer?) {
    guard let data else { return }
    Unmanaged<WlrScreencopy>.fromOpaque(data).takeUnretainedValue().markFailed()
}
private func screencopyDamage(_ data: UnsafeMutableRawPointer?, _ frame: OpaquePointer?, _ x: UInt32, _ y: UInt32, _ width: UInt32, _ height: UInt32) {}
private func screencopyDMABuf(_ data: UnsafeMutableRawPointer?, _ frame: OpaquePointer?, _ format: UInt32, _ width: UInt32, _ height: UInt32) {}
private func screencopyBufferDone(_ data: UnsafeMutableRawPointer?, _ frame: OpaquePointer?) {
    guard let data else { return }
    Unmanaged<WlrScreencopy>.fromOpaque(data).takeUnretainedValue().copyFrame()
}
