import AppKit
import Darwin
import Foundation

@main
struct StudioInstaller {
    private static let identifier = "local.supergem.studio"
    private static let appName = "SuperGem Studio.app"
    private static let fm = FileManager.default

    static func main() {
        let paths = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
        guard paths.count == 4 else { exit(EXIT_FAILURE) }
        do {
            try install(source: paths[0], target: paths[1])
        } catch {
            fputs("Не удалось установить SuperGem Studio. \(error.localizedDescription)\n", stderr)
            exit(EXIT_FAILURE)
        }
        do {
            try seedModels(in: paths[2], support: paths[3])
        } catch {
            fputs("SuperGem Studio установлена. Не удалось подготовить список моделей. \(error.localizedDescription)\n", stderr)
            exit(EXIT_FAILURE)
        }
    }

    private static func install(source: URL, target: URL) throws {
        guard target.lastPathComponent == appName, Bundle(url: source)?.bundleIdentifier == identifier else {
            throw SuperGemError("Неверная сборка SuperGem Studio.")
        }
        try ensureClosed()
        _ = try canReplace(target)

        let parent = target.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".SuperGemStudio-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }

        let next = staging.appendingPathComponent(appName, isDirectory: true)
        try fm.copyItem(at: source, to: next)
        let verification = Process()
        verification.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verification.arguments = ["--verify", "--deep", "--strict", next.path]
        try verification.run()
        verification.waitUntilExit()
        guard verification.terminationStatus == 0 else {
            throw SuperGemError("Проверка подписи пакета завершилась ошибкой.")
        }

        let replace = try canReplace(target)
        try ensureClosed()
        let flags = UInt32(replace ? RENAME_SWAP : RENAME_EXCL)
        guard Darwin.renamex_np(next.path, target.path, flags) == 0 else { throw posixError() }
    }

    private static func ensureClosed() throws {
        guard NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty else {
            throw SuperGemError("Закройте SuperGem Studio перед обновлением.")
        }
    }

    private static func canReplace(_ target: URL) throws -> Bool {
        guard let status = try fileStatus(target) else { return false }
        guard status.st_mode & S_IFMT == S_IFDIR, Bundle(url: target)?.bundleIdentifier == identifier else {
            throw SuperGemError("Путь уже занят другим объектом: \(target.path)")
        }
        return true
    }

    private static func seedModels(in build: URL, support: URL) throws {
        let list = support.appendingPathComponent("Models.txt")
        let database = support.appendingPathComponent("Studio.sqlite")
        guard try fileStatus(list) == nil, try fileStatus(database) == nil else { return }
        let paths = modelPaths(in: build)
        guard !paths.isEmpty else { return }

        try fm.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let directory = Darwin.open(support.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw posixError() }
        defer { Darwin.close(directory) }
        guard try fileStatus(list) == nil, try fileStatus(database) == nil else { return }
        guard Darwin.fchmod(directory, 0o700) == 0 else { throw posixError() }

        let temporary = ".Models-\(UUID().uuidString)"
        let fd = Darwin.openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        defer { _ = Darwin.unlinkat(directory, temporary, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard Darwin.fchmod(fd, 0o600) == 0 else { throw posixError() }
        try handle.write(contentsOf: Data((paths.joined(separator: "\n") + "\n").utf8))
        try handle.close()

        guard try fileStatus(database) == nil else { return }
        if Darwin.renameatx_np(directory, temporary, directory, list.lastPathComponent, UInt32(RENAME_EXCL)) != 0,
           errno != EEXIST {
            throw posixError()
        }
    }

    private static func modelPaths(in root: URL) -> [String] {
        guard let status = try? fileStatus(root), status.st_mode & S_IFMT == S_IFDIR,
              let files = fm.enumerator(at: root.resolvingSymlinksInPath(),
                                        includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                                        options: [.skipsPackageDescendants], errorHandler: { _, _ in true }) else {
            return []
        }
        var candidates: [(path: String, preferred: Bool)] = []
        for case let file as URL in files {
            let name = file.lastPathComponent.lowercased()
            guard name.hasSuffix(".gguf"), !name.contains("mmproj"),
                  file.path.rangeOfCharacter(from: .newlines) == nil,
                  let status = try? fileStatus(file), status.st_mode & S_IFMT == S_IFREG,
                  let header = try? StudioGGUF(url: file), header.kind == "model", header.blockCount > 0,
                  (try? header.checkTrainingSupport()) != nil else { continue }
            candidates.append((file.path, header.architecture == "lfm3"))
        }
        return candidates.sorted { lhs, rhs in
            if lhs.preferred != rhs.preferred { return lhs.preferred }
            return lhs.path < rhs.path
        }.map(\.path)
    }

    private static func fileStatus(_ url: URL) throws -> stat? {
        var status = stat()
        if lstat(url.path, &status) == 0 { return status }
        if errno == ENOENT { return nil }
        throw posixError()
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}
