import Foundation
import CWayland
import CXDG
import CGraphics
import CGIO
import CPipeWire
import Glibc

let zoomerDebugEnabled = ProcessInfo.processInfo.environment["ZOOMER_DEBUG"] == "1"

func zoomerDebug(_ message: String) {
    guard zoomerDebugEnabled else { return }
    fputs("Zoomer debug: \(message)\n", stderr)
}

struct Vec2 {
    var x: Float = 0
    var y: Float = 0

    static func + (lhs: Vec2, rhs: Vec2) -> Vec2 {
        Vec2(x: lhs.x + rhs.x, y: lhs.y + rhs.y)
    }

    static func - (lhs: Vec2, rhs: Vec2) -> Vec2 {
        Vec2(x: lhs.x - rhs.x, y: lhs.y - rhs.y)
    }

    static func * (lhs: Vec2, rhs: Float) -> Vec2 {
        Vec2(x: lhs.x * rhs, y: lhs.y * rhs)
    }

    var length: Float { (x * x + y * y).squareRoot() }
}

struct Camera {
    var position = Vec2()
    var velocity = Vec2()
    var scalePivot = Vec2()
    var scale: Float = 1
    var scaleVelocity: Float = 0

    mutating func reset() { self = Camera() }

    mutating func scroll(at cursor: Vec2, direction: Float, config: Config) {
        scaleVelocity += direction * config.scrollSpeed
        scalePivot = cursor
    }

    mutating func update(dt: Float, dragging: Bool, viewport: Vec2, config: Config) {
        if abs(scaleVelocity) > 0.5 {
            let centered = scalePivot - viewport * 0.5
            let before = centered * (1 / scale)
            scale = max(config.minScale, scale + scaleVelocity * dt)
            let after = centered * (1 / scale)
            position = position + before - after
            scaleVelocity -= scaleVelocity * dt * config.scaleFriction
        }

        if !dragging && velocity.length > 15 {
            position = position + velocity * dt
            velocity = velocity - velocity * (dt * config.dragFriction)
        }
    }
}

struct Config {
    var minScale: Float = 0.01
    var scrollSpeed: Float = 1.5
    var dragFriction: Float = 6
    var scaleFriction: Float = 4

    static func load(from path: String) throws -> Config {
        var config = Config()
        let contents = try String(contentsOfFile: path, encoding: .utf8)
        for (lineNumber, rawLine) in contents.components(separatedBy: .newlines).enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard parts.count == 2, let value = Float(parts[1]), value.isFinite else {
                throw CaptureError("Invalid config entry at \(path):\(lineNumber + 1)")
            }
            switch parts[0] {
            case "min_scale" where value > 0: config.minScale = value
            case "scroll_speed" where value > 0: config.scrollSpeed = value
            case "drag_friction" where value >= 0: config.dragFriction = value
            case "scale_friction" where value >= 0: config.scaleFriction = value
            default: throw CaptureError("Unknown key or invalid value at \(path):\(lineNumber + 1)")
            }
        }
        return config
    }

    static func loadIfPresent(from path: String) throws -> Config {
        guard FileManager.default.fileExists(atPath: path) else { return Config() }
        return try load(from: path)
    }
}

struct Flashlight {
    var enabled = false
    var shadow: Float = 0
    var radius: Float = 200
    var radiusVelocity: Float = 0

    mutating func update(dt: Float) {
        if abs(radiusVelocity) > 1 {
            radius = max(0, radius + radiusVelocity * dt)
            radiusVelocity -= radiusVelocity * 10 * dt
        }
        shadow = min(0.8, max(0, shadow + (enabled ? 6 : -6) * dt))
    }
}

func toggleMirror(_ mirror: inout Bool, pivotX: inout Float?, camera: Camera,
                  cursor: Vec2, screenshotWidth: Int, viewportWidth: Int32) {
    if mirror {
        mirror = false
        pivotX = nil
    } else {
        mirror = true
        pivotX = camera.position.x + Float(screenshotWidth) * 0.5 +
            (cursor.x - Float(viewportWidth) * 0.5) / camera.scale
    }
}

