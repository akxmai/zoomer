import Foundation
import CWayland
import CWaylandCursor
import CXDG
import CGraphics
import CPipeWire
import CWlrLayerShell
import Glibc

final class WaylandWindow {
    fileprivate var display: OpaquePointer?
    fileprivate var registry: OpaquePointer?
    fileprivate var compositor: OpaquePointer?
    fileprivate var wmBase: OpaquePointer?
    fileprivate var layerShell: OpaquePointer?
    fileprivate var layerSurface: OpaquePointer?
    fileprivate var surface: OpaquePointer?
    fileprivate var xdgSurface: OpaquePointer?
    fileprivate var toplevel: OpaquePointer?
    fileprivate var seat: OpaquePointer?
    fileprivate var outputs: [UInt: Vec2] = [:]
    fileprivate var enteredOutputs: [UInt] = []
    fileprivate var pointer: OpaquePointer?
    fileprivate var keyboard: OpaquePointer?
    fileprivate var shm: OpaquePointer?
    fileprivate var cursorTheme: OpaquePointer?
    fileprivate var cursorSurface: OpaquePointer?
    fileprivate var eglDisplay: EGLDisplay?
    fileprivate var eglContext: EGLContext?
    fileprivate var eglSurface: EGLSurface?
    fileprivate var eglWindow: OpaquePointer?
    var width: Int32 = 1280
    var height: Int32 = 800
    fileprivate var configured = false
    fileprivate var closing = false
    private let fullscreen: Bool
    var cursorPosition = Vec2()
    var outputOrigin: Vec2?
    var dragging = false
    var ctrlDown = false
    var pendingDragDelta = Vec2()
    var pendingScrollSteps: Float = 0
    fileprivate var axisScrollSteps: Float = 0
    fileprivate var discreteScrollSteps: Float = 0
    fileprivate var highResolutionScrollSteps: Float = 0
    var pendingKeys: [UInt32] = []
    fileprivate var dragAnchor = Vec2()
    private var glProgram: GLuint = 0
    private var vao: GLuint = 0
    private var vbo: GLuint = 0
    private var texture: GLuint = 0
    private var imageWidth = 0
    private var imageHeight = 0
    private var didLogFirstFrame = false

    init(fullscreen: Bool = true) throws {
        self.fullscreen = fullscreen
        guard let display = wl_display_connect(nil) else {
            throw WindowError("Could not connect to Wayland display")
        }
        self.display = display
        guard let registry = wl_display_get_registry(display) else {
            throw WindowError("Could not get Wayland registry")
        }
        self.registry = registry
        wl_registry_add_listener(registry, &registryListenerStorage, Unmanaged.passUnretained(self).toOpaque())
        guard wl_display_roundtrip(display) >= 0, let compositor else {
            throw WindowError("Compositor did not advertise wl_compositor")
        }

        guard let surface = wl_compositor_create_surface(compositor) else {
            throw WindowError("Could not create Wayland surface")
        }
        self.surface = surface
        wl_surface_add_listener(surface, &windowSurfaceListenerStorage, Unmanaged.passUnretained(self).toOpaque())
        if fullscreen {
            guard let layerShell else {
                throw WindowError("Compositor does not support wlr-layer-shell; Zoomer needs it for an animation-free overlay")
            }
            guard let layerSurface = zwlr_layer_shell_v1_get_layer_surface(
                layerShell, surface, nil, 3, "zoomer") else {
                throw WindowError("Could not create wlr layer surface")
            }
            self.layerSurface = layerSurface
            zwlr_layer_surface_v1_add_listener(layerSurface, &layerSurfaceListenerStorage,
                                               Unmanaged.passUnretained(self).toOpaque())
            zwlr_layer_surface_v1_set_size(layerSurface, 0, 0)
            zwlr_layer_surface_v1_set_anchor(layerSurface, 15)
            zwlr_layer_surface_v1_set_exclusive_zone(layerSurface, -1)
            zwlr_layer_surface_v1_set_keyboard_interactivity(layerSurface, 1)
            wl_surface_commit(surface)
        } else {
            guard let wmBase else {
                throw WindowError("Compositor did not advertise xdg_wm_base")
            }
            xdg_wm_base_add_listener(wmBase, &wmBaseListenerStorage, Unmanaged.passUnretained(self).toOpaque())
            guard let xdgSurface = xdg_wm_base_get_xdg_surface(wmBase, surface),
                  let toplevel = xdg_surface_get_toplevel(xdgSurface) else {
                throw WindowError("Could not create XDG toplevel")
            }
            self.xdgSurface = xdgSurface
            self.toplevel = toplevel
            xdg_surface_add_listener(xdgSurface, &xdgSurfaceListenerStorage, Unmanaged.passUnretained(self).toOpaque())
            xdg_toplevel_add_listener(toplevel, &toplevelListenerStorage, Unmanaged.passUnretained(self).toOpaque())
            xdg_toplevel_set_title(toplevel, "Zoomer")
            xdg_toplevel_set_app_id(toplevel, "zoomer")
            wl_surface_commit(surface)
        }
        guard wl_display_roundtrip(display) >= 0 else { throw WindowError("Wayland configure failed") }
        guard configured else { throw WindowError("Compositor did not configure the Zoomer surface") }
        zoomerDebug("received initial compositor configure; surface size \(width)x\(height)")
        try createGLContext()
    }

