import CryptoKit
import Foundation

enum PhoneTransfer {
    struct Device: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let wired: Bool
    }

    struct Adapter: Identifiable, Sendable {
        let id: UUID
        let name: String
        let url: URL
        let baseChecksum: String
    }

    enum AdapterFailure: LocalizedError, Equatable {
        case cable, locked, xcode, update, appUnavailable, openApp, interrupted
        case invalid(String), unverified(String)

        var errorDescription: String? {
            switch self {
            case .cable:
                "Подключите iPhone кабелем, разблокируйте его и подтвердите доверие к Mac."
            case .locked:
                "Разблокируйте iPhone и повторите отправку."
            case .xcode:
                "Для отправки установите актуальный Xcode и выберите его в настройках Command Line Tools."
            case .update:
                "Обновите SuperGem на iPhone до сборки 24 или новее и откройте приложение."
            case .appUnavailable:
                "Studio не может открыть данные SuperGem на iPhone. Установите SuperGem из проекта и откройте приложение."
            case .openApp:
                "Откройте SuperGem на iPhone, затем повторите отправку."
            case .interrupted:
                "Отправка прервана. Проверьте подключение кабелем и повторите."
            case .invalid(let name):
                "Не удалось проверить файл адаптера «\(name)» на Mac."
            case .unverified(let name):
                "Не удалось подтвердить, что «\(name)» целиком записан на iPhone. Повторите отправку."
            }
        }

        fileprivate init(_ failure: Failure) {
            switch failure {
            case .noDevices: self = .cable
            case .locked: self = .locked
            case .xcode: self = .xcode
            case .unavailable: self = .appUnavailable
            case .fileMissing: self = .openApp
            default: self = .interrupted
            }
        }
    }

    enum Failure: LocalizedError, Equatable {
        case noDevices, locked, unavailable, xcode, empty, unsupported, interrupted, fileMissing

        var errorDescription: String? {
            switch self {
            case .noDevices:
                "Подключите iPhone к Mac, разблокируйте его и подтвердите доверие к компьютеру."
            case .locked:
                "Разблокируйте iPhone и повторите импорт."
            case .unavailable:
                "iPhone или SuperGem недоступен. Проверьте подключение и откройте SuperGem на iPhone."
            case .xcode:
                "Для импорта установите актуальный Xcode и выберите его в настройках Command Line Tools."
            case .empty, .fileMissing:
                "В SuperGem на iPhone пока нет сохранённого чата."
            case .unsupported:
                "Формат чата на iPhone не поддерживается. Проверьте версии SuperGem и SuperGem Studio."
            case .interrupted:
                "Чат не удалось прочитать целиком. Дождитесь окончания ответа в SuperGem и повторите импорт."
            }
        }
    }

    typealias Command = @Sendable ([String], URL) async throws -> Data
    private typealias JSON = [String: Any]

    private struct Index: Decodable {
        let version: Int
        let rows: [UUID]
        let generating: Bool?
    }

    static func devices() async throws -> [Device] {
        try await devices(command: run)
    }

    static func wiredDevices() async throws -> [Device] {
        try await wiredDevices(command: run)
    }

    static func wiredDevices(command: Command) async throws -> [Device] {
        let connected: [Device]
        do {
            connected = try await devices(command: command).filter(\.wired)
        } catch let failure as Failure {
            throw AdapterFailure(failure)
        }
        guard !connected.isEmpty else { throw AdapterFailure.cable }
        return connected
    }

    static func sendAdapters(_ adapters: [Adapter], to device: Device, bundleID: String,
                             didSend: @Sendable (UUID) async -> Void) async throws {
        try await sendAdapters(adapters, to: device, bundleID: bundleID, command: run, didSend: didSend)
    }

    static func sendAdapters(_ adapters: [Adapter], to device: Device, bundleID: String, command: @escaping Command,
                             didSend: @Sendable (UUID) async -> Void) async throws {
        guard !adapters.isEmpty else { return }
        do {
            let directory = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let installed = try await withCable(device, command: command, arguments: [
                "devicectl", "device", "info", "apps", "--device", device.id, "--bundle-id", bundleID,
                "--require-container-access", "--json-output", "-", "--timeout", "20",
            ], directory: directory)
            try checkInstalledApp(bundleID, in: installed)
            for adapter in adapters {
                try Task.checkCancellation()
                try await send(adapter, to: device, bundleID: bundleID, directory: directory, command: command)
                await didSend(adapter.id)
            }
        } catch let failure as Failure {
            throw AdapterFailure(failure)
        }
    }

    private static func checkInstalledApp(_ bundleID: String, in data: Data) throws {
        struct App: Decodable {
            let bundleIdentifier: String
            let bundleVersion: String
        }
        struct Output: Decodable {
            struct Result: Decodable { let apps: [App] }
            let result: Result
        }
        guard let installed = try? JSONDecoder().decode(Output.self, from: data),
              let app = installed.result.apps.first(where: { $0.bundleIdentifier == bundleID }) else {
            throw AdapterFailure.appUnavailable
        }
        guard let build = Int(app.bundleVersion.split(separator: ".").first ?? ""), build >= 24 else {
            throw AdapterFailure.update
        }
    }

    private static func send(_ adapter: Adapter, to device: Device, bundleID: String,
                             directory: URL, command: @escaping Command) async throws {
        let data: Data
        let baseChecksum = adapter.baseChecksum.lowercased()
        do {
            data = try StudioAdapter.read(from: adapter.url)
            _ = try StudioAdapter.inspect(data, baseChecksum: baseChecksum)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AdapterFailure.invalid(adapter.name)
        }
        let checksum = digest(data)
        let filename = baseChecksum + "." + checksum + ".gguf"
        let staged = directory.appendingPathComponent(filename)
        let readback = directory.appendingPathComponent("readback.gguf")
        let destination = "Library/Application Support/StudioAdapters/" + filename
        let domain = ["--device", device.id, "--domain-type", "appDataContainer", "--domain-identifier", bundleID]
        defer {
            try? FileManager.default.removeItem(at: staged)
            try? FileManager.default.removeItem(at: readback)
        }
        let read = ["devicectl", "device", "copy", "from"] + domain + [
            "--source", destination, "--destination", readback.path, "--json-output", "-", "--timeout", "60",
        ]
        // A retry can verify a file already written before a lost connection.
        do {
            _ = try await withCable(device, command: command, arguments: read, directory: directory)
            if matches(readback, checksum: checksum) { return }
        } catch Failure.fileMissing {}
        try? FileManager.default.removeItem(at: readback)
        do {
            try data.write(to: staged)
        } catch {
            throw AdapterFailure.invalid(adapter.name)
        }
        _ = try await withCable(device, command: command, arguments: [
            "devicectl", "device", "copy", "to",
        ] + domain + [
            "--source", staged.path, "--destination", destination, "--json-output", "-", "--timeout", "60",
        ], directory: directory)
        do {
            _ = try await withCable(device, command: command, arguments: read, directory: directory)
        } catch Failure.fileMissing {
            throw AdapterFailure.unverified(adapter.name)
        }
        guard matches(readback, checksum: checksum) else { throw AdapterFailure.unverified(adapter.name) }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func matches(_ url: URL, checksum: String) -> Bool {
        guard let data = try? StudioAdapter.read(from: url) else { return false }
        return digest(data) == checksum
    }

    private static func requireCable(_ device: Device, command: Command) async throws {
        guard device.wired, try await wiredDevices(command: command).contains(where: { $0.id == device.id }) else {
            throw AdapterFailure.cable
        }
    }

    private static func withCable(_ device: Device, command: @escaping Command, arguments: [String],
                                  directory: URL) async throws -> Data {
        try await onCable(device, command: command) { try await command(arguments, directory) }
    }

    private static func onCable<T: Sendable>(_ device: Device, command: @escaping Command,
                                              perform: @escaping @Sendable () async throws -> T) async throws -> T {
        try await requireCable(device, command: command)
        return try await withThrowingTaskGroup(of: T.self) { tasks in
            tasks.addTask {
                do {
                    let result = try await perform()
                    try await requireCable(device, command: command)
                    return result
                } catch let failure as Failure {
                    try await requireCable(device, command: command)
                    throw failure
                }
            }
            tasks.addTask {
                while true {
                    try await Task.sleep(for: .milliseconds(500))
                    try await requireCable(device, command: command)
                }
            }
            defer { tasks.cancelAll() }
            guard let result = try await tasks.next() else { throw AdapterFailure.interrupted }
            try Task.checkCancellation()
            return result
        }
    }

    static func fetch(from device: Device, bundleID: String) async throws -> PhoneSnapshot {
        try await onCable(device, command: run) {
            try await fetch(from: device, bundleID: bundleID, command: run)
        }
    }

    static func devices(command: Command) async throws -> [Device] {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = try await command(["devicectl", "list", "devices", "--json-output", "-", "--timeout", "12"], directory)
        try Task.checkCancellation()
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? JSON,
              let result = json["result"] as? JSON,
              let entries = result["devices"] as? [JSON] else { throw Failure.xcode }
        let phones = entries.compactMap(device)
        guard !phones.isEmpty else { throw Failure.noDevices }
        return phones.sorted {
            if $0.wired != $1.wired { return $0.wired }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    private static func device(_ entry: JSON) -> Device? {
        let properties = entry["properties"] as? JSON
        let hardware = properties?["hardware"] as? JSON ?? entry["hardwareProperties"] as? JSON
        let connection = properties?["connection"] as? JSON ?? entry["connectionProperties"] as? JSON
        let state = properties?["state"] as? JSON ?? entry["deviceProperties"] as? JSON
        guard let id = entry["identifier"] as? String, !id.isEmpty,
              (hardware?["deviceType"] as? String)?.lowercased() == "iphone",
              (hardware?["reality"] as? String)?.lowercased() == "physical",
              (connection?["pairingState"] as? String)?.lowercased() == "paired" else { return nil }

        let transport = (connection?["transportType"] as? String)?.lowercased()
        let connected = (connection?["state"] as? String)?.lowercased()
        let tunnel = (connection?["tunnelState"] as? String)?.lowercased()
        guard connected != "unavailable" else { return nil }
        let wired = transport == "wired"
        let available = connected == "connected" || connected == "available" || tunnel == "connected"
        guard wired || (available && (transport == "wireless" || transport == "wifi")) else { return nil }

        let name = state?["name"] as? String ?? hardware?["marketingName"] as? String ?? "iPhone"
        return Device(id: id, name: name.isEmpty ? "iPhone" : name, wired: wired)
    }

    static func fetch(from device: Device, bundleID: String, command: Command) async throws -> PhoneSnapshot {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let index: Data
        do {
            index = try await copy("Index.plist", from: device, bundleID: bundleID, to: directory, command: command)
        } catch Failure.fileMissing {
            throw Failure.empty
        }
        guard let manifest = try? PropertyListDecoder().decode(Index.self, from: index),
              manifest.version == 1,
              Set(manifest.rows).count == manifest.rows.count else { throw Failure.unsupported }
        guard manifest.generating != true, manifest.rows.count.isMultiple(of: 2) else { throw Failure.interrupted }
        guard !manifest.rows.isEmpty else { throw Failure.empty }

        do {
            var rows: [Data] = []
            for row in manifest.rows {
                rows.append(try await copy(row.uuidString + ".plist", from: device,
                                           bundleID: bundleID, to: directory, command: command))
            }
            let latest = try await copy("Index.plist", from: device, bundleID: bundleID, to: directory, command: command)
            guard latest == index else { throw Failure.interrupted }
            return PhoneSnapshot(index: index, rows: rows)
        } catch Failure.fileMissing {
            throw Failure.interrupted
        }
    }

    private static func copy(_ name: String, from device: Device, bundleID: String, to directory: URL,
                             command: Command) async throws -> Data {
        try Task.checkCancellation()
        let destination = directory.appendingPathComponent(name)
        let files = FileManager.default
        defer { try? files.removeItem(at: destination) }
        _ = try await command([
            "devicectl", "device", "copy", "from", "--device", device.id,
            "--domain-type", "appDataContainer", "--domain-identifier", bundleID,
            "--source", "Library/Application Support/ChatHistory/" + name,
            "--destination", destination.path, "--json-output", "-", "--timeout", "20",
        ], directory)
        try Task.checkCancellation()
        guard let data = try? Data(contentsOf: destination) else { throw Failure.interrupted }
        return data
    }

    private static func temporaryDirectory() throws -> URL {
        try Task.checkCancellation()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SuperGem-" + UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw Failure.interrupted
        }
        return directory
    }

    @Sendable private static func run(_ arguments: [String], _ directory: URL) async throws -> Data {
        let command = RunningCommand()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result { try command.run(arguments, in: directory) })
                }
            }
        } onCancel: {
            command.cancel()
        }
    }

    private final class RunningCommand: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var process: Process?

        func cancel() {
            lock.withLock {
                cancelled = true
                if let process, process.isRunning { process.terminate() }
            }
        }

        func run(_ arguments: [String], in directory: URL) throws -> Data {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            let output = directory.appendingPathComponent("output")
            let errors = directory.appendingPathComponent("errors")
            let files = FileManager.default
            guard files.createFile(atPath: output.path, contents: nil),
                  files.createFile(atPath: errors.path, contents: nil) else { throw Failure.interrupted }
            defer {
                try? files.removeItem(at: output)
                try? files.removeItem(at: errors)
            }
            let stdout = try FileHandle(forWritingTo: output)
            defer { try? stdout.close() }
            let stderr = try FileHandle(forWritingTo: errors)
            defer { try? stderr.close() }
            process.standardOutput = stdout
            process.standardError = stderr
            try lock.withLock {
                if cancelled { throw CancellationError() }
                do {
                    try process.run()
                } catch {
                    throw Failure.xcode
                }
                self.process = process
            }
            process.waitUntilExit()
            try lock.withLock {
                self.process = nil
                if cancelled { throw CancellationError() }
            }
            let data = try Data(contentsOf: output)
            if process.terminationStatus != 0 {
                let diagnostics = (try? Data(contentsOf: errors)) ?? Data()
                throw failure(for: String(decoding: diagnostics + data, as: UTF8.self))
            }
            return data
        }
    }

    static func failure(for diagnostics: String) -> Failure {
        let message = diagnostics.lowercased()
        if ["unable to find utility", "invalid active developer path", "requires xcode",
            "xcode license", "unknown option", "unknown command"].contains(where: message.contains) { return .xcode }
        if ["device is locked", "device locked", "device was locked", "passcode"].contains(where: message.contains) {
            return .locked
        }
        if ["there is nothing at the path", "no such file", "file doesn't exist", "file does not exist", "source path does not exist",
            "couldn't be opened because there is no such file"].contains(where: message.contains) { return .fileMissing }
        if ["not connected", "disconnected", "not paired", "could not find device", "could not find the device",
            "no device", "not installed", "unable to locate", "invalid domain", "container does not exist",
            "not available", "not reachable"].contains(where: message.contains) { return .unavailable }
        return .interrupted
    }
}
