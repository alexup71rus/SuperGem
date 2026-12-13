import Foundation
import CryptoKit
import Combine

struct ModelProjector: Codable, Hashable, Sendable {
    let file: String
    let size: Int64
    let sha256: String
}

private struct ModelAsset: Sendable {
    let repo: String
    let file: String
    let size: Int64
    let sha256: String

    var localURL: URL { ModelFile.directory.appendingPathComponent(sha256 + ".gguf") }
    var downloadURL: URL { URL(string: "https://huggingface.co")!.appending(path: repo).appending(path: "resolve/main").appending(path: file) }
    var isInstalled: Bool {
        guard let values = try? localURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, values.fileSize == Int(exactly: size),
              let handle = try? FileHandle(forReadingFrom: localURL) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 4)) == Data("GGUF".utf8)
    }
}

struct ModelFile: Identifiable, Codable, Hashable, Sendable {
    let title: String
    let repo: String
    let file: String
    let size: Int64
    let sha256: String
    var family: ModelFamily
    var projector: ModelProjector? = nil
    var id: String { sha256 }
    var formattedSize: String { Self.format(size + (projector?.size ?? 0)) }
    var formattedWeightSize: String { Self.format(size) }
    var formattedProjectorSize: String? { projector.map { Self.format($0.size) } }
    var formattedInstalledSize: String { Self.format(size + (projectorURL == nil ? 0 : (projector?.size ?? 0))) }
    var downloadURL: URL { weight.downloadURL }
    var localURL: URL { weight.localURL }
    var projectorURL: URL? { projection.flatMap { $0.isInstalled ? $0.localURL : nil } }
    var requiresDownload: Bool { !weight.isInstalled || (projector != nil && projectorURL == nil) }
    fileprivate var weight: ModelAsset { .init(repo: repo, file: file, size: size, sha256: sha256) }
    fileprivate var projection: ModelAsset? {
        projector.map { .init(repo: repo, file: $0.file, size: $0.size, sha256: $0.sha256) }
    }
    fileprivate var assets: [ModelAsset] { [weight] + (projection.map { [$0] } ?? []) }
    static var directory: URL {
        URL.applicationSupportDirectory.appendingPathComponent("Models", isDirectory: true)
    }
    static var stagingDirectory: URL { directory.appendingPathComponent(".staging", isDirectory: true) }

    private static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var isMobileQAT: Bool { repo.lowercased().contains("-qat-mobile-") }
    var isGemmaE2BQuality: Bool { family == .gemma4 && file == "gemma-4-E2B-it-Q4_K_M.gguf" }
    var isPriority: Bool { isMobileQAT || isGemmaE2BQuality || (family == .lfm3 && projector != nil) }