    deinit {
        if glProgram != 0 { glDeleteProgram(glProgram) }
        if vao != 0 { glDeleteVertexArrays(1, &vao) }
        if vbo != 0 { glDeleteBuffers(1, &vbo) }
        if texture != 0 { glDeleteTextures(1, &texture) }
        if let eglDisplay {
            if let eglSurface { eglDestroySurface(eglDisplay, eglSurface) }
            if let eglContext { eglDestroyContext(eglDisplay, eglContext) }
            eglTerminate(eglDisplay)
        }
        if let eglWindow { wl_egl_window_destroy(eglWindow) }
        if let keyboard { wl_keyboard_destroy(keyboard) }
        if let pointer { wl_pointer_destroy(pointer) }
        if let cursorSurface { wl_surface_destroy(cursorSurface) }
        if let cursorTheme { wl_cursor_theme_destroy(cursorTheme) }
        if let shm { wl_shm_destroy(shm) }
        if let seat { wl_seat_destroy(seat) }
        if let layerSurface { zwlr_layer_surface_v1_destroy(layerSurface) }
        if let layerShell { zwlr_layer_shell_v1_destroy(layerShell) }
        if let toplevel { xdg_toplevel_destroy(toplevel) }
        if let xdgSurface { xdg_surface_destroy(xdgSurface) }
        if let surface { wl_surface_destroy(surface) }
        if let wmBase { xdg_wm_base_destroy(wmBase) }
        if let registry { wl_registry_destroy(registry) }
        if let display { wl_display_disconnect(display) }
    }

    func uploadFrame(_ frame: Data, width imageWidth: Int, height imageHeight: Int,
                     stride: Int, spaFormat: UInt32) -> Bool {
        guard imageWidth > 0, imageHeight > 0, imageWidth <= Int(Int32.max),
              imageHeight <= Int(Int32.max), frame.count >= 4,
              imageWidth <= Int.max / 4 else { return false }
        let rowStride = stride > 0 ? stride : imageWidth * 4
        guard rowStride >= imageWidth * 4, rowStride % 4 == 0,
              rowStride <= Int.max / imageHeight else { return false }
        let (precedingRows, overflow) = rowStride.multipliedReportingOverflow(by: imageHeight - 1)
        guard !overflow else { return false }
        let (required, endOverflow) = precedingRows.addingReportingOverflow(imageWidth * 4)
        guard !endOverflow, frame.count >= required else { return false }
        let rgba = UInt32(SPA_VIDEO_FORMAT_RGBA.rawValue)
        let rgbx = UInt32(SPA_VIDEO_FORMAT_RGBx.rawValue)
        let bgra = UInt32(SPA_VIDEO_FORMAT_BGRA.rawValue)
        let bgrx = UInt32(SPA_VIDEO_FORMAT_BGRx.rawValue)
        let glFormat: GLenum
        if spaFormat == rgba || spaFormat == rgbx {
            glFormat = GLenum(GL_RGBA)
        } else if spaFormat == bgra || spaFormat == bgrx {
            glFormat = GLenum(GL_BGRA)
        } else {
            return false
        }
        guard let eglDisplay, let eglSurface, let eglContext else { return false }
        _ = eglMakeCurrent(eglDisplay, eglSurface, eglSurface, eglContext)
        glBindTexture(GLenum(GL_TEXTURE_2D), texture)
        glPixelStorei(GLenum(GL_UNPACK_ALIGNMENT), 1)
        glPixelStorei(GLenum(GL_UNPACK_ROW_LENGTH), GLint(rowStride / 4))
        frame.withUnsafeBytes { bytes in
            glTexImage2D(GLenum(GL_TEXTURE_2D), 0, GLint(GL_RGBA), GLsizei(imageWidth),
                         GLsizei(imageHeight), 0, glFormat, GLenum(GL_UNSIGNED_BYTE), bytes.baseAddress)
        }
        glPixelStorei(GLenum(GL_UNPACK_ROW_LENGTH), 0)
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        return true
    }

