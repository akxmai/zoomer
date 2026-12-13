import Foundation
import CPipeWire

final class PipeWireCapture {
    private var loop: UnsafeMutablePointer<pw_loop>?
    private var context: OpaquePointer?
    private var core: OpaquePointer?
    private var stream: OpaquePointer?
    private(set) var width = 0
    private(set) var height = 0
    private(set) var stride = 0
    private(set) var pixelFormat: UInt32 = 0
    private(set) var frame: Data?
    var streamError: String?
    var frameRevision: UInt64 = 0

    init(remoteFD: Int32, nodeID: UInt32, pipewireSerial: UInt64? = nil) throws {
        pw_init(nil, nil)
        guard let loop = pw_loop_new(nil) else { throw CaptureError("pw_loop_new failed") }
        self.loop = loop
        guard let context = pw_context_new(loop, nil, 0) else { throw CaptureError("pw_context_new failed") }
        self.context = context
        guard let core = pw_context_connect_fd(context, remoteFD, nil, 0) else {
            throw CaptureError("Could not connect to portal PipeWire remote")
        }
        self.core = core
        guard let properties = pw_properties_new_string("media.type = Video") else {
            throw CaptureError("Could not create PipeWire stream properties")
        }
        _ = pw_properties_set(properties, "media.category", "Capture")
        _ = pw_properties_set(properties, "media.role", "Screen")
        _ = pw_properties_set(properties, "media.name", "Zoomer screen capture")
        var targetID = nodeID
        if let pipewireSerial {
            _ = pw_properties_set(properties, "target.object", String(pipewireSerial))
            targetID = UInt32.max
        }
        guard let stream = pw_stream_new_simple(loop, "Zoomer screen capture", properties,
                                                &captureStreamEvents,
                                                Unmanaged.passUnretained(self).toOpaque()) else {
            throw CaptureError("Could not create PipeWire capture stream")
        }
        self.stream = stream
        let flags = pw_stream_flags(rawValue:
            UInt32(PW_STREAM_FLAG_AUTOCONNECT.rawValue | PW_STREAM_FLAG_MAP_BUFFERS.rawValue))
        let result = withFormatParameter { params, count in
            pw_stream_connect(stream, spa_direction(rawValue: 0), targetID, flags, params, count)
        }
        guard result >= 0 else { throw CaptureError("pw_stream_connect failed (\(result))") }
    }

    private func withFormatParameter(_ connect: (UnsafeMutablePointer<UnsafePointer<spa_pod>?>?, UInt32) -> Int32) -> Int32 {
        var bytes = [UInt8](repeating: 0, count: 1024)
        return bytes.withUnsafeMutableBytes { storage in
            var builder = spa_pod_builder()
            spa_pod_builder_init(&builder, storage.baseAddress, UInt32(storage.count))
            var object = spa_pod_frame()
            _ = spa_pod_builder_push_object(&builder, &object,
                                             UInt32(SPA_TYPE_OBJECT_Format),
                                             UInt32(SPA_PARAM_EnumFormat.rawValue))
            _ = spa_pod_builder_prop(&builder, UInt32(SPA_FORMAT_mediaType.rawValue), 0)
            _ = spa_pod_builder_id(&builder, UInt32(SPA_MEDIA_TYPE_video.rawValue))
            _ = spa_pod_builder_prop(&builder, UInt32(SPA_FORMAT_mediaSubtype.rawValue), 0)
            _ = spa_pod_builder_id(&builder, UInt32(SPA_MEDIA_SUBTYPE_raw.rawValue))
            _ = spa_pod_builder_prop(&builder, UInt32(SPA_FORMAT_VIDEO_format.rawValue), 0)
            var choice = spa_pod_frame()
            _ = spa_pod_builder_push_choice(&builder, &choice, UInt32(SPA_CHOICE_Enum.rawValue), 0)
            for format in [SPA_VIDEO_FORMAT_BGRA,
                           SPA_VIDEO_FORMAT_BGRx, SPA_VIDEO_FORMAT_RGBA, SPA_VIDEO_FORMAT_RGBx] {
                _ = spa_pod_builder_id(&builder, UInt32(format.rawValue))
            }
            _ = spa_pod_builder_pop(&builder, &choice)
            guard let raw = spa_pod_builder_pop(&builder, &object) else { return -1 }
            let pod = UnsafePointer(raw.assumingMemoryBound(to: spa_pod.self))
            var params: [UnsafePointer<spa_pod>?] = [pod]
            return params.withUnsafeMutableBufferPointer { buffer in
                connect(buffer.baseAddress, UInt32(buffer.count))
            }
        }
    }