    static let featured = [
        ModelFile(title: "Gemma 4 Mobile · E2B", repo: "unsloth/gemma-4-E2B-it-qat-mobile-GGUF", file: "gemma-4-E2B-it-qat-UD-Q2_K_XL.gguf", size: 2186186784, sha256: "0a5bbc20f91f92da96ab4870fa71b356c45b8500a7b8b9c3e0eb48359b72da28", family: .gemma4,
                  projector: .init(file: "mmproj-F16.gguf", size: 985654080, sha256: "13c8966d1635d02e6727f27402880614906fa291850c07feda18dbcddf2291b6")),
        ModelFile(title: "Gemma 4 Mobile · E4B", repo: "unsloth/gemma-4-E4B-it-qat-mobile-GGUF", file: "gemma-4-E4B-it-qat-UD-Q2_K_XL.gguf", size: 3219532192, sha256: "79dde517866cfbb5c00230b530de17910fc7fc78f8827554d0e14281ce5faf03", family: .gemma4,
                  projector: .init(file: "mmproj-F16.gguf", size: 990372672, sha256: "6a255159ee4b01b304f633a57f017dd7d5a69d30fff52abb2614bf0813cef034")),
        ModelFile(title: "LFM 3 VL · 2B", repo: "LiquidAI/LFM3-VL-2B-GGUF", file: "LFM3-VL-2B-Q4_K_M.gguf", size: 1099627808, sha256: "56dac2e192ff0d9ab8507f4f1aeb4aed0463449bbbefaac79497f041c95f21eb", family: .lfm3,
                  projector: .init(file: "mmproj-LFM3-VL-2B-Q8_0.gguf", size: 203031872, sha256: "c5c5b58d544a18da919172d2d0368090ea1a4a351b6feb7f8a326a264a5918ab")),
        ModelFile(title: "Gemma 4 · E2B", repo: "unsloth/gemma-4-E2B-it-GGUF", file: "gemma-4-E2B-it-Q4_K_M.gguf", size: 3106738272, sha256: "740185b21d22ceb83a11c3aa62ad5842ef32c70f6096d756bbee85a1e4ec34b8", family: .gemma4,
                  projector: .init(file: "mmproj-F16.gguf", size: 985654080, sha256: "140be8d7849741f88c50757d529b84373ee8e27052cc2236855b537f4a8215fa")),
        ModelFile(title: "LFM 3 · 1.7B", repo: "LiquidAI/LFM3-1.7B-GGUF", file: "LFM3-1.7B-Q4_K_M.gguf", size: 1099627808, sha256: "3793e1e6e2266919d6e015287221b41100175a98eddaba92e111aed3b05c93c4", family: .lfm3),
        ModelFile(title: "Gemma 4 · E4B", repo: "unsloth/gemma-4-E4B-it-GGUF", file: "gemma-4-E4B-it-Q4_K_M.gguf", size: 4977171584, sha256: "85a896a047553e842f25297ee5b031d64ff30147d9c4af17b1e4b394cd1fab87", family: .gemma4,
                  projector: .init(file: "mmproj-F16.gguf", size: 990372672, sha256: "ddf46c21d7078e95338cfc22306b19b276a29a5ad089023449dd54d4b6170a51")),
        ModelFile(title: "LFM 2.5 · 1.2B", repo: "LiquidAI/LFM2.5-1.2B-Instruct-GGUF", file: "LFM2.5-1.2B-Instruct-Q4_K_M.gguf", size: 730895168, sha256: "b1b3de114215d9507409a662a501a631095a479a419584e8a2ded6304b19b4f5", family: .lfm),
        ModelFile(title: "Qwen 3 · 1.7B", repo: "unsloth/Qwen3-1.7B-GGUF", file: "Qwen3-1.7B-Q4_K_M.gguf", size: 1107409472, sha256: "b139949c5bd74937ad8ed8c8cf3d9ffb1e99c866c823204dc42c0d91fa181897", family: .qwen3),
        ModelFile(title: "Gemma 3 · 1B", repo: "unsloth/gemma-3-1b-it-GGUF", file: "gemma-3-1b-it-Q4_K_M.gguf", size: 806058272, sha256: "8270790f3ab69fdfe860b7b64008d9a19986d8df7e407bb018184caa08798ebd", family: .gemma3),
        ModelFile(title: "LFM 2.5 · 350M", repo: "LiquidAI/LFM2.5-350M-GGUF", file: "LFM2.5-350M-Q4_K_M.gguf", size: 229312224, sha256: "7e6f72643caafc9a68256686638c4d7916f2cec76d1df478d4c3ddcd95a6aed4", family: .lfm)
    ]

    static func guess(_ name: String) -> ModelFamily {
        let compact = name.lowercased().filter { $0.isLetter || $0.isNumber }
        if compact.contains("lfm3") { return .lfm3 }
        if compact.contains("lfm2") { return .lfm }
        if compact.contains("gemma4") { return .gemma4 }
        if compact.contains("gemma3") { return .gemma3 }
        if compact.contains("qwen3") { return .qwen3 }
        return .auto
    }
}

struct PausedModelDownload: Identifiable {
    let model: ModelFile
    let bytes: Int64

    var id: String { model.id }
    var formattedBytes: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

struct ModelDownloadStaging {
    let root: URL
    private let files = FileManager.default