    func draw(camera: Camera, flashlight: Flashlight, cursor: Vec2, mirror: Bool,
              mirrorPivotX: Float? = nil, showImage: Bool = true) {
        guard let eglDisplay, let eglSurface, let eglContext else { return }
        _ = eglMakeCurrent(eglDisplay, eglSurface, eglSurface, eglContext)
        glViewport(0, 0, GLsizei(width), GLsizei(height))
        glClearColor(0.08, 0.08, 0.10, 1)
        glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
        if showImage && glProgram != 0 && imageWidth > 0 && imageHeight > 0 {
            glUseProgram(glProgram)
            uniform2f("cameraPos", camera.position.x, camera.position.y)
            glUniform1f(glGetUniformLocation(glProgram, "cameraScale"), camera.scale)
            uniform2f("windowSize", Float(width), Float(height))
            uniform2f("screenshotSize", Float(imageWidth), Float(imageHeight))
            uniform2f("cursorPos", cursor.x, cursor.y)
            glUniform1f(glGetUniformLocation(glProgram, "flashlightRadius"), flashlight.radius)
            glUniform1f(glGetUniformLocation(glProgram, "shadowStrength"), flashlight.shadow)
            glUniform1f(glGetUniformLocation(glProgram, "windowHeight"), Float(height))
            glUniform1i(glGetUniformLocation(glProgram, "mirrorImage"), mirror ? 1 : 0)
            glUniform1f(glGetUniformLocation(glProgram, "mirrorPivotImageX"), mirrorPivotX ?? Float(imageWidth) * 0.5)
            glActiveTexture(GLenum(GL_TEXTURE0))
            glBindTexture(GLenum(GL_TEXTURE_2D), texture)
            glUniform1i(glGetUniformLocation(glProgram, "screenTexture"), 0)
            glBindVertexArray(vao)
            glDrawArrays(GLenum(GL_TRIANGLE_FAN), 0, 4)
        }
        let swapResult = eglSwapBuffers(eglDisplay, eglSurface)
        if zoomerDebugEnabled && !didLogFirstFrame {
            zoomerDebug("first frame submitted: showImage=\(showImage), texture=\(imageWidth)x\(imageHeight), swap=\(swapResult == EGL_TRUE)")
            didLogFirstFrame = true
        }
        let flushResult = wl_display_flush(display)
        if zoomerDebugEnabled && (swapResult != EGL_TRUE || flushResult < 0) {
            zoomerDebug("frame transport error: EGL=0x\(String(eglGetError(), radix: 16)), Wayland=\(wl_display_get_error(display))")
        }
    }

    private func uniform2f(_ name: String, _ x: Float, _ y: Float) {
        glUniform2f(glGetUniformLocation(glProgram, name), x, y)
    }

