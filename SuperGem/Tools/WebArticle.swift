import Foundation
import Darwin

/// Only addresses typed in this turn are candidates. Never follow a URL supplied
/// by the model, a retrieved page, an attachment, or an earlier conversation.
struct ArticleLinks {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    let urls: [URL]
    let request: String

    init(_ text: String) {
        let input = text.replacingOccurrences(of: #"\:"#, with: ":").replacingOccurrences(of: #"\/"#, with: "/")
        var found: [URL] = []
        var prompt = input
        let matches = Self.detector?.matches(in: input, range: NSRange(input.startIndex..., in: input)) ?? []
        for match in matches.reversed() {
            guard let range = Range(match.range, in: input),
                  let url = match.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  input[range].lowercased().hasPrefix("http") else { continue }
            prompt.replaceSubrange(range, with: " ")
            if !found.contains(url) { found.append(url) }
        }
        urls = found.reversed()
        request = prompt.lowercased()
    }

    /// An explicit, single-page reading task can be dispatched before inference.
    /// A link on its own or a request to store a link isn't a request to open it.
    var direct: URL? {
        guard urls.count == 1, !forbidsReading,
              request.range(of: #"\b(?:прочита[йт]\w*|перескаж\w*|перевед\w*|суммариз\w*|резюмиру\w*|выжимк\w*|кратк\w* содержание|разбер\w*|о ч[её]м|что (?:здесь|там|в статье|по ссылке)|read|summari[sz]e|translate|tldr|tl;dr)\b"#, options: .regularExpression) != nil
        else { return nil }
        return urls.first
    }

    var forbidsReading: Bool {
        request.range(of: #"\b(?:не (?:надо |нужно |стоит )?(?:открыва|открыт|чита|прочита|переход|заход|загружа|ходи|используй интернет|лезь)|без (?:перехода|интернета|открытия)|do not (?:open|read|visit|fetch)|don['’]t (?:open|read|visit|fetch))"#, options: .regularExpression) != nil
    }

    func resolve(_ argument: String) throws -> URL {
        guard !forbidsReading, let url = urls.first(where: { $0.absoluteString == argument }) else {
            throw SuperGemError("Можно прочитать только ссылку из текущего сообщения пользователя.")
        }
        return url
    }
}

struct WebArticle: Sendable {
    let url: URL
    let title: String
    let text: String
    static let maxBytes = 4 * 1024 * 1024

    static func budget(_ limit: Int) -> Int { min(18_000, max(1_600, limit * 5 / 4)) }

    /// Keep a lead and excerpts throughout a long article, including the conclusion.
    /// Pass whole paragraphs where possible so tables and short headings stay intact.
    func evidence(bytes: Int) throws -> String {
        let shortened = text.utf8.count > bytes
        let snippet = shortened ? Self.excerpts(text, bytes: bytes) : text
        return try toolJSON(["provider": shortened ? "Страница · выдержки" : "Страница",
                             "results": [["url": url.absoluteString, "title": title, "snippet": snippet]]])
    }

    static func excerpts(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        let parts = text.split(whereSeparator: \.isNewline).map(String.init)
        var selected = Set<Int>()
        var remaining = bytes
        func take(_ index: Int) {
            let cost = parts[index].utf8.count + 1
            if cost <= remaining, selected.insert(index).inserted { remaining -= cost }
        }
        for i in parts.indices.prefix(2) { take(i) }
        if let last = parts.indices.last { take(last) }
        for i in parts.indices where parts[i].utf8.count < 90 && remaining > bytes / 2 {
            take(i)
        }
        // Spread the rest across sections before filling gaps from the beginning.
        var stride = parts.count / 2
        while stride > 0 {
            for i in Swift.stride(from: stride, to: parts.count, by: stride) { take(i) }
            stride /= 2
        }
        if remaining > bytes / 2 {
            // Long unbroken paragraphs need a word boundary instead.
            let words = text.split(whereSeparator: \.isWhitespace)
            var output = [Substring]()
            var space = bytes
            for word in words {
                guard word.utf8.count + 1 <= space else { break }
                space -= word.utf8.count + 1
                output.append(word)
            }
            if !output.isEmpty { return output.joined(separator: " ") }
            return String(decoding: text.utf8.prefix(max(0, bytes - 3)), as: UTF8.self)
        }
        return selected.sorted().map { parts[$0] }.joined(separator: "\n")
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    static func fetch(_ url: URL) async throws -> Self {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 25
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var target = url
        for _ in 0...4 {
            try Task.checkCancellation()
            let host = try publicHost(target)
            try await checkAddresses(host)
            try Task.checkCancellation()
            var request = URLRequest(url: target)
            request.setValue("text/html, application/xhtml+xml, text/plain", forHTTPHeaderField: "Accept")
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw SuperGemError("Сайт не вернул страницу.") }
            if [301, 302, 303, 307, 308].contains(http.statusCode),
               let location = http.value(forHTTPHeaderField: "Location"),
               let next = URL(string: location, relativeTo: target)?.absoluteURL {
                target = next
                continue
            }
            guard http.statusCode == 200 else {
                throw SuperGemError("Сайт вернул HTTP \(http.statusCode). Содержимое страницы недоступно.")
            }
            let mime = response.mimeType?.lowercased() ?? ""
            guard ["text/html", "application/xhtml+xml", "text/plain"].contains(mime) else {
                throw SuperGemError("По ссылке нет текстовой или HTML-страницы.")
            }
            let tooLarge = SuperGemError("Страница больше 4 МБ. Вставьте нужный фрагмент в чат.")
            guard response.expectedContentLength <= maxBytes else { throw tooLarge }
            var data = Data()
            for try await byte in bytes {
                guard data.count < maxBytes else { throw tooLarge }
                if data.count.isMultiple(of: 16384) { try Task.checkCancellation() }
                data.append(byte)
            }
            try Task.checkCancellation()
            let encoding = response.textEncodingName?.lowercased()
            let input = String(data: data, encoding: .utf8) ??
                String(data: data, encoding: encoding == "windows-1251" ? .windowsCP1251 : .isoLatin1)
            guard let input, !input.contains("\0") else { throw SuperGemError("Страница не содержит читаемого текста.") }
            let page: (title: String, text: String)
            if mime == "text/plain" { page = (host, input.trimmingCharacters(in: .whitespacesAndNewlines)) }
            else { page = try ArticleText.extract(input) }
            guard !page.text.isEmpty else { throw SuperGemError("Нет доступного текста. Вставьте статью в чат.") }
            return Self(url: target, title: page.title.isEmpty ? host : String(page.title.prefix(240)), text: page.text)
        }
        throw SuperGemError("Слишком много перенаправлений при чтении страницы.")
    }

    static func publicHost(_ url: URL) throws -> String {
        var ip = in_addr()
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, url.absoluteString.utf8.count <= 4096,
              let host = url.host?.lowercased(), host.contains("."), !host.hasSuffix("."),
              host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }),
              ![".local", ".localhost", ".internal", ".lan", ".home.arpa"].contains(where: host.hasSuffix),
              inet_aton(host, &ip) == 0 else {
            throw SuperGemError("Для чтения нужна публичная HTTPS-ссылка на сайт без логина и пароля.")
        }
        return host
    }

    private static func checkAddresses(_ host: String) async throws {
        try await Task.detached(priority: .userInitiated) {
            var head: UnsafeMutablePointer<addrinfo>?
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            guard getaddrinfo(host, "443", &hints, &head) == 0, let head else {
                throw SuperGemError("Не удалось найти сайт. Проверьте адрес и подключение к интернету.")
            }
            defer { freeaddrinfo(head) }
            var current: UnsafeMutablePointer<addrinfo>? = head
            while let address = current?.pointee {
                guard let socket = address.ai_addr, isPublic(socket) else {
                    throw SuperGemError("Чтение страниц в локальной сети недоступно.")
                }
                current = address.ai_next
            }
        }.value
    }

    private static func isPublic(_ address: UnsafePointer<sockaddr>) -> Bool {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            var raw = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            return withUnsafeBytes(of: &raw) { p in
                isPublicIPv4(p[0], p[1])
            }
        case AF_INET6:
            var raw = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            return withUnsafeBytes(of: &raw) { p in
                if p.prefix(10).allSatisfy({ $0 == 0 }), p[10] == 255, p[11] == 255 {
                    return isPublicIPv4(p[12], p[13])
                }
                if p.prefix(12).elementsEqual([0, 100, 255, 155, 0, 0, 0, 0, 0, 0, 0, 0]) {
                    return isPublicIPv4(p[12], p[13])
                }
                return p[0] & 0xe0 == 0x20
            }
        default: return false
        }
    }

    static func isPublicIPv4(_ first: UInt8, _ second: UInt8) -> Bool {
        first > 0 && first < 224 && first != 10 && first != 127 &&
        !(first == 100 && (64...127).contains(second)) && !(first == 169 && second == 254) &&
        !(first == 172 && (16...31).contains(second)) && !(first == 192 && second == 168) &&
        !(first == 198 && (18...19).contains(second))
    }
}