    static func removeLegacyTemporaryDownloads(in folder: URL) {
        let files = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let entries = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
        else { return }
        let prefix = "CFNetworkDownload_"
        let suffix = ".tmp"
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.hasPrefix(prefix), name.hasSuffix(suffix), name.count > prefix.count + suffix.count,
                  let values = try? entry.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink == false,
                  hasGGUFHeader(entry) else { continue }
            try? files.removeItem(at: entry)
        }
    }

    private static func hasGGUFHeader(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 24), header.count == 24,
              header.prefix(4).elementsEqual("GGUF".utf8),
              header[4...7].elementsEqual([2, 0, 0, 0]) || header[4...7].elementsEqual([3, 0, 0, 0])
        else { return false }
        return header[8..<16].contains { $0 != 0 }
    }

    func prepare(_ model: ModelFile) throws {
        guard Self.valid(model) else { throw SuperGemError("Неверные данные загрузки модели.") }
        let folder = directory(for: model)
        let metadata = folder.appendingPathComponent("model.json")
        if let data = try? Data(contentsOf: metadata),
           (try? JSONDecoder().decode(ModelFile.self, from: data)) == model { return }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(model).write(to: metadata, options: .atomic)
    }

    func partialURL(for model: ModelFile, sha256: String) -> URL {
        // A mutable repository path may later name a different asset.
        directory(for: model).appendingPathComponent(sha256 + ".partial")
    }

    func discard(_ model: ModelFile) throws {
        let folder = directory(for: model)
        do { try files.removeItem(at: folder) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }

    func restore() -> [PausedModelDownload] {
        guard let folders = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        else { return [] }
        return folders.compactMap { folder in
            let metadata = folder.appendingPathComponent("model.json")
            let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true, values?.isSymbolicLink != true,
                  let data = try? Data(contentsOf: metadata),
                  let model = try? JSONDecoder().decode(ModelFile.self, from: data),
                  model.id == folder.lastPathComponent, Self.valid(model) else {
                try? files.removeItem(at: folder)
                return nil
            }
            return recover(model)
        }.sorted { $0.model.title.localizedStandardCompare($1.model.title) == .orderedAscending }
    }

    func recover(_ model: ModelFile) -> PausedModelDownload? {
        let folder = directory(for: model)
        let missing = model.assets.filter { !$0.isInstalled }
        let parts = missing.map { partialURL(for: model, sha256: $0.sha256).lastPathComponent }
        if let entries = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            for entry in entries where entry.lastPathComponent != "model.json" && !parts.contains(entry.lastPathComponent) {
                try? files.removeItem(at: entry)
            }
        }
        let bytes = missing.reduce(Int64.zero) { total, asset in
            total + savedBytes(for: asset, in: model)
        }
        guard bytes > 0 else {
            try? discard(model)
            return nil
        }
        return PausedModelDownload(model: model, bytes: bytes)
    }

    fileprivate func savedBytes(for asset: ModelAsset, in model: ModelFile) -> Int64 {
        let url = partialURL(for: model, sha256: asset.sha256)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        else { return 0 }
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0, size <= asset.size else {
            try? files.removeItem(at: url)
            return 0
        }
        guard let file = try? FileHandle(forReadingFrom: url) else { return Int64(size) }
        defer { try? file.close() }
        let prefix = Data("GGUF".utf8.prefix(size))
        do {
            if try file.read(upToCount: prefix.count) != prefix {
                try? files.removeItem(at: url)
                return 0
            }
        } catch {
            return Int64(size)
        }
        return Int64(size)
    }

    private func directory(for model: ModelFile) -> URL {
        root.appendingPathComponent(model.id, isDirectory: true)
    }

    private static func valid(_ model: ModelFile) -> Bool {
        model.assets.allSatisfy { asset in
            (4..<1_000_000_000_000).contains(asset.size)
                && asset.sha256.utf8.count == 64
                && asset.sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        } && model.projection?.sha256 != model.sha256
    }
}

enum HuggingFace {
    private struct Repository: Decodable { let id: String }
    private struct Metadata: Decodable {
        struct Entry: Decodable {
            struct LFS: Decodable {
                let sha256: String
                let size: Int64
                var isValid: Bool {
                    size > 0 && size < 1_000_000_000_000 && sha256.utf8.count == 64
                        && sha256.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
                }
            }
            let rfilename: String
            let lfs: LFS?
        }
        let siblings: [Entry]
    }