    private func createRenderer() throws {
        let sourceDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("shaders")
        let vertex = try String(contentsOf: sourceDir.appendingPathComponent("zoom.vert"), encoding: .utf8)
        let fragment = try String(contentsOf: sourceDir.appendingPathComponent("zoom.frag"), encoding: .utf8)
        let vertexShader = try compileShader(vertex, type: GLenum(GL_VERTEX_SHADER))
        defer { glDeleteShader(vertexShader) }
        let fragmentShader = try compileShader(fragment, type: GLenum(GL_FRAGMENT_SHADER))
        defer { glDeleteShader(fragmentShader) }
        glProgram = glCreateProgram()
        glAttachShader(glProgram, vertexShader)
        glAttachShader(glProgram, fragmentShader)
        glLinkProgram(glProgram)
        var linked: GLint = 0
        glGetProgramiv(glProgram, GLenum(GL_LINK_STATUS), &linked)
        guard linked != 0 else { throw WindowError(programLog(glProgram)) }

        let vertices: [GLfloat] = [
            0, 0, 0, 0,
            1, 0, 1, 0,
            1, 1, 1, 1,
            0, 1, 0, 1
        ]
        glGenVertexArrays(1, &vao)
        glGenBuffers(1, &vbo)
        glGenTextures(1, &texture)
        glBindVertexArray(vao)
        glBindBuffer(GLenum(GL_ARRAY_BUFFER), vbo)
        vertices.withUnsafeBytes { bytes in
            glBufferData(GLenum(GL_ARRAY_BUFFER), GLsizeiptr(bytes.count), bytes.baseAddress,
                         GLenum(GL_STATIC_DRAW))
        }
        let stride = GLsizei(4 * MemoryLayout<GLfloat>.size)
        glVertexAttribPointer(0, 2, GLenum(GL_FLOAT), GLboolean(GL_FALSE), stride, nil)
        glEnableVertexAttribArray(0)
        glVertexAttribPointer(1, 2, GLenum(GL_FLOAT), GLboolean(GL_FALSE), stride,
                              UnsafeRawPointer(bitPattern: 2 * MemoryLayout<GLfloat>.size))
        glEnableVertexAttribArray(1)
        glBindTexture(GLenum(GL_TEXTURE_2D), texture)
        glTexParameteri(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_MIN_FILTER), GLint(GL_NEAREST))
        glTexParameteri(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_MAG_FILTER), GLint(GL_NEAREST))
        glTexParameteri(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_WRAP_S), GLint(GL_CLAMP_TO_EDGE))
        glTexParameteri(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_WRAP_T), GLint(GL_CLAMP_TO_EDGE))
    }

    private func compileShader(_ source: String, type: GLenum) throws -> GLuint {
        let shader = glCreateShader(type)
        source.withCString { text in
            var sourcePointer: UnsafePointer<GLchar>? = text
            glShaderSource(shader, 1, &sourcePointer, nil)
        }
        glCompileShader(shader)
        var compiled: GLint = 0
        glGetShaderiv(shader, GLenum(GL_COMPILE_STATUS), &compiled)
        guard compiled != 0 else {
            let message = shaderLog(shader)
            glDeleteShader(shader)
            throw WindowError(message)
        }
        return shader
    }

    private func shaderLog(_ shader: GLuint) -> String {
        var length: GLint = 0
        glGetShaderiv(shader, GLenum(GL_INFO_LOG_LENGTH), &length)
        var bytes = [CChar](repeating: 0, count: max(1, Int(length)))
        glGetShaderInfoLog(shader, GLsizei(bytes.count), nil, &bytes)
        return String(cString: bytes)
    }

    private func programLog(_ program: GLuint) -> String {
        var length: GLint = 0
        glGetProgramiv(program, GLenum(GL_INFO_LOG_LENGTH), &length)
        var bytes = [CChar](repeating: 0, count: max(1, Int(length)))
        glGetProgramInfoLog(program, GLsizei(bytes.count), nil, &bytes)
        return String(cString: bytes)
    }

    func dispatch(timeoutMilliseconds: Int32 = 12) -> Bool {
        guard let display, !closing else { return false }

        // Pair prepare_read/read_events around poll. Calling wl_display_dispatch
        // after an external poll can block a second time, leaving a configured
        // layer surface with no first buffer ever attached.
        if wl_display_prepare_read(display) != 0 {
            if wl_display_dispatch_pending(display) < 0 { return false }
            return !closing
        }
        _ = wl_display_flush(display)
        var descriptor = pollfd(fd: wl_display_get_fd(display), events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, timeoutMilliseconds)
        if ready > 0 && descriptor.revents & Int16(POLLIN) != 0 {
            if wl_display_read_events(display) < 0 { return false }
        } else {
            wl_display_cancel_read(display)
            if ready < 0 && errno != EINTR { return false }
        }
        if wl_display_dispatch_pending(display) < 0 { return false }
        return !closing
    }

    func consumeDragDelta() -> Vec2 {
        let delta = pendingDragDelta
        pendingDragDelta = Vec2()
        return delta
    }

    func consumeScrollSteps() -> Float {
        let steps = pendingScrollSteps
        pendingScrollSteps = 0
        return steps
    }

    fileprivate func finishPointerFrame() {
        if highResolutionScrollSteps != 0 { pendingScrollSteps += highResolutionScrollSteps }
        else if discreteScrollSteps != 0 { pendingScrollSteps += discreteScrollSteps }
        else { pendingScrollSteps += axisScrollSteps }
        axisScrollSteps = 0
        discreteScrollSteps = 0
        highResolutionScrollSteps = 0
    }

    func requestClose() { closing = true }

    func consumeKeys() -> [UInt32] {
        let keys = pendingKeys
        pendingKeys.removeAll(keepingCapacity: true)
        return keys
    }

    fileprivate func setupCursor() {
        guard cursorTheme == nil, let shm, let compositor,
              let theme = wl_cursor_theme_load(nil, 32, shm),
              let surface = wl_compositor_create_surface(compositor) else { return }
        cursorTheme = theme
        cursorSurface = surface
    }

    fileprivate func setCrosshair(pointer: OpaquePointer, serial: UInt32) {
        setupCursor()
        guard let cursorTheme, let cursorSurface else { return }
        let cursor = wl_cursor_theme_get_cursor(cursorTheme, "crosshair")
            ?? wl_cursor_theme_get_cursor(cursorTheme, "default")
            ?? wl_cursor_theme_get_cursor(cursorTheme, "left_ptr")
        guard let cursor, cursor.pointee.image_count > 0,
              let image = cursor.pointee.images[0],
              let buffer = wl_cursor_image_get_buffer(image) else { return }
        wl_pointer_set_cursor(pointer, serial, cursorSurface,
                              Int32(image.pointee.hotspot_x), Int32(image.pointee.hotspot_y))
        wl_surface_attach(cursorSurface, buffer, 0, 0)
        wl_surface_damage(cursorSurface, 0, 0, Int32(image.pointee.width), Int32(image.pointee.height))
        wl_surface_commit(cursorSurface)
    }

    fileprivate func pointerMoved(_ position: Vec2) {
        if dragging {
            pendingDragDelta = pendingDragDelta + cursorPosition - position
        }
        cursorPosition = position
    }

    fileprivate func resizeSurface(width newWidth: Int32, height newHeight: Int32) {
        if newWidth > 0 { width = newWidth }
        if newHeight > 0 { height = newHeight }
        if let eglWindow { wl_egl_window_resize(eglWindow, width, height, 0, 0) }
    }

    fileprivate func updateOutputOrigin() {
        if let origin = enteredOutputs.reversed().compactMap({ outputs[$0] }).first {
            outputOrigin = origin
        }
    }

    private func createGLContext() throws {
        guard let display, let surface,
              let eglWindow = wl_egl_window_create(surface, width, height) else {
            throw WindowError("Could not create Wayland EGL window")
        }
        self.eglWindow = eglWindow
        let nativeDisplay = eglGetDisplay(UnsafeMutableRawPointer(display))
        eglDisplay = nativeDisplay
        var major: EGLint = 0
        var minor: EGLint = 0
        guard eglInitialize(nativeDisplay, &major, &minor) == EGL_TRUE else {
            throw WindowError("eglInitialize failed")
        }
        let attributes: [EGLint] = [
            EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
            EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT,
            EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8,
            EGL_NONE
        ]
        var config: EGLConfig?
        var count: EGLint = 0
        guard eglChooseConfig(nativeDisplay, attributes, &config, 1, &count) == EGL_TRUE, count > 0,
              eglBindAPI(EGLenum(EGL_OPENGL_API)) == EGL_TRUE else {
            throw WindowError("No EGL OpenGL window config available")
        }
        var contextAttributes: [EGLint] = [EGL_CONTEXT_MAJOR_VERSION, 3, EGL_CONTEXT_MINOR_VERSION, 3, EGL_NONE]
        guard let config,
              let context = eglCreateContext(nativeDisplay, config, nil, &contextAttributes) else {
            throw WindowError("eglCreateContext failed")
        }
        eglContext = context
        guard let eglSurface = eglCreateWindowSurface(nativeDisplay, config, UInt(bitPattern: eglWindow), nil) else {
            throw WindowError("eglCreateWindowSurface failed")
        }
        self.eglSurface = eglSurface
        guard eglMakeCurrent(nativeDisplay, eglSurface, eglSurface, context) == EGL_TRUE else {
            throw WindowError("eglMakeCurrent failed")
        }
        try createRenderer()
    }
}

