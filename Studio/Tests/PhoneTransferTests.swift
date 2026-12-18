import CryptoKit
import Foundation

enum PhoneTransferTests {
    private struct TestFailure: LocalizedError {
        let detail: String
        var errorDescription: String? { "Phone transfer test: " + detail }
    }

    private actor Fixture {
        let index: Data?
        let names: [String]
        let changes: Bool
        var fetched: [String] = []
        var directory: URL?

        init(rows: [UUID], version: Int = 1, missing: Bool = false, changes: Bool = false, generating: Bool = false) throws {
            index = missing ? nil : try PropertyListEncoder().encode(Index(version: version, rows: rows, generating: generating))
            names = rows.map { $0.uuidString + ".plist" }
            self.changes = changes
        }

        func copy(_ arguments: [String], _ directory: URL) throws -> Data {
            self.directory = directory
            let files = FileManager.default
            let attributes = try files.attributesOfItem(atPath: directory.path)
            try expect(attributes[.posixPermissions] as? Int == 0o700, "temporary directory is private")
            try expect(arguments.count == 18 && Array(arguments.prefix(10)) == [
                "devicectl", "device", "copy", "from", "--device", "phone",
                "--domain-type", "appDataContainer", "--domain-identifier", "com.example.test",
            ], "copy is restricted to the specified app")
            let name = String(arguments[11].dropFirst("Library/Application Support/ChatHistory/".count))
            try expect(arguments[10] == "--source" &&
                       arguments[11] == "Library/Application Support/ChatHistory/" + name &&
                       (name == "Index.plist" || names.contains(name)), "copy reads only known history plists")
            let destination = directory.appendingPathComponent(name)
            try expect(Array(arguments.suffix(6)) == ["--destination", destination.path, "--json-output", "-", "--timeout", "20"],
                       "copy destination and timeout")
            fetched.append(name)
            if name == "Index.plist" {
                guard let index else { throw PhoneTransfer.Failure.fileMissing }
                let data = changes && fetched.count > 1 ? Data("changed".utf8) : index
                try data.write(to: destination)
            } else {
                try Data(name.utf8).write(to: destination)
            }
            return Data()
        }
    }

    private struct Index: Encodable {
        let version: Int
        let rows: [UUID]
        let generating: Bool
    }

    static func run() async throws {
        try await discoverDevices()
        try await sendAdapters()
        let rows = [UUID(), UUID()]
        let fixture = try Fixture(rows: rows)
        let snapshot = try await fetch(fixture)
        try expect(snapshot.index == fixture.index && snapshot.rows == fixture.names.map { Data($0.utf8) },
                   "row bytes preserve manifest order")
        let requested = await fixture.fetched
        try expect(requested == ["Index.plist"] + fixture.names + ["Index.plist"], "index is checked around row copies")
        let temp = await fixture.directory
        try expect(temp.map { !FileManager.default.fileExists(atPath: $0.path) } == true, "temporary data is removed")

        try await reject(try Fixture(rows: rows, changes: true), with: .interrupted)
        let busy = try Fixture(rows: rows, generating: true)
        try await reject(busy, with: .interrupted)
        try expect(await busy.fetched == ["Index.plist"], "do not copy messages during generation")
        try await reject(try Fixture(rows: rows, missing: true), with: .empty)
        try await reject(try Fixture(rows: []), with: .empty)
        try await reject(try Fixture(rows: rows, version: 2), with: .unsupported)
        try await reject(try Fixture(rows: [rows[0], rows[0]]), with: .unsupported)
        try expect(PhoneTransfer.failure(for: "ERROR: Device is locked") == .locked, "locked diagnostic")
        try expect(PhoneTransfer.failure(for: "ERROR: there is nothing at the path") == .fileMissing, "missing diagnostic")
        try expect(PhoneTransfer.failure(for: "xcrun: unable to find utility devicectl") == .xcode, "Xcode diagnostic")

        let task = Task {
            try await PhoneTransfer.devices { _, _ in
                try await Task.sleep(for: .seconds(30))
                return Data()
            }
        }
        task.cancel()
        do {
            _ = try await task.value
            throw TestFailure(detail: "cancellation rejected")
        } catch is CancellationError {}
    }