    static func search(_ query: String) async throws -> [String] {
        let url = URL(string: "https://huggingface.co/api/models")!.appending(queryItems: [
            .init(name: "search", value: query), .init(name: "filter", value: "gguf"),
            .init(name: "limit", value: "25"), .init(name: "sort", value: "downloads"),
            .init(name: "direction", value: "-1")
        ])
        let repositories = try await fetch([Repository].self, from: url).map(\.id)
        let words = query.lowercased().split { !$0.isLetter && !$0.isNumber }
        let featured = ModelFile.featured.filter { file in
            let name = (file.title + " " + file.repo).lowercased()
            return repositories.contains(file.repo) || (!words.isEmpty && words.allSatisfy { name.contains($0) })
        }
        let promoted = featured.map(\.repo)
        return promoted + repositories.filter { !promoted.contains($0) }
    }

    static func files(_ repository: String) async throws -> [ModelFile] {
        let url = URL(string: "https://huggingface.co/api/models")!.appending(path: repository)
            .appending(queryItems: [.init(name: "blobs", value: "true")])
        let metadata = try await fetch(Metadata.self, from: url)
        let candidates = metadata.siblings.filter { entry in
            let name = entry.rfilename.lowercased()
            return name.hasSuffix(".gguf") && !name.contains("-of-") && !name.contains("lora")
                && !name.contains("adapter") && !name.hasPrefix("/")
                && !name.hasPrefix("mtp/") && !name.contains("mtp-") && !name.contains("-mtp.")
                && !name.split(separator: "/").contains("..") && entry.lfs?.isValid == true
        }
        let knownRepository = ModelFile.featured.first { $0.repo.caseInsensitiveCompare(repository) == .orderedSame }
        let projectorEntries = candidates.filter { $0.rfilename.lowercased().contains("mmproj") }
        var seen = Set<String>()
        return candidates.compactMap { entry -> ModelFile? in
            let name = entry.rfilename.lowercased()
            guard !name.contains("mmproj"), let lfs = entry.lfs, seen.insert(lfs.sha256.lowercased()).inserted else { return nil }
            if let featured = ModelFile.featured.first(where: { $0.sha256 == lfs.sha256.lowercased() }) { return featured }
            let title = String((entry.rfilename as NSString).lastPathComponent.dropLast(5))
            let family = ModelFile.guess(repository + "/" + name)
            let projector = knownRepository?.projector ?? searchProjector(projectorEntries, repository: repository, family: family)
            return .init(title: title, repo: repository, file: entry.rfilename, size: lfs.size,
                         sha256: lfs.sha256.lowercased(), family: family, projector: projector)
        }.sorted {
            let priority = ($0.file.localizedCaseInsensitiveContains("Q4_K_M"), $1.file.localizedCaseInsensitiveContains("Q4_K_M"))
            return priority.0 == priority.1 ? $0.size < $1.size : priority.0
        }
    }

    private static func searchProjector(_ entries: [Metadata.Entry], repository: String, family: ModelFamily) -> ModelProjector? {
        let repo = repository.lowercased()
        guard (family == .lfm3 && repo.contains("lfm3-vl") || family == .gemma4) else { return nil }
        // Only choose recognized projector variants from a single-model repository.
        let preferred = family == .lfm3 ? ["-q8_0.gguf", "-f16.gguf", "-bf16.gguf"] : ["-f16.gguf", "-bf16.gguf"]
        for suffix in preferred {
            let matching = entries.filter { $0.rfilename.lowercased().hasSuffix(suffix) }
            guard matching.count == 1, let entry = matching.first, let lfs = entry.lfs else { continue }
            return ModelProjector(file: entry.rfilename, size: lfs.size, sha256: lfs.sha256.lowercased())
        }
        return nil
    }

