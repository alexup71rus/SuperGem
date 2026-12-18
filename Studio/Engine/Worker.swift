import Foundation
import Darwin

/// A short-lived child of the app. No server, user content in argv, network, or text logs.
/// Framed input plus a live control pipe lets the worker exit if the app disappears.
enum StudioWorker {
    static let flag = "--studio-worker"
    static let limit = 128 * 1_048_576

    private static func read(_ count: Int) throws -> Data {
        var buffer = Data()
        while buffer.count < count {
            guard let part = try FileHandle.standardInput.read(upToCount: min(65_536, count - buffer.count)), !part.isEmpty else {
                throw SuperGemError("Задание передано не полностью.")
            }
            buffer.append(part)
        }
        return buffer
    }

    private static func post(_ event: StudioEvent) {
        do {
            var data = try JSONEncoder().encode(event)
            data.append(10)
            try FileHandle.standardOutput.write(contentsOf: data)
        } catch { _exit(2) }
    }

    static func run() async -> Int32 {
        do {
            let length = try read(4).withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).littleEndian) }
            guard length > 0, length <= limit else { throw SuperGemError("Задание превышает 128 МБ. Разделите набор на части.") }
            let job = try JSONDecoder().decode(StudioJob.self, from: read(length))
            DispatchQueue.global(qos: .utility).async {
                // All further bytes and EOF mean the parent has stopped the job.
                _ = try? FileHandle.standardInput.read(upToCount: 1)
                _exit(3)
            }
            let send: StudioSink = { event in post(event) }
            switch job {
            case let .train(model, job):
                post(.trained(try StudioTrainer.run(model: model, job: job, send: send)))
            case let .compare(model, test):
                try await StudioInference.compare(url: model, trial: test, send: send)
            case let .evaluate(model, adapter, records):
                post(.evaluated(try await QualityEvaluator.evaluate(model: model, adapter: adapter, records: records, send: send)))
            }
            post(.done)
            return 0
        } catch {
            post(.failed(error.localizedDescription))
            return 1
        }
    }
}

final class WorkerConnection: @unchecked Sendable {
    private let process = Process()
    private let request = Pipe()
    private let reply = Pipe()
    private let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                                reason: "Локальное вычисление SuperGem Studio")
    deinit { ProcessInfo.processInfo.endActivity(activity) }

    func start(_ job: StudioJob, onEvent: @escaping @MainActor (StudioEvent) -> Void) throws {
        guard let binary = Bundle.main.executableURL else { throw SuperGemError("Не найден файл движка Studio.") }
        process.executableURL = binary
        process.arguments = [StudioWorker.flag]
        process.standardInput = request
        process.standardOutput = reply
        process.standardError = FileHandle.nullDevice
        _ = fcntl(request.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var finished = false
            var end: StudioEvent?
            do {
                let body = try JSONEncoder().encode(job)
                guard body.count <= StudioWorker.limit else { throw SuperGemError("Задание превышает 128 МБ. Разделите набор на части.") }
                var len = UInt32(body.count).littleEndian
                try request.fileHandleForWriting.write(contentsOf: withUnsafeBytes(of: &len) { Data($0) })
                try request.fileHandleForWriting.write(contentsOf: body)
                var rest = Data()
                let decoder = JSONDecoder()
                while let data = try reply.fileHandleForReading.read(upToCount: 65_536), !data.isEmpty {
                    rest.append(data)
                    guard rest.count <= StudioWorker.limit else { throw SuperGemError("Слишком большой ответ локального движка.") }
                    while let i = rest.firstIndex(of: 10) {
                        let event = try decoder.decode(StudioEvent.self, from: rest[..<i])
                        rest.removeSubrange(...i)
                        switch event {
                        case .done: finished = true
                        case .failed: end = event
                        default: DispatchQueue.main.async { onEvent(event) }
                        }
                    }
                }
            } catch {
                end = .failed(error.localizedDescription)
                stop()
            }
            process.waitUntilExit()
            try? request.fileHandleForWriting.close()
            try? reply.fileHandleForReading.close()
            let final = end ?? (finished && process.terminationStatus == 0 ? StudioEvent.done :
                StudioEvent.failed("Движок завершился до конца операции. Проверьте файл модели и доступную память."))
            DispatchQueue.main.async { onEvent(final) }
        }
    }

    func stop() {
        if process.isRunning { process.terminate() }
    }
}