struct WindowError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private var seatListenerStorage = wl_seat_listener(capabilities: seatCapabilities, name: seatName)
private var pointerListenerStorage: wl_pointer_listener = {
    var listener = wl_pointer_listener()
    listener.enter = pointerEnter
    listener.leave = pointerLeave
    listener.motion = pointerMotion
    listener.button = pointerButton
    listener.axis = pointerAxis
    listener.frame = pointerFrame
    listener.axis_source = pointerAxisSource
    listener.axis_stop = pointerAxisStop
    listener.axis_discrete = pointerAxisDiscrete
    listener.axis_value120 = pointerAxisValue120
    listener.axis_relative_direction = pointerAxisRelativeDirection
    return listener
}()
private var keyboardListenerStorage: wl_keyboard_listener = {
    var listener = wl_keyboard_listener()
    listener.keymap = keyboardKeymap
    listener.enter = keyboardEnter
    listener.leave = keyboardLeave
    listener.key = keyboardKey
    listener.modifiers = keyboardModifiers
    listener.repeat_info = keyboardRepeatInfo
    return listener
}()
private var registryListenerStorage = wl_registry_listener(global: registryGlobal, global_remove: registryRemove)
private var wmBaseListenerStorage = xdg_wm_base_listener(ping: wmBasePing)
private var layerSurfaceListenerStorage = zwlr_layer_surface_v1_listener(
    configure: layerSurfaceConfigure, closed: layerSurfaceClosed)
private var xdgSurfaceListenerStorage = xdg_surface_listener(configure: xdgSurfaceConfigure)
private var windowSurfaceListenerStorage: wl_surface_listener = {
    var listener = wl_surface_listener()
    listener.enter = windowSurfaceEnter
    listener.leave = windowSurfaceLeave
    return listener
}()
private var windowOutputListenerStorage = wl_output_listener(geometry: windowOutputGeometry, mode: windowOutputMode,
    done: windowOutputDone, scale: windowOutputScale, name: windowOutputName, description: windowOutputDescription)