    private static func fetch<T: Decodable>(_ type: T.Type, from url: URL) async throws -> T {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw SuperGemError("Не удалось получить каталог Hugging Face.")
        }
        return try JSONDecoder().decode(type, from: data)
    }
}

private enum TransferError: LocalizedError {
    case http(Int)
    case badRange
    case incomplete
    case rangeIgnored

    var canRetry: Bool {
        switch self {
        case .http(let code): return code == 408 || code == 429 || (500...599).contains(code)
        case .incomplete: return true
        case .badRange, .rangeIgnored: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .http(let code): return "Не удалось скачать файл с Hugging Face (HTTP \(code))."
        case .badRange, .rangeIgnored: return "Сервер вернул неверный диапазон файла. Обновите результаты поиска."
        case .incomplete: return "Соединение прервалось до окончания загрузки. Попробуйте ещё раз."
        }
    }
}

final class AssetTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let output: FileHandle
    private let size: Int64
    private let start: Int64
    private let update: @Sendable (Int64) -> Void
    private var completion: CheckedContinuation<Void, Error>?
    private var written: Int64
    private var lastUpdate: Int64
    private var failure: Error?
    private var responseEnd: Int64 = 0

    init(output: FileHandle, size: Int64, offset: Int64, update: @escaping @Sendable (Int64) -> Void) {
        self.output = output
        self.size = size
        start = offset
        written = offset
        lastUpdate = offset
        self.update = update
    }

    static func fetch(from url: URL, size: Int64, to partial: URL, offset: Int64,
                      configuration: URLSessionConfiguration = .ephemeral,
                      update: @escaping @Sendable (Int64) -> Void) async throws {
        if offset == 0 && !FileManager.default.createFile(atPath: partial.path, contents: nil) {
            throw SuperGemError("Не удалось создать файл загрузки.")
        }
        let output = try FileHandle(forWritingTo: partial)
        defer { try? output.close() }
        try output.seek(toOffset: UInt64(offset))
        configuration.timeoutIntervalForRequest = 35
        configuration.timeoutIntervalForResource = 600
        configuration.urlCache = nil
        var stalled = 0
        var restarted = false
        while true {
            try Task.checkCancellation()
            let offset = Int64(try output.offset())
            if offset == size { return }
            do {
                let transfer = AssetTransfer(output: output, size: size, offset: offset, update: update)
                try await transfer.fetchRange(url, configuration: configuration)
                stalled = 0
            } catch TransferError.rangeIgnored where !restarted {
                try Task.checkCancellation()
                try output.truncate(atOffset: 0)
                try output.seek(toOffset: 0)
                update(0)
                restarted = true
                stalled = 0
            } catch {
                try Task.checkCancellation()
                guard shouldRetry(error) else { throw error }
                if Int64(try output.offset()) > offset { stalled = 0 } else { stalled += 1 }
                guard stalled < 4 else { throw error }
                try await Task.sleep(for: .milliseconds(stalled == 0 ? 150 : 600 * stalled))
            }
        }
    }

    private static func shouldRetry(_ error: Error) -> Bool {
        if let transfer = error as? TransferError { return transfer.canRetry }
        let network = error as NSError
        guard network.domain == NSURLErrorDomain else { return false }
        return [.networkConnectionLost, .timedOut, .notConnectedToInternet, .cannotConnectToHost,
                .cannotFindHost, .dnsLookupFailed].contains(URLError.Code(rawValue: network.code))
    }

    // Each attempt resumes at the last byte written. Delegate callbacks serialize disk access.
    private func fetchRange(_ url: URL, configuration: URLSessionConfiguration) async throws {
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: rangeRequest(URLRequest(url: url)))
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { pending in
                session.delegateQueue.addOperation { [self] in
                    completion = pending
                    if task.state == .canceling || task.state == .completed {
                        completion = nil
                        pending.resume(throwing: CancellationError())
                    } else { task.resume() }
                }
            }
        } onCancel: {
            session.delegateQueue.addOperation { task.cancel() }
        }
    }

    private func rangeRequest(_ original: URLRequest) -> URLRequest {
        var request = original
        if start > 0 { request.setValue("bytes=\(start)-", forHTTPHeaderField: "Range") }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme == "https" ? rangeRequest(request) : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            failure = URLError(.badServerResponse)
            completionHandler(.cancel)
            return
        }
        do { responseEnd = try Self.responseEnd(http, offset: start, size: size) }
        catch { failure = error }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    static func responseEnd(_ response: HTTPURLResponse, offset: Int64, size: Int64) throws -> Int64 {
        let status = response.statusCode
        if status == 416 { throw TransferError.badRange }
        guard status == 200 || status == 206 else { throw TransferError.http(status) }
        let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        guard encoding == nil || encoding == "identity" else { throw TransferError.badRange }
        let range = response.value(forHTTPHeaderField: "Content-Range")
        let length = response.expectedContentLength
        if status == 200 {
            guard range == nil, length < 0 || length == size else { throw TransferError.badRange }
            guard offset == 0 else { throw TransferError.rangeIgnored }
            return size
        }
        guard let range, range.lowercased().hasPrefix("bytes ") else { throw TransferError.badRange }
        let parts = range.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, Int64(parts[1]) == size else { throw TransferError.badRange }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, Int64(bounds[0]) == offset,
              let last = Int64(bounds[1]), (offset..<size).contains(last),
              length < 0 || length == last - offset + 1 else { throw TransferError.badRange }
        return last + 1
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        guard Int64(data.count) <= responseEnd - written else {
            failure = TransferError.badRange
            dataTask.cancel()
            return
        }
        do {
            try output.write(contentsOf: data)
            written += Int64(data.count)
            if written - lastUpdate >= 64_000 || written == size {
                lastUpdate = written
                update(written)
            }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let completion else { return }
        self.completion = nil
        if let error = failure ?? error {
            completion.resume(throwing: error)
        } else if written == responseEnd {
            completion.resume()
        } else {
            completion.resume(throwing: TransferError.incomplete)
        }
    }
}