    private actor AdapterFixture {
        let build: Int
        let dropAfterCopy: Int?
        let damageCopy: Bool
        var wired: Bool
        var written: [String] = []
        var confirmed: [UUID] = []
        var remote: [String: Data] = ["older.gguf": Data("older".utf8)]

        init(build: Int = 24, wired: Bool = true, dropAfterCopy: Int? = nil, damageCopy: Bool = false) {
            self.build = build
            self.wired = wired
            self.dropAfterCopy = dropAfterCopy
            self.damageCopy = damageCopy
        }

        func connect() { wired = true }
        func confirm(_ id: UUID) { confirmed.append(id) }

        func command(_ arguments: [String], _ directory: URL) async throws -> Data {
            switch Array(arguments.prefix(3)) {
            case ["devicectl", "list", "devices"]:
                let transport = wired ? "wired" : "wireless"
                return Data("""
                {"result":{"devices":[{"identifier":"phone","hardwareProperties":{"deviceType":"iPhone","reality":"physical"},
                  "connectionProperties":{"transportType":"\(transport)","pairingState":"paired","tunnelState":"connected"}},
                  {"identifier":"other","hardwareProperties":{"deviceType":"iPhone","reality":"physical"},
                  "connectionProperties":{"transportType":"wireless","pairingState":"paired","tunnelState":"connected"}}]}}
                """.utf8)
            case ["devicectl", "device", "info"]:
                try expect(wired && arguments == [
                    "devicectl", "device", "info", "apps", "--device", "phone", "--bundle-id", "com.example.test",
                    "--require-container-access", "--json-output", "-", "--timeout", "20",
                ], "installed build check for this app and device")
                return Data("""
                {"result":{"apps":[{"bundleIdentifier":"com.example.test","bundleVersion":"\(build)","version":"0.3"}]}}
                """.utf8)
            case ["devicectl", "device", "copy"]:
                try expect(wired && arguments.count == 18 && Array(arguments[4..<11]) == [
                    "--device", "phone", "--domain-type", "appDataContainer", "--domain-identifier", "com.example.test", "--source",
                ] && arguments[12] == "--destination" &&
                           Array(arguments.suffix(4)) == ["--json-output", "-", "--timeout", "60"],
                           "single-file transfer only over USB and scoped to the app data container")
                let prefix = "Library/Application Support/StudioAdapters/"
                let files = FileManager.default
                let attributes = try files.attributesOfItem(atPath: directory.path)
                try expect(attributes[.posixPermissions] as? Int == 0o700, "private local staging directory")
                let source = arguments[11]
                let destination = arguments[13]
                if arguments[3] == "from" {
                    try expect(source.hasPrefix(prefix) && URL(fileURLWithPath: destination).path == directory.appendingPathComponent("readback.gguf").path,
                               "readback checks the app adapter file")
                    let name = String(source.dropFirst(prefix.count))
                    guard let data = remote[name] else { throw PhoneTransfer.Failure.fileMissing }
                    try data.write(to: URL(fileURLWithPath: destination))
                } else {
                    try expect(arguments[3] == "to" && destination.hasPrefix(prefix), "upload destination")
                    let name = String(destination.dropFirst(prefix.count))
                    let local = directory.appendingPathComponent(name)
                    try expect(local.path == source, "upload takes a staged file with its final name")
                    let data = try Data(contentsOf: local)
                    let checksum = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    try expect(name == String(repeating: "ab", count: 32) + "." + checksum + ".gguf",
                               "filename uses both SHA-256 hashes")
                    written.append(name)
                    remote[name] = damageCopy ? data.dropLast() : data
                    if written.count == dropAfterCopy {
                        wired = false
                        try await Task.sleep(for: .seconds(10))
                        throw TestFailure(detail: "cable monitor did not stop the copy")
                    }
                }
                return Data()
            default:
                throw TestFailure(detail: "unexpected transfer command")
            }
        }
    }

    private static let cablePhone = PhoneTransfer.Device(id: "phone", name: "USB", wired: true)

    private static func sendAdapters() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let hash = String(repeating: "AB", count: 32)
        let adapters = try ["First", "Second"].map { name in
            let url = directory.appendingPathComponent(name + ".gguf")
            try StudioGGUF.writeAdapter(to: url, name: name, architecture: "lfm3", baseHash: hash,
                                        block: 1, rank: 4, a: Array(repeating: 1, count: 16),
                                        b: Array(repeating: 2, count: 16))
            return PhoneTransfer.Adapter(id: UUID(), name: name, url: url, baseChecksum: hash)
        }

        let fixture = AdapterFixture(dropAfterCopy: 2)
        let phones = try await PhoneTransfer.wiredDevices { try await fixture.command($0, $1) }
        try expect(phones.map(\.id) == ["phone"],
                   "adapter selection excludes Wi-Fi")
        try await rejectSend(adapters, with: fixture, failure: .cable)
        try expect(await fixture.confirmed == [adapters[0].id], "verify only first file before cable loss")
        try expect(await fixture.written.count == 2, "cable can drop after bytes arrive but before verification")
        await fixture.connect()
        try await send([adapters[1]], with: fixture)
        try expect(await fixture.confirmed == adapters.map(\.id), "retry verifies an already delivered file")
        let written = await fixture.written
        let older = await fixture.remote["older.gguf"]
        try expect(written.count == 2 && older == Data("older".utf8),
                   "retry keeps earlier and unrelated files")