func runZoomer(windowSmoke: Bool = false, rememberPermission: Bool = false,
               captureBackend: String = "wlr", initialConfig: Config = Config(), configPath: String = "") throws {
    var config = initialConfig
    if windowSmoke {
        let window = try WaylandWindow(fullscreen: false)
        let imageWidth = 640
        let imageHeight = 360
        var pixels = [UInt8](repeating: 255, count: imageWidth * imageHeight * 4)
        for y in 0..<imageHeight {
            for x in 0..<imageWidth {
                let offset = (y * imageWidth + x) * 4
                pixels[offset] = UInt8(x * 255 / imageWidth)
                pixels[offset + 1] = UInt8(y * 255 / imageHeight)
                pixels[offset + 2] = UInt8((x + y) * 255 / (imageWidth + imageHeight))
            }
        }
        let pattern = Data(pixels)
        guard window.uploadFrame(pattern, width: imageWidth, height: imageHeight,
                                 stride: imageWidth * 4,
                                 spaFormat: UInt32(SPA_VIDEO_FORMAT_RGBA.rawValue)) else {
            throw WindowError("Could not upload the synthetic render-smoke texture")
        }
        var camera = Camera()
        var flashlight = Flashlight()
        var mirror = false
        var mirrorPivotX: Float?
        var lastFrameTime = Date.timeIntervalSinceReferenceDate
        while window.dispatch() {
            let now = Date.timeIntervalSinceReferenceDate
            let dt = Float(min(0.1, max(0, now - lastFrameTime)))
            lastFrameTime = now
            let drag = window.consumeDragDelta() * (1 / camera.scale)
            if window.dragging {
                camera.position = camera.position + drag
                if drag.length > 0 { camera.velocity = drag * (1 / max(dt, 0.0001)) }
            }
            let scroll = window.consumeScrollSteps()
            if scroll != 0 {
                if window.ctrlDown && flashlight.enabled { flashlight.radiusVelocity += scroll * 250 }
                else { camera.scroll(at: window.cursorPosition, direction: scroll, config: config) }
            }
            for key in window.consumeKeys() {
                switch key {
                case 1, 16: window.requestClose()
                case 11: camera.reset(); mirror = false; mirrorPivotX = nil
                case 12: camera.scroll(at: window.cursorPosition, direction: -1, config: config)
                case 13: camera.scroll(at: window.cursorPosition, direction: 1, config: config)
                case 33: flashlight.enabled.toggle()
                case 50: toggleMirror(&mirror, pivotX: &mirrorPivotX, camera: camera,
                                      cursor: window.cursorPosition, screenshotWidth: imageWidth,
                                      viewportWidth: window.width)
                case 19: if !configPath.isEmpty { config = try Config.loadIfPresent(from: configPath) }
                default: break
                }
            }
            camera.update(dt: dt, dragging: window.dragging,
                          viewport: Vec2(x: Float(window.width), y: Float(window.height)),
                          config: config)
            flashlight.update(dt: dt)
            window.draw(camera: camera, flashlight: flashlight,
                        cursor: window.cursorPosition, mirror: mirror, mirrorPivotX: mirrorPivotX)
        }
        return
    }

    if captureBackend == "wlr" {
        // Resolve the compositor's current output before screencopy work gives
        // the pointer time to move to another display. This surface has no
        // buffer yet, so it remains unmapped and cannot appear in the capture.
        let window = try WaylandWindow()
        zoomerDebug("layer surface configured: \(window.width)x\(window.height), output origin \(String(describing: window.outputOrigin))")
        let firstOutput = try WlrScreencopy(outputIndex: 0)
        var outputs = [firstOutput]
        if firstOutput.outputCount > 1 {
            for outputIndex in 1..<firstOutput.outputCount {
                let output = try WlrScreencopy(outputIndex: outputIndex)
                if output.outputIsActive { outputs.append(output) }
            }
        }
        guard firstOutput.outputIsActive else { throw CaptureError("No active output was advertised first by the compositor") }
        let screenshot = try composeWlrOutputs(outputs)
        zoomerDebug("captured \(outputs.count) outputs into \(screenshot.width)x\(screenshot.height); selected output origin \(String(describing: window.outputOrigin))")
        guard window.uploadFrame(screenshot.pixels, width: screenshot.width,
                                 height: screenshot.height, stride: screenshot.stride,
                                 spaFormat: UInt32(SPA_VIDEO_FORMAT_BGRx.rawValue)) else {
            throw CaptureError("Could not upload the wlr-screencopy image")
        }
        zoomerDebug("screenshot texture uploaded")
        var camera = Camera()
        var flashlight = Flashlight()
        var mirror = false
        var mirrorPivotX: Float?
        var lastFrameTime = Date.timeIntervalSinceReferenceDate
        var cameraAlignedToOutput = false
        while window.dispatch() {
            let now = Date.timeIntervalSinceReferenceDate
            let dt = Float(min(0.1, max(0, now - lastFrameTime)))
            lastFrameTime = now
            if !cameraAlignedToOutput, let origin = window.outputOrigin {
                camera.position = Vec2(
                    x: origin.x - (Float(screenshot.width) - Float(window.width)) * 0.5,
                    y: origin.y - (Float(screenshot.height) - Float(window.height)) * 0.5)
                cameraAlignedToOutput = true
                zoomerDebug("aligned camera to output origin \(origin.x),\(origin.y); viewport \(window.width)x\(window.height)")
            }
            let drag = window.consumeDragDelta() * (1 / camera.scale)
            if window.dragging {
                camera.position = camera.position + drag
                if drag.length > 0 { camera.velocity = drag * (1 / max(dt, 0.0001)) }
            }
            let scroll = window.consumeScrollSteps()
            if scroll != 0 {
                if window.ctrlDown && flashlight.enabled { flashlight.radiusVelocity += scroll * 250 }
                else { camera.scroll(at: window.cursorPosition, direction: scroll, config: config) }
            }
            for key in window.consumeKeys() {
                switch key {
                case 1, 16: window.requestClose()
                case 11: camera.reset(); mirror = false; mirrorPivotX = nil
                case 12: camera.scroll(at: window.cursorPosition, direction: -1, config: config)
                case 13: camera.scroll(at: window.cursorPosition, direction: 1, config: config)
                case 33: flashlight.enabled.toggle()
                case 50: toggleMirror(&mirror, pivotX: &mirrorPivotX, camera: camera,
                                      cursor: window.cursorPosition, screenshotWidth: screenshot.width,
                                      viewportWidth: window.width)
                case 19: if !configPath.isEmpty { config = try Config.loadIfPresent(from: configPath) }
                default: break
                }
            }
            camera.update(dt: dt, dragging: window.dragging,
                          viewport: Vec2(x: Float(window.width), y: Float(window.height)), config: config)
            flashlight.update(dt: dt)
            window.draw(camera: camera, flashlight: flashlight,
                        cursor: window.cursorPosition, mirror: mirror, mirrorPivotX: mirrorPivotX,
                        showImage: cameraAlignedToOutput)
        }
        return
    }

    guard captureBackend == "portal" else { throw CaptureError("Unknown capture backend: \(captureBackend)") }
    let portal = try ScreenCastPortal()
    let stream = try portal.begin(rememberPermission: rememberPermission)
    let capture = try PipeWireCapture(remoteFD: stream.remoteFD, nodeID: stream.nodeID, pipewireSerial: stream.pipewireSerial)
    let window = try WaylandWindow()
    var camera = Camera()
    var flashlight = Flashlight()
    var mirror = false
    var mirrorPivotX: Float?
    var capturedWidth = 0
    var uploadedRevision: UInt64 = 0
    var hasCapturedImage = false
    var lastFrameTime = Date.timeIntervalSinceReferenceDate
    let captureStartTime = lastFrameTime

    repeat {
        capture.iterate()
        if capture.frameRevision != uploadedRevision, let frame = capture.frame {
            guard window.uploadFrame(frame, width: capture.width, height: capture.height,
                                     stride: capture.stride, spaFormat: capture.pixelFormat) else {
                throw CaptureError("PipeWire delivered an unsupported or malformed frame (\(capture.width)x\(capture.height), stride \(capture.stride), format \(capture.pixelFormat))")
            }
            uploadedRevision = capture.frameRevision
            hasCapturedImage = true
            capturedWidth = capture.width
            capture.pause()
        }
        if let streamError = capture.streamError {
            throw CaptureError("PipeWire capture failed: \(streamError)")
        }
        let now = Date.timeIntervalSinceReferenceDate
        if !hasCapturedImage && now - captureStartTime > 20 {
            throw CaptureError("Timed out waiting for the first PipeWire screen frame")
        }
        let dt = Float(min(0.1, max(0, now - lastFrameTime)))
        lastFrameTime = now
        let dragDelta = window.consumeDragDelta()
        if window.dragging {
            let worldDelta = dragDelta * (1 / camera.scale)
            camera.position = camera.position + worldDelta
            if worldDelta.length > 0 { camera.velocity = worldDelta * (1 / max(dt, 0.0001)) }
        }
        let scroll = window.consumeScrollSteps()
        if scroll != 0 {
            if window.ctrlDown && flashlight.enabled {
                flashlight.radiusVelocity += scroll * 250
            } else {
                camera.scroll(at: window.cursorPosition, direction: scroll, config: config)
            }
        }
        for key in window.consumeKeys() {
            switch key {
            case 1, 16: window.requestClose() // Escape, q
            case 11: camera.reset(); mirror = false; mirrorPivotX = nil // 0
            case 12: camera.scroll(at: window.cursorPosition, direction: -1, config: config) // -
            case 13: camera.scroll(at: window.cursorPosition, direction: 1, config: config) // =
            case 33: flashlight.enabled.toggle() // f
            case 50: toggleMirror(&mirror, pivotX: &mirrorPivotX, camera: camera,
                                  cursor: window.cursorPosition, screenshotWidth: capturedWidth,
                                  viewportWidth: window.width) // m
            case 19: if !configPath.isEmpty { config = try Config.loadIfPresent(from: configPath) } // r
            default: break
            }
        }
        camera.update(dt: dt, dragging: window.dragging,
                      viewport: Vec2(x: Float(window.width), y: Float(window.height)),
                      config: config)
        flashlight.update(dt: dt)
        if hasCapturedImage {
            window.draw(camera: camera, flashlight: flashlight,
                        cursor: window.cursorPosition, mirror: mirror, mirrorPivotX: mirrorPivotX)
        }
    } while window.dispatch()
    _ = portal
}