@MainActor
final class ModelCatalog: ObservableObject {
    @Published private(set) var installed: [ModelFile] = []
    @Published private(set) var downloading: ModelFile?
    @Published private(set) var paused: [PausedModelDownload] = []
    @Published private(set) var progress: Double = 0
    @Published private(set) var transferPart = ""
    @Published private(set) var isVerifying = false
    @Published private(set) var isCancelling = false
    @Published private(set) var isPausing = false
    @Published private(set) var capabilities = ModelCapabilities()
    @Published private var inspecting = Set<String>()
    var checkingModel: Bool { inspecting.contains(selection) }
    @Published private var profiles: [String: ModelMetadata.Inspection] = [:]
    @Published var error: String?
    @Published var selection: String {
        didSet {
            defaults.set(selection, forKey: "selectedModel")
            capabilities = profiles[selection]?.capabilities ?? ModelCapabilities()
        }
    }
    private var transfer: Task<Void, Never>?
    private var transferID: UUID?
    private var inspection: Task<Void, Never>?
    private let defaults: UserDefaults
    private let staging = ModelDownloadStaging(root: ModelFile.stagingDirectory)
    static let remote = "external"
    var current: ModelFile? {
        guard var model = installed.first(where: { $0.id == selection }) else { return nil }
        if let inspection = profiles[model.id] { model.family = inspection.family }
        return model
    }
    var isRemote: Bool { selection == Self.remote }
    var formattedProgress: String {
        progress.formatted(.percent.precision(.fractionLength(2)).locale(Locale(identifier: "ru_RU")))
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selection = defaults.string(forKey: "selectedModel") ?? ""
        // Device installs can also contain models transferred by Xcode.
        var directory = ModelFile.directory
        if FileManager.default.fileExists(atPath: directory.path) {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
        }
        let extra = (try? JSONDecoder().decode([ModelFile].self, from: defaults.data(forKey: "modelIndex") ?? Data())) ?? []
        var seen = Set<String>()
        installed = (ModelFile.featured + extra).filter { seen.insert($0.id).inserted && $0.weight.isInstalled }
        paused = staging.restore()
        ModelDownloadStaging.removeLegacyTemporaryDownloads(in: FileManager.default.temporaryDirectory)
        if !isRemote && current == nil { selection = installed.first?.id ?? "" }
        refreshCapabilities()
    }