private var toplevelListenerStorage = xdg_toplevel_listener(
    configure: toplevelConfigure, close: toplevelClose,
    configure_bounds: toplevelBounds, wm_capabilities: toplevelCapabilities)

private func waylandInterface(_ symbol: String) -> UnsafePointer<wl_interface>? {
    guard let address = dlsym(nil, symbol) else { return nil }
    return UnsafePointer(address.assumingMemoryBound(to: wl_interface.self))
}

private func registryGlobal(_ data: UnsafeMutableRawPointer?, _ registry: OpaquePointer?,
                            _ name: UInt32, _ interface: UnsafePointer<CChar>?, _ version: UInt32) {
    guard let data, let registry, let interface else { return }
    let window = Unmanaged<WaylandWindow>.fromOpaque(data).takeUnretainedValue()
    let interfaceName = String(cString: interface)
    if interfaceName == "wl_compositor" && window.compositor == nil {
        if let api = waylandInterface("wl_compositor_interface"),
           let raw = wl_registry_bind(registry, name, api, min(version, 4)) {
            window.compositor = OpaquePointer(raw)
        }
    } else if interfaceName == "xdg_wm_base" && window.wmBase == nil {
        if let api = waylandInterface("xdg_wm_base_interface"),
           let raw = wl_registry_bind(registry, name, api, min(version, 6)) {
            window.wmBase = OpaquePointer(raw)
        }
    } else if interfaceName == "zwlr_layer_shell_v1" && window.layerShell == nil {
        if let api = waylandInterface("zwlr_layer_shell_v1_interface"),
           let raw = wl_registry_bind(registry, name, api, min(version, 4)) {
            window.layerShell = OpaquePointer(raw)
        }
    } else if interfaceName == "wl_shm" && window.shm == nil {
        if let api = waylandInterface("wl_shm_interface"),
           let raw = wl_registry_bind(registry, name, api, min(version, 1)) {
            window.shm = OpaquePointer(raw)
            window.setupCursor()
        }
    } else if interfaceName == "wl_seat" && window.seat == nil {
        if let api = waylandInterface("wl_seat_interface"),
           let raw = wl_registry_bind(registry, name, api, min(version, 8)) {
            let seat = OpaquePointer(raw)
            window.seat = seat
            wl_seat_add_listener(seat, &seatListenerStorage, data)
        }
    } else if interfaceName == "wl_output" {
        if let api = waylandInterface("wl_output_interface"),
           let raw = wl_registry_bind(registry, name, api, min(version, 2)) {
            wl_output_add_listener(OpaquePointer(raw), &windowOutputListenerStorage, data)
        }
    }
}

private func registryRemove(_ data: UnsafeMutableRawPointer?, _ registry: OpaquePointer?, _ name: UInt32) {}
private func windowOutputGeometry(_ data: UnsafeMutableRawPointer?, _ output: OpaquePointer?, _ x: Int32, _ y: Int32, _ pw: Int32, _ ph: Int32, _ subpixel: Int32, _ make: UnsafePointer<CChar>?, _ model: UnsafePointer<CChar>?, _ transform: Int32) {
    guard let data, let output else { return }
    let window = Unmanaged<WaylandWindow>.fromOpaque(data).takeUnretainedValue()
    window.outputs[UInt(bitPattern: output)] = Vec2(x: Float(x), y: Float(y))
    window.updateOutputOrigin()
    zoomerDebug("wl_output geometry id=\(UInt(bitPattern: output)) origin=\(x),\(y) resolved=\(String(describing: window.outputOrigin))")
}
private func windowOutputMode(_ data: UnsafeMutableRawPointer?, _ output: OpaquePointer?, _ flags: UInt32, _ width: Int32, _ height: Int32, _ refresh: Int32) {}
private func windowOutputDone(_ data: UnsafeMutableRawPointer?, _ output: OpaquePointer?) {}
private func windowOutputScale(_ data: UnsafeMutableRawPointer?, _ output: OpaquePointer?, _ scale: Int32) {}
private func windowOutputName(_ data: UnsafeMutableRawPointer?, _ output: OpaquePointer?, _ name: UnsafePointer<CChar>?) {}
private func windowOutputDescription(_ data: UnsafeMutableRawPointer?, _ output: OpaquePointer?, _ description: UnsafePointer<CChar>?) {}
private func windowSurfaceEnter(_ data: UnsafeMutableRawPointer?, _ surface: OpaquePointer?, _ output: OpaquePointer?) {
    guard let data, let output else { return }
    let window = Unmanaged<WaylandWindow>.fromOpaque(data).takeUnretainedValue()
    let outputID = UInt(bitPattern: output)
    if !window.enteredOutputs.contains(outputID) { window.enteredOutputs.append(outputID) }
    window.updateOutputOrigin()
    zoomerDebug("surface entered output id=\(outputID), resolved origin=\(String(describing: window.outputOrigin))")
}
private func windowSurfaceLeave(_ data: UnsafeMutableRawPointer?, _ surface: OpaquePointer?, _ output: OpaquePointer?) {
    guard let data, let output else { return }
    let window = Unmanaged<WaylandWindow>.fromOpaque(data).takeUnretainedValue()
    let outputID = UInt(bitPattern: output)
    window.enteredOutputs.removeAll { $0 == outputID }
    window.updateOutputOrigin()
    zoomerDebug("surface left output id=\(outputID), retaining resolved origin=\(String(describing: window.outputOrigin))")
}