        let wireless = AdapterFixture(wired: false)
        try await rejectSend(adapters, with: wireless, failure: .cable)
        try expect(await wireless.written.isEmpty, "no writes with stale USB selection")
        let old = AdapterFixture(build: 23)
        try await rejectSend(adapters, with: old, failure: .update)
        try expect(await old.written.isEmpty, "no writes into an old installed build")
        let wrong = PhoneTransfer.Adapter(id: UUID(), name: "Wrong", url: adapters[0].url, baseChecksum: String(repeating: "0", count: 64))
        let local = AdapterFixture()
        try await rejectSend([wrong], with: local, failure: .invalid(wrong.name))
        try expect(await local.written.isEmpty, "no writes for a mismatching base checksum")
        let corrupt = AdapterFixture(damageCopy: true)
        try await rejectSend(adapters, with: corrupt, failure: .unverified(adapters[0].name))
        try expect(await corrupt.confirmed.isEmpty, "hash mismatch is not confirmed")
    }

    private static func send(_ adapters: [PhoneTransfer.Adapter], with fixture: AdapterFixture) async throws {
        try await PhoneTransfer.sendAdapters(adapters, to: cablePhone, bundleID: "com.example.test",
                                            command: { try await fixture.command($0, $1) },
                                            didSend: { await fixture.confirm($0) })
    }

    private static func rejectSend(_ adapters: [PhoneTransfer.Adapter], with fixture: AdapterFixture,
                                   failure expected: PhoneTransfer.AdapterFailure) async throws {
        do {
            try await send(adapters, with: fixture)
            throw TestFailure(detail: "invalid upload rejected")
        } catch let failure as PhoneTransfer.AdapterFailure {
            try expect(failure == expected, "specific adapter transfer failure")
        }
    }

    private static func discoverDevices() async throws {
        let json = """
        {"result":{"devices":[
          {"identifier":"wifi","hardwareProperties":{"deviceType":"iPhone","reality":"physical"},
           "connectionProperties":{"transportType":"wireless","pairingState":"paired","tunnelState":"connected"},
           "deviceProperties":{"name":"Wi-Fi"}},
          {"identifier":"phone","properties":{"hardware":{"deviceType":"iPhone","reality":"physical"},
           "connection":{"transportType":"wired","pairingState":"paired","state":"disconnected"},
           "state":{"name":"Cable"}}},
          {"identifier":"old","properties":{"hardware":{"deviceType":"iPhone","reality":"physical"},
           "connection":{"transportType":"wired","pairingState":"paired","state":"unavailable"}}},
          {"identifier":"sim","properties":{"hardware":{"deviceType":"iPhone","reality":"simulated"},
           "connection":{"transportType":"sameMachine","pairingState":"paired"}}},
          {"identifier":"pad","properties":{"hardware":{"deviceType":"iPad","reality":"physical"},
           "connection":{"transportType":"wired","pairingState":"paired"}}}
        ]}}
        """
        let phones = try await PhoneTransfer.devices { arguments, _ in
            try expect(arguments == ["devicectl", "list", "devices", "--json-output", "-", "--timeout", "12"],
                       "device discovery command")
            return Data(json.utf8)
        }
        try expect(phones.map(\.id) == ["phone", "wifi"] && phones.map(\.name) == ["Cable", "Wi-Fi"] &&
                   phones.map(\.wired) == [true, false], "physical available iPhones ordered by cable preference")
        do {
            _ = try await PhoneTransfer.devices { _, _ in Data(#"{"result":{"devices":[]}}"#.utf8) }
            throw TestFailure(detail: "empty discovery rejected")
        } catch PhoneTransfer.Failure.noDevices {}
    }

    private static func fetch(_ fixture: Fixture) async throws -> PhoneSnapshot {
        try await PhoneTransfer.fetch(from: .init(id: "phone", name: "Cable", wired: true),
                                      bundleID: "com.example.test") { arguments, directory in
            try await fixture.copy(arguments, directory)
        }
    }

    private static func reject(_ fixture: Fixture, with expected: PhoneTransfer.Failure) async throws {
        do {
            _ = try await fetch(fixture)
            throw TestFailure(detail: "invalid snapshot rejected")
        } catch let failure as PhoneTransfer.Failure {
            try expect(failure == expected, "specific snapshot failure")
        }
        let temp = await fixture.directory
        try expect(temp.map { !FileManager.default.fileExists(atPath: $0.path) } == true, "failed copy cleanup")
    }

    private static func expect(_ condition: Bool, _ subject: String) throws {
        guard condition else { throw TestFailure(detail: subject) }
    }
}