    func installedCapabilities(_ model: ModelFile) -> ModelCapabilities? { profiles[model.id]?.capabilities }

    private func refreshCapabilities() {
        inspection?.cancel()
        let currentID = selection
        let models = installed.sorted { $0.id == currentID && $1.id != currentID }
        let ids = Set(models.map(\.id))
        inspecting = ids
        profiles = profiles.filter { ids.contains($0.key) }
        inspection = Task { [weak self] in
            for model in models {
                guard !Task.isCancelled else { return }
                let reader = Task.detached(priority: .userInitiated) {
                    try? ModelMetadata.inspect(weight: model.localURL, projector: model.projectorURL)
                }
                let value = await withTaskCancellationHandler(operation: { await reader.value }, onCancel: { reader.cancel() })
                guard let self, !Task.isCancelled else { return }
                self.profiles[model.id] = value
                self.inspecting.remove(model.id)
                if model.id == self.selection { self.capabilities = value?.capabilities ?? ModelCapabilities() }
            }
        }
    }

    func download(_ choice: ModelFile) {
        guard transfer == nil else { return }
        let incumbent = installed.first { $0.id == choice.id }
        let model = paused.first(where: { $0.id == choice.id })?.model
            ?? ModelFile.featured.first { $0.id == choice.id }
            ?? (incumbent?.projector == nil && choice.projector != nil ? choice : incumbent ?? choice)
        let missing = model.assets.filter { !$0.isInstalled }
        guard !missing.isEmpty else {
            if incumbent != model { finishInstallation(model) }
            updatePaused(model)
            return
        }
        let id = UUID()
        transferID = id
        downloading = model
        progress = 0
        error = nil
        transfer = Task { [self] in
            var verified: [(ModelAsset, URL)] = []
            var committing = false
            defer {
                if isCancelling {
                    do { try staging.discard(model) }
                    catch { self.error = error.localizedDescription }
                }
                updatePaused(model)
                downloading = nil
                transfer = nil
                transferID = nil
                isVerifying = false
                isCancelling = false
                isPausing = false
                transferPart = ""
            }
            do {
                try Task.checkCancellation()
                try staging.prepare(model)
                let size = missing.reduce(Int64.zero) { $0 + $1.size }
                let offsets = missing.map { staging.savedBytes(for: $0, in: model) }
                let saved = offsets.reduce(0, +)
                try Self.prepareStorage(expectedBytes: size - saved)
                var completed: Int64 = 0
                for (index, asset) in missing.enumerated() {
                    try Task.checkCancellation()
                    isVerifying = false
                    transferPart = asset.sha256 == model.weight.sha256 ? "Модель" : "Модуль зрения"
                    let earlier = completed
                    let laterSaved = offsets.dropFirst(index + 1).reduce(0, +)
                    let alreadySaved = earlier + laterSaved
                    let part = transferPart
                    let partial = staging.partialURL(for: model, sha256: asset.sha256)
                    progress = Double(alreadySaved + offsets[index]) / Double(size)
                    try await AssetTransfer.fetch(from: asset.downloadURL, size: asset.size, to: partial,
                                                  offset: offsets[index]) { [weak self] bytes in
                        let fraction = Double(alreadySaved + bytes) / Double(size)
                        Task { @MainActor in
                            guard let self, self.transferID == id, self.transferPart == part, !self.isVerifying else { return }
                            self.progress = fraction
                        }
                    }
                    completed += asset.size
                    progress = Double(completed + laterSaved) / Double(size)
                    isVerifying = true
                    do {
                        try await Self.check(partial, asset: asset)
                    } catch let invalid as ModelIntegrityError {
                        try FileManager.default.removeItem(at: partial)
                        throw invalid
                    }
                    verified.append((asset, partial))
                }
                try Task.checkCancellation()
                // Recover a published weight if the app stops between the file moves.
                save(pending: model)
                committing = true
                try Self.commit(verified)
                finishInstallation(model)
            } catch {
                if committing {
                    if model.weight.isInstalled { finishInstallation(model) }
                    else { save() }
                }
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func pause() {
        guard let transfer, !isCancelling, !isPausing else { return }
        isPausing = true
        transfer.cancel()
    }

    func cancel() {
        guard let transfer, let downloading, !isCancelling, !isPausing else { return }
        isCancelling = true
        transfer.cancel()
        // Unlink staging immediately so a relaunch during cancellation cannot restore the transfer.
        // An open file handle remains valid until the transfer closes it.
        try? staging.discard(downloading)
    }

    func deletePartial(_ model: ModelFile) {
        guard downloading?.id != model.id else { return }
        do {
            try staging.discard(model)
            updatePaused(model)
        } catch { self.error = error.localizedDescription }
    }

    private func updatePaused(_ model: ModelFile) {
        paused.removeAll { $0.id == model.id }
        if let item = staging.recover(model) { paused.append(item) }
        paused.sort { $0.model.title.localizedStandardCompare($1.model.title) == .orderedAscending }
    }

    func remove(_ model: ModelFile) {
        // A shared projector in use by a transfer must survive until it finishes.
        guard downloading == nil else { return }
        do {
            try FileManager.default.removeItem(at: model.localURL)
            installed.removeAll { $0.id == model.id }
            if let projection = model.projection, !installed.contains(where: { $0.projector?.sha256 == projection.sha256 }),
               FileManager.default.fileExists(atPath: projection.localURL.path) {
                try FileManager.default.removeItem(at: projection.localURL)
            }
        } catch { self.error = error.localizedDescription }
        if selection == model.id && current == nil { selection = installed.first?.id ?? "" }
        save()
        refreshCapabilities()
    }

    private func finishInstallation(_ model: ModelFile) {
        if let index = installed.firstIndex(where: { $0.id == model.id }) { installed[index] = model }
        else { installed.append(model) }
        if selection.isEmpty { selection = model.id }
        save()
        refreshCapabilities()
    }

    private func save(pending: ModelFile? = nil) {
        let items: [ModelFile]
        if let pending { items = installed.filter { $0.id != pending.id } + [pending] }
        else { items = installed }
        defaults.set(try? JSONEncoder().encode(items), forKey: "modelIndex")
    }

    nonisolated private static func prepareStorage(expectedBytes: Int64) throws {
        var folder = ModelFile.directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        if expectedBytes > 0,
           let available = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           available < expectedBytes + 100_000_000 { throw SuperGemError("Недостаточно места для загрузки модели.") }
    }

    nonisolated private static func check(_ url: URL, asset: ModelAsset) async throws {
        let job = Task.detached(priority: .utility) { try verify(url, asset: asset) }
        try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
    }

    nonisolated private static func commit(_ staging: [(ModelAsset, URL)]) throws {
        for (asset, temp) in staging where !asset.isInstalled {
            let destination = asset.localURL
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: temp)
            } else {
                try FileManager.default.moveItem(at: temp, to: destination)
            }
        }
    }

    nonisolated static func verify(_ url: URL, model: ModelFile) throws {
        try verify(url, asset: model.weight)
    }

    nonisolated private static func verify(_ url: URL, asset: ModelAsset) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard try handle.seekToEnd() == asset.size else { throw ModelIntegrityError.incomplete }
        try handle.seek(toOffset: 0)
        guard try handle.read(upToCount: 4) == Data("GGUF".utf8) else { throw ModelIntegrityError.notGGUF }
        try handle.seek(toOffset: 0)
        var hash = SHA256()
        while let block = try handle.read(upToCount: 2 * 1024 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            hash.update(data: block)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == asset.sha256 else { throw ModelIntegrityError.checksum }
    }
}

private enum ModelIntegrityError: LocalizedError {
    case incomplete, notGGUF, checksum

    var errorDescription: String? {
        switch self {
        case .incomplete: "Файл модели загружен не полностью."
        case .notGGUF: "Файл не в формате GGUF."
        case .checksum: "Контрольная сумма файла не совпала. Обновите результаты поиска."
        }
    }
}