private func wmBasePing(_ data: UnsafeMutableRawPointer?, _ wmBase: OpaquePointer?, _ serial: UInt32) {
    if let wmBase { xdg_wm_base_pong(wmBase, serial) }
}

private func xdgSurfaceConfigure(_ data: UnsafeMutableRawPointer?, _ surface: OpaquePointer?, _ serial: UInt32) {
    guard let data, let surface else { return }
    xdg_surface_ack_configure(surface, serial)
    let window = Unmanaged<WaylandWindow>.fromOpaque(data).takeUnretainedValue()
    window.configured = true
    wl_surface_commit(window.surface)
}

private func layerSurfaceConfigure(_ data: UnsafeMutableRawPointer?, _ surface: OpaquePointer?,
                                   _ serial: UInt32, _ width: UInt32, _ height: UInt32) {
    guard let data, let surface else { return }
    let window = Unmanaged<WaylandWindow>.fromOpaque(data).takeUnretainedValue()
    zwlr_layer_surface_v1_ack_configure(surface, serial)
    window.resizeSurface(width: Int32(clamping: width), height: Int32(clamping: height))
    window.configured = true
}

private func layerSurfaceClosed(_ data: UnsafeMutableRawPointer?, _ surface: OpaquePointer?) {
    guard let data else { return }
    Unmanaged<WaylandWindow>.fromOpaque(data).takeUnretainedValue().closing = true
}

private func toplevelConfigure(_ data: UnsafeMutableRawPointer?, _ toplevel: OpaquePointer?,
                               _ width: Int32, _ height: Int32, _ states: UnsafeMutablePointer<wl_array>?) {
    guard let data else { return }
    let window = Unmanaged<WaylandWindow>.fromOpaque(data).takeUnretainedValue()
    window.resizeSurface(width: width, height: height)
}

private func toplevelClose(_ data: UnsafeMutableRawPointer?, _ toplevel: OpaquePointer?) {
    guard let data else { return }
    Unmanaged<WaylandWindow>.fromOpaque(data).takeUnretainedValue().closing = true
}
private func toplevelBounds(_ data: UnsafeMutableRawPointer?, _ toplevel: OpaquePointer?, _ width: Int32, _ height: Int32) {}
private func toplevelCapabilities(_ data: UnsafeMutableRawPointer?, _ toplevel: OpaquePointer?, _ capabilities: UnsafeMutablePointer<wl_array>?) {}


private func seatCapabilities(_ data: UnsafeMutableRawPointer?, _ seat: OpaquePointer?, _ capabilities: UInt32) {
    guard let data, let seat else { return }
    let window = Unmanaged<WaylandWindow>.fromOpaque(data).takeUnretainedValue()
    if capabilities & 1 != 0 && window.pointer == nil,
       let pointer = wl_seat_get_pointer(seat) {
        window.pointer = pointer
        wl_pointer_add_listener(pointer, &pointerListenerStorage, data)
        window.setupCursor()
    }
    if capabilities & 1 == 0, let pointer = window.pointer {
        wl_pointer_destroy(pointer)
        window.pointer = nil
    }
    if capabilities & 2 != 0 && window.keyboard == nil,
       let keyboard = wl_seat_get_keyboard(seat) {
        window.keyboard = keyboard
        wl_keyboard_add_listener(keyboard, &keyboardListenerStorage, data)
    }
    if capabilities & 2 == 0, let keyboard = window.keyboard {
        wl_keyboard_destroy(keyboard)
        window.keyboard = nil
    }
}