do {
    var windowSmoke = false
    var rememberPermission = false
    var captureBackend = "wlr"
    var configPath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/zoomer/config").path
    var index = 1
    while index < CommandLine.arguments.count {
        switch CommandLine.arguments[index] {
        case "--help", "-h":
            print("Usage: zoomer [--capture wlr|portal] [--config FILE] [--remember-permission] [--window-smoke]\n  --capture MODE          wlr-screencopy by default; portal selects PipeWire capture\n  -c, --config FILE       load zoom and motion settings\n  --remember-permission   request persistent permission with the portal backend\n  --window-smoke          render a synthetic image in a window")
            exit(0)
        case "--window-smoke": windowSmoke = true
        case "--remember-permission": rememberPermission = true
        case "--capture":
            index += 1
            guard index < CommandLine.arguments.count else { throw CaptureError("--capture requires wlr or portal") }
            captureBackend = CommandLine.arguments[index]
        case "--config", "-c":
            index += 1
            guard index < CommandLine.arguments.count else {
                throw CaptureError("--config requires a file path")
            }
            configPath = CommandLine.arguments[index]
        default:
            throw CaptureError("Unknown option: \(CommandLine.arguments[index]) (use --help)")
        }
        index += 1
    }
    let config = try Config.loadIfPresent(from: configPath)
    try replaceExistingInstanceIfNeeded()
    try runZoomer(windowSmoke: windowSmoke, rememberPermission: rememberPermission,
                  captureBackend: captureBackend, initialConfig: config, configPath: configPath)
} catch {
    fputs("Zoomer: \(error)\n", stderr)
    exit(1)
}

