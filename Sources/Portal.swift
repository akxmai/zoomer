import Foundation
import CGIO

struct PortalError: Error, CustomStringConvertible {
    let description: String
}

/// Implements the portal's request/response handshake and returns a duplicated
/// PipeWire remote FD plus the selected stream node ID.
final class ScreenCastPortal {
    private var connection: OpaquePointer?
    private var tokenNumber: UInt64 = 0
    private var activeSessionPath: String?
    private let restoreTokenURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/state/zoomer/screencast-token")

    init() throws {
        var error: UnsafeMutablePointer<GError>?
        guard let bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nil, &error) else {
            throw Self.takeError(&error, fallback: "Could not connect to the session bus")
        }
        connection = bus
    }

    deinit {
        if let connection, let activeSessionPath, let parameters = try? parse("()") {
            var error: UnsafeMutablePointer<GError>?
            if let reply = g_dbus_connection_call_sync(
                connection, "org.freedesktop.portal.Desktop", activeSessionPath,
                "org.freedesktop.portal.Session", "Close", parameters, nil,
                GDBusCallFlags(rawValue: 0), 1000, nil, &error) {
                g_variant_unref(reply)
            }
            if let error { g_error_free(error) }
            g_variant_unref(parameters)
        }
        if let connection { g_object_unref(UnsafeMutableRawPointer(connection)) }
    }

    private static func takeError(_ error: inout UnsafeMutablePointer<GError>?, fallback: String) -> PortalError {
        guard let error else { return PortalError(description: fallback) }
        let message = String(cString: error.pointee.message)
        g_error_free(error)
        return PortalError(description: message)
    }

    private func parse(_ text: String) throws -> OpaquePointer {
        var error: UnsafeMutablePointer<GError>?
        guard let value = g_variant_parse(nil, text, nil, nil, &error) else {
            let detail = Self.takeError(&error, fallback: "Invalid D-Bus variant")
            throw PortalError(description: "\(detail.description): \(text)")
        }
        return value
    }

    private func uint32Property(_ name: String) -> UInt32? {
        guard let connection, let parameters = try? parse("('org.freedesktop.portal.ScreenCast', '\(name)')") else { return nil }
        defer { g_variant_unref(parameters) }
        var error: UnsafeMutablePointer<GError>?
        guard let reply = g_dbus_connection_call_sync(
            connection, "org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop",
            "org.freedesktop.DBus.Properties", "Get", parameters, nil,
            GDBusCallFlags(rawValue: 0), 3000, nil, &error) else {
            if let error { g_error_free(error) }
            return nil
        }
        defer { g_variant_unref(reply) }
        guard let wrapped = g_variant_get_child_value(reply, 0),
              let value = g_variant_get_variant(wrapped) else { return nil }
        defer { g_variant_unref(wrapped); g_variant_unref(value) }
        return UInt32(g_variant_get_uint32(value))
    }

    private func rawCall(_ method: String, parameters: OpaquePointer,
                         unixFDs: Bool = false) throws -> (OpaquePointer, UnsafeMutablePointer<GUnixFDList>?) {
        guard let connection else { throw PortalError(description: "Portal is not connected") }
        var error: UnsafeMutablePointer<GError>?
        var outFDs: UnsafeMutablePointer<GUnixFDList>?
        let reply: OpaquePointer?
        if unixFDs {
            reply = g_dbus_connection_call_with_unix_fd_list_sync(
                connection, "org.freedesktop.portal.Desktop",
                "/org/freedesktop/portal/desktop", "org.freedesktop.portal.ScreenCast",
                method, parameters, nil, GDBusCallFlags(rawValue: 0), -1,
                nil, &outFDs, nil, &error)
        } else {
            reply = g_dbus_connection_call_sync(
                connection, "org.freedesktop.portal.Desktop",
                "/org/freedesktop/portal/desktop", "org.freedesktop.portal.ScreenCast",
                method, parameters, nil, GDBusCallFlags(rawValue: 0), -1, nil, &error)
        }
        guard let reply else {
            throw Self.takeError(&error, fallback: "Portal call \(method) failed")
        }
        return (reply, outFDs)
    }

    private final class ResponseWaiter {
        let loop = g_main_loop_new(nil, 0)!
        var status: UInt32 = UInt32.max
        var results: OpaquePointer?
        var expectedPath: String?
        var responsePath: String?
        deinit {
            if let results { g_variant_unref(results) }
            g_main_loop_unref(loop)
        }
    }

    private func request(_ method: String, parameters: OpaquePointer) throws -> OpaquePointer {
        guard let connection else { throw PortalError(description: "Portal is not connected") }
        let waiter = ResponseWaiter()
        let userdata = Unmanaged.passUnretained(waiter).toOpaque()
        let subscription = g_dbus_connection_signal_subscribe(
            connection, "org.freedesktop.portal.Desktop",
            "org.freedesktop.portal.Request", "Response", nil, nil,
            GDBusSignalFlags(rawValue: 0),
            { _, _, objectPath, _, _, parameters, userdata in
                guard let parameters, let userdata else { return }
                let waiter = Unmanaged<ResponseWaiter>.fromOpaque(userdata).takeUnretainedValue()
                let path = objectPath.map { String(cString: $0) } ?? ""
                if let expected = waiter.expectedPath, expected != path { return }
                let status = g_variant_get_child_value(parameters, 0)!
                waiter.status = g_variant_get_uint32(status)
                g_variant_unref(status)
                waiter.results = g_variant_get_child_value(parameters, 1)
                waiter.responsePath = path
                g_main_loop_quit(waiter.loop)
            }, userdata, nil)
        defer { g_dbus_connection_signal_unsubscribe(connection, subscription) }

        let (reply, _) = try rawCall(method, parameters: parameters)
        let handleValue = g_variant_get_child_value(reply, 0)!
        waiter.expectedPath = String(cString: g_variant_get_string(handleValue, nil))
        g_variant_unref(handleValue)
        g_variant_unref(reply)
        if let responsePath = waiter.responsePath, responsePath != waiter.expectedPath {
            if let results = waiter.results { g_variant_unref(results) }
            waiter.results = nil
            waiter.status = UInt32.max
        }
        if waiter.status == UInt32.max { g_main_loop_run(waiter.loop) }
        guard waiter.status == 0, let results = waiter.results else {
            throw PortalError(description: "Screen capture request \(method) was cancelled or failed (\(waiter.status))")
        }
        waiter.results = nil
        return results
    }

    private func nextToken() -> String {
        tokenNumber &+= 1
        return "zoomer_\(getpid())_\(tokenNumber)"
    }

    private func readRestoreToken() -> String? {
        guard let token = try? String(contentsOf: restoreTokenURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty,
              token.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-.")).contains($0) }) else {
            return nil
        }
        return token
    }

    private func saveRestoreToken(_ token: String) {
        do {
            let directory = restoreTokenURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory,
                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data(token.utf8).write(to: restoreTokenURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: restoreTokenURL.path)
        } catch {
            fputs("Zoomer: Could not store the ScreenCast restore token: \(error)\n", stderr)
        }
    }

    func begin(rememberPermission: Bool = false) throws -> (remoteFD: Int32, nodeID: UInt32, pipewireSerial: UInt64?) {
        let token = nextToken()
        let availableSources = uint32Property("AvailableSourceTypes") ?? 1
        let requestedSources = availableSources & 3
        guard requestedSources != 0 else {
            throw PortalError(description: "The ScreenCast portal offers no monitor or window sources")
        }
        let availableCursors = uint32Property("AvailableCursorModes") ?? 1
        let cursorMode: UInt32
        if availableCursors & 1 != 0 { cursorMode = 1 }
        else if availableCursors & 4 != 0 { cursorMode = 4 }
        else if availableCursors & 2 != 0 { cursorMode = 2 }
        else { cursorMode = 1 }
        let create = try parse("({'handle_token': <'\(token)_create'>, 'session_handle_token': <'\(token)_session'>},)")
        let createResults = try request("CreateSession", parameters: create)
        g_variant_unref(create)
        defer { g_variant_unref(createResults) }

        guard let sessionValue = g_variant_lookup_value(createResults, "session_handle", nil) else {
            throw PortalError(description: "Portal CreateSession response omitted session_handle")
        }
        let sessionPath = String(cString: g_variant_get_string(sessionValue, nil))
        activeSessionPath = sessionPath
        g_variant_unref(sessionValue)

        var selectOptions = "'handle_token': <'\(token)_select'>, 'types': <uint32 \(requestedSources)>, 'multiple': <false>, 'cursor_mode': <uint32 \(cursorMode)>"
        if rememberPermission, (uint32Property("version") ?? 1) >= 4 {
            selectOptions += ", 'persist_mode': <uint32 2>"
            if let restoreToken = readRestoreToken() {
                selectOptions += ", 'restore_token': <'\(restoreToken)'>"
            }
        }
        let select = try parse("(objectpath '\(sessionPath)', @a{sv} {\(selectOptions)})")
        let selected = try request("SelectSources", parameters: select)
        g_variant_unref(select)
        g_variant_unref(selected)

        let start = try parse("(objectpath '\(sessionPath)', '', {'handle_token': <'\(token)_start'>})")
        let started = try request("Start", parameters: start)
        g_variant_unref(start)
        defer { g_variant_unref(started) }
        if rememberPermission, let value = g_variant_lookup_value(started, "restore_token", nil) {
            let restoreToken = String(cString: g_variant_get_string(value, nil))
            g_variant_unref(value)
            saveRestoreToken(restoreToken)
        }

        guard let streams = g_variant_lookup_value(started, "streams", nil),
              g_variant_n_children(streams) > 0,
              let stream = g_variant_get_child_value(streams, 0),
              let node = g_variant_get_child_value(stream, 0) else {
            throw PortalError(description: "Portal Start response contained no capture stream")
        }
        let nodeID = g_variant_get_uint32(node)
        g_variant_unref(node)
        let streamProperties = g_variant_get_child_value(stream, 1)!
        var pipewireSerial: UInt64?
        if let serialValue = g_variant_lookup_value(streamProperties, "pipewire-serial", nil) {
            pipewireSerial = UInt64(g_variant_get_uint64(serialValue))
            g_variant_unref(serialValue)
        }
        g_variant_unref(streamProperties)
        g_variant_unref(stream)
        g_variant_unref(streams)

        let openParams = try parse("(objectpath '\(sessionPath)', @a{sv} {})")
        let (fdReply, fdList) = try rawCall("OpenPipeWireRemote", parameters: openParams, unixFDs: true)
        g_variant_unref(openParams)
        defer {
            g_variant_unref(fdReply)
            if let fdList { g_object_unref(UnsafeMutableRawPointer(fdList)) }
        }
        guard let fdList else { throw PortalError(description: "Portal returned no PipeWire FD list") }
        let fdHandleValue = g_variant_get_child_value(fdReply, 0)!
        let fdHandle = Int32(g_variant_get_handle(fdHandleValue))
        g_variant_unref(fdHandleValue)
        var error: UnsafeMutablePointer<GError>?
        let remoteFD = g_unix_fd_list_get(fdList, fdHandle, &error)
        guard remoteFD >= 0 else {
            throw Self.takeError(&error, fallback: "Could not get PipeWire remote FD")
        }
        return (remoteFD, nodeID, pipewireSerial)
    }
}