private func seatName(_ data: UnsafeMutableRawPointer?, _ seat: OpaquePointer?, _ name: UnsafePointer<CChar>?) {}
private func pointerEnter(_ data: UnsafeMutableRawPointer?, _ pointer: OpaquePointer?, _ serial: UInt32, _ surface: OpaquePointer?, _ x: wl_fixed_t, _ y: wl_fixed_t) {
    guard let data else { return }
    let window = Unmanaged<WaylandWindow>.fromOpaque(data).takeUnretainedValue()
    if let pointer { window.setCrosshair(pointer: pointer, serial: serial) }
    window.pointerMoved(Vec2(x: Float(wl_fixed_to_double(x)), y: Float(wl_fixed_to_double(y))))
}
private func pointerLeave(_ data: UnsafeMutableRawPointer?, _ pointer: OpaquePointer?, _ serial: UInt32, _ surface: OpaquePointer?) {}
private func pointerMotion(_ data: UnsafeMutableRawPointer?, _ pointer: OpaquePointer?, _ time: UInt32, _ x: wl_fixed_t, _ y: wl_fixed_t) {
    guard let data else { return }
    Unmanaged<WaylandWindow>.fromOpaque(data).takeUnretainedValue()
        .pointerMoved(Vec2(x: Float(wl_fixed_to_double(x)), y: Float(wl_fixed_to_double(y))))
}
private func pointerButton(_ data: UnsafeMutableRawPointer?, _ pointer: OpaquePointer?, _ serial: UInt32,
                           _ time: UInt32, _ button: UInt32, _ state: UInt32) {
    guard button == 0x110, let data else { return }
    let window = Unmanaged<WaylandWindow>.fromOpaque(data).takeUnretainedValue()
    window.dragging = state == 1
    if window.dragging { window.pendingDragDelta = Vec2() }
}
private func pointerAxis(_ data: UnsafeMutableRawPointer?, _ pointer: OpaquePointer?, _ time: UInt32, _ axis: UInt32, _ value: wl_fixed_t) {
    guard axis == 0, let data else { return }
    let window = Unmanaged<WaylandWindow>.fromOpaque(data).takeUnretainedValue()
    window.axisScrollSteps -= Float(wl_fixed_to_double(value)) / 15
}
private func pointerFrame(_ data: UnsafeMutableRawPointer?, _ pointer: OpaquePointer?) {
    guard let data else { return }
    Unmanaged<WaylandWindow>.fromOpaque(data).takeUnretainedValue().finishPointerFrame()
}
private func pointerAxisSource(_ data: UnsafeMutableRawPointer?, _ pointer: OpaquePointer?, _ source: UInt32) {}
private func pointerAxisStop(_ data: UnsafeMutableRawPointer?, _ pointer: OpaquePointer?, _ time: UInt32, _ axis: UInt32) {}
private func pointerAxisDiscrete(_ data: UnsafeMutableRawPointer?, _ pointer: OpaquePointer?, _ axis: UInt32, _ discrete: Int32) {
    guard axis == 0, let data else { return }
    Unmanaged<WaylandWindow>.fromOpaque(data).takeUnretainedValue().discreteScrollSteps -= Float(discrete)
}
private func pointerAxisValue120(_ data: UnsafeMutableRawPointer?, _ pointer: OpaquePointer?, _ axis: UInt32, _ value120: Int32) {
    guard axis == 0, let data else { return }
    Unmanaged<WaylandWindow>.fromOpaque(data).takeUnretainedValue().highResolutionScrollSteps -= Float(value120) / 120
}
private func pointerAxisRelativeDirection(_ data: UnsafeMutableRawPointer?, _ pointer: OpaquePointer?, _ axis: UInt32, _ direction: UInt32) {}
private func keyboardKeymap(_ data: UnsafeMutableRawPointer?, _ keyboard: OpaquePointer?, _ format: UInt32, _ fd: Int32, _ size: UInt32) { _ = close(fd) }
private func keyboardEnter(_ data: UnsafeMutableRawPointer?, _ keyboard: OpaquePointer?, _ serial: UInt32, _ surface: OpaquePointer?, _ keys: UnsafeMutablePointer<wl_array>?) {}
private func keyboardLeave(_ data: UnsafeMutableRawPointer?, _ keyboard: OpaquePointer?, _ serial: UInt32, _ surface: OpaquePointer?) {}
private func keyboardKey(_ data: UnsafeMutableRawPointer?, _ keyboard: OpaquePointer?, _ serial: UInt32,
                         _ time: UInt32, _ key: UInt32, _ state: UInt32) {
    guard let data else { return }
    let window = Unmanaged<WaylandWindow>.fromOpaque(data).takeUnretainedValue()
    if key == 29 || key == 97 { window.ctrlDown = state == 1 }
    if state == 1 { window.pendingKeys.append(key) }
}
private func keyboardModifiers(_ data: UnsafeMutableRawPointer?, _ keyboard: OpaquePointer?, _ serial: UInt32,
                               _ depressed: UInt32, _ latched: UInt32, _ locked: UInt32, _ group: UInt32) {}
private func keyboardRepeatInfo(_ data: UnsafeMutableRawPointer?, _ keyboard: OpaquePointer?, _ rate: Int32, _ delay: Int32) {}