private var instanceLockFD: Int32 = -1

private func replaceExistingInstanceIfNeeded() throws {
    let runtimeDirectory = ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"] ?? NSTemporaryDirectory()
    let lockPath = (runtimeDirectory as NSString).appendingPathComponent("zoomer.lock")
    let descriptor = lockPath.withCString { open($0, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o600)) }
    guard descriptor >= 0 else { throw CaptureError("Could not open Zoomer instance lock at \(lockPath)") }

    func acquire() -> Bool { flock(descriptor, LOCK_EX | LOCK_NB) == 0 }
    if acquire() {
        instanceLockFD = descriptor
        writeLockOwner(descriptor)
        return
    }

    let ownerText = try? String(contentsOfFile: lockPath, encoding: .utf8)
    let owner = ownerText.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    if let owner, owner > 0, owner != Int(getpid()) { _ = kill(pid_t(owner), SIGTERM) }

    for _ in 0..<100 {
        usleep(20_000)
        if acquire() {
            instanceLockFD = descriptor
            writeLockOwner(descriptor)
            return
        }
    }
    _ = close(descriptor)
    if let owner, owner > 0 {
        throw CaptureError("Could not replace the existing Zoomer process (PID \(owner))")
    }
    throw CaptureError("Could not acquire the Zoomer instance lock")
}

private func writeLockOwner(_ descriptor: Int32) {
    _ = ftruncate(descriptor, 0)
    _ = lseek(descriptor, 0, SEEK_SET)
    let owner = "\(getpid())\n"
    owner.withCString { pointer in _ = write(descriptor, pointer, owner.utf8.count) }
}