    deinit {
        if let stream { pw_stream_destroy(stream) }
        if let core { pw_core_disconnect(core) }
        if let context { pw_context_destroy(context) }
        if let loop { pw_loop_destroy(loop) }
    }

    func iterate() {
        if let loop { _ = pw_loop_iterate(loop, 0) }
    }

    func pause() {
        if let stream { _ = pw_stream_set_active(stream, false) }
    }

    fileprivate var currentStream: OpaquePointer? { stream }

    fileprivate func parseFormat(_ pod: UnsafePointer<spa_pod>?) {
        guard let pod else { return }
        var info = spa_video_info_raw()
        guard spa_format_video_raw_parse(pod, &info) >= 0 else { return }
        width = Int(info.size.width)
        height = Int(info.size.height)
        pixelFormat = UInt32(info.format.rawValue)
    }

    fileprivate func copyFrame(from buffer: UnsafeMutablePointer<pw_buffer>?) {
        guard let buffer, let spaBuffer = buffer.pointee.buffer,
              spaBuffer.pointee.n_datas > 0 else { return }
        let plane = spaBuffer.pointee.datas[0]
        guard let source = plane.data, let chunk = plane.chunk, chunk.pointee.size > 0 else { return }
        let offset = Int(chunk.pointee.offset)
        let byteCount = Int(chunk.pointee.size)
        guard offset >= 0, byteCount > 0,
              offset + byteCount <= Int(plane.maxsize) else { return }
        stride = Int(chunk.pointee.stride)
        frame = Data(bytes: source.advanced(by: offset), count: byteCount)
        frameRevision &+= 1
    }
}

struct CaptureError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private var captureStreamEvents: pw_stream_events = {
    var events = pw_stream_events()
    events.version = UInt32(PW_VERSION_STREAM_EVENTS)
    events.state_changed = pipewireStateChanged
    events.param_changed = pipewireParamChanged
    events.process = pipewireProcess
    return events
}()

private func pipewireStateChanged(_ userdata: UnsafeMutableRawPointer?, _ oldState: pw_stream_state,
                                  _ newState: pw_stream_state, _ error: UnsafePointer<CChar>?) {
    guard let userdata else { return }
    let capture = Unmanaged<PipeWireCapture>.fromOpaque(userdata).takeUnretainedValue()
    if newState == PW_STREAM_STATE_ERROR, let error {
        capture.streamError = String(cString: error)
    }
}

private func pipewireParamChanged(_ userdata: UnsafeMutableRawPointer?, _ id: UInt32,
                                  _ param: UnsafePointer<spa_pod>?) {
    guard id == UInt32(SPA_PARAM_Format.rawValue), let userdata else { return }
    Unmanaged<PipeWireCapture>.fromOpaque(userdata).takeUnretainedValue().parseFormat(param)
}

private func pipewireProcess(_ userdata: UnsafeMutableRawPointer?) {
    guard let userdata else { return }
    let capture = Unmanaged<PipeWireCapture>.fromOpaque(userdata).takeUnretainedValue()
    guard let stream = capture.currentStream else { return }
    let buffer = pw_stream_dequeue_buffer(stream)
    capture.copyFrame(from: buffer)
    if let buffer { _ = pw_stream_queue_buffer(stream, buffer) }
}
