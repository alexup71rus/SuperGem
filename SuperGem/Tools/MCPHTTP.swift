import Foundation
import Security

struct ManualMCPServer: Codable, Identifiable {
    var id = UUID()
    let name: String
    let url: URL

    var secretAccount: String { "mcp." + id.uuidString }
}

func validMCPEndpoint(_ url: URL) -> Bool {
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
    return parts.scheme?.lowercased() == "https"
        && parts.host?.isEmpty == false && parts.user == nil && parts.password == nil && parts.fragment == nil
}

enum ToolSecrets {
    private static let service = "SuperGem.tools"

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func get(_ account: String) -> String? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String?, account: String) throws {
        let request = query(account)
        if let value {
            let data = Data(value.utf8)
            let status = SecItemUpdate(request as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status == errSecSuccess { return }
            if status == errSecItemNotFound {
                var newItem = request
                newItem[kSecValueData as String] = data
                newItem[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                if SecItemAdd(newItem as CFDictionary, nil) == errSecSuccess { return }
            }
        } else {
            let status = SecItemDelete(request as CFDictionary)
            if status == errSecSuccess || status == errSecItemNotFound { return }
        }
        throw SuperGemError("Не удалось обновить токен в Связке ключей.")
    }
}

final class ToolNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum MCPHTTP {
    private static let versions = ["2025-11-25", "2025-06-18", "2025-03-26"]

    static func list(url: URL, token: String?) async throws -> String {
        try await withConnection(url: url, token: token) { connection in
            var tools: [[String: Any]] = []
            var cursor: String?
            var visited = Set<String>()
            repeat {
                let page = try await connection.rpc("tools/list", params: cursor.map { ["cursor": $0] } ?? [:])
                guard let entries = page["tools"] as? [[String: Any]] else {
                    throw SuperGemError("Сервер MCP вернул неверный список инструментов.")
                }
                tools += entries
                cursor = page["nextCursor"] as? String
                if let cursor, !visited.insert(cursor).inserted {
                    throw SuperGemError("Сервер MCP повторил страницу списка.")
                }
            } while cursor != nil && visited.count < 5
            return try toolJSON(["tools": tools, "truncated": cursor != nil])
        }
    }

    static func call(url: URL, token: String?, name: String, args: [String: Any]) async throws -> String {
        try await withConnection(url: url, token: token) { connection in
            let result = try await connection.rpc("tools/call", params: ["name": name, "arguments": args])
            return try toolJSON(result)
        }
    }

    private static func withConnection(url: URL, token: String?,
                                       operation: (Connection) async throws -> String) async throws -> String {
        guard validMCPEndpoint(url) else { throw SuperGemError("Недопустимый адрес MCP.") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 35
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration, delegate: ToolNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var connection = Connection(http: session, url: url, token: token)
        let (handshake, response) = try await connection.post(
            "initialize", params: [
                "protocolVersion": versions[0], "capabilities": [String: Any](),
                "clientInfo": ["name": "SuperGem", "version": "1.0"]
            ], id: UUID().uuidString
        )
        guard let version = handshake?["protocolVersion"] as? String, versions.contains(version) else {
            throw SuperGemError("Сервер MCP использует неподдерживаемую версию протокола.")
        }
        connection.version = version
        connection.sessionID = response.value(forHTTPHeaderField: "Mcp-Session-Id")
        do {
            _ = try await connection.post("notifications/initialized", params: [:], id: nil)
            let result = try await operation(connection)
            await connection.close()
            return result
        } catch {
            if !Task.isCancelled { await connection.close() }
            throw error
        }
    }

    private struct Connection {
        let http: URLSession
        let url: URL
        let token: String?
        var version: String?
        var sessionID: String?

        private func request(method: String) -> URLRequest {
            var request = URLRequest(url: url)
            request.httpMethod = method
            if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
            if let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
            if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
            return request
        }

        func close() async {
            guard sessionID != nil else { return }
            var request = request(method: "DELETE")
            request.timeoutInterval = 2
            _ = try? await http.bytes(for: request)
        }

        func rpc(_ method: String, params: [String: Any]) async throws -> [String: Any] {
            let (result, _) = try await post(method, params: params, id: UUID().uuidString)
            guard let result else { throw SuperGemError("Пустой ответ сервера MCP.") }
            return result
        }

        func post(_ method: String, params: [String: Any], id: String?) async throws -> ([String: Any]?, HTTPURLResponse) {
            var request = request(method: "POST")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            var payload: [String: Any] = ["jsonrpc": "2.0", "method": method]
            if !params.isEmpty { payload["params"] = params }
            if let id { payload["id"] = id }
            request.httpBody = try JSONSerialization.data(withJSONObject: payload)

            let (bytes, response) = try await http.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let httpResponse = response as? HTTPURLResponse else {
                throw SuperGemError("Нет ответа сервера MCP.")
            }
            guard (200..<300).contains(httpResponse.statusCode) else {
                throw SuperGemError("Ответ сервера MCP: HTTP \(httpResponse.statusCode).")
            }
            guard let id else { return (nil, httpResponse) }

            let maxBytes = 512_000
            var data = Data()
            if httpResponse.mimeType == "text/event-stream" {
                var event = Data()
                var count = 0
                for try await byte in bytes {
                    count += 1
                    guard count <= maxBytes else { throw SuperGemError("Ответ MCP слишком большой.") }
                    if byte != 10 {
                        data.append(byte)
                        continue
                    }
                    if data.last == 13 { data.removeLast() }
                    if data.isEmpty {
                        if !event.isEmpty, let result = try Self.parse(event, id: id) { return (result, httpResponse) }
                        event.removeAll(keepingCapacity: true)
                    } else if data.starts(with: "data:".utf8) {
                        var field = data.dropFirst(5)
                        if field.first == 32 { field = field.dropFirst() }
                        if !event.isEmpty { event.append(10) }
                        event.append(contentsOf: field)
                    }
                    data.removeAll(keepingCapacity: true)
                }
                if !event.isEmpty, let result = try Self.parse(event, id: id) { return (result, httpResponse) }
            } else {
                for try await byte in bytes {
                    guard data.count < maxBytes else { throw SuperGemError("Ответ MCP слишком большой.") }
                    data.append(byte)
                }
                if let result = try Self.parse(data, id: id) { return (result, httpResponse) }
            }
            throw SuperGemError("Сервер MCP не вернул ответ на запрос.")
        }

        private static func parse(_ data: Data, id: String) throws -> [String: Any]? {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["id"] as? String == id else { return nil }
            if let error = object["error"] as? [String: Any] {
                let message = error["message"] as? String ?? "Неизвестная ошибка"
                throw SuperGemError("Ошибка MCP: \(String(message.prefix(300)))")
            }
            return object["result"] as? [String: Any]
        }
    }
}
