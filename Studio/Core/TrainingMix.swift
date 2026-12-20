import CryptoKit
import Foundation

/// Small, immutable description kept with the adapter even after a source is renamed.
struct TrainingRecipe: Codable, Equatable {
    struct Source: Codable, Equatable {
        let id: UUID
        let name: String
    }

    let sources: [Source]
    let parent: Source?
    let replayPercent: Int
    let replayCount: Int
    let replaySources: [String]
}

/// This ledger is local to the Mac. It contains no prompts, responses or tool output.
/// A child inherits its own copy so its parent can be removed independently.
struct TrainingHistory: Codable, Equatable {
    var trained = Set<String>()
    var trainedKeys = Set<String>()
    var heldOut = Set<String>()
    // A longer export of the same iPhone chat has a different content fingerprint.
    // Optional for histories saved before chat keys were recorded.
    var heldOutChats: Set<String>?
    // Unlike the cumulative ledger, this records the exact last pass, including its replay sample.
    var lastTraining: Set<String>?

    static func digest(_ value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }

    static func fingerprint(_ dialog: StudioRecord) throws -> String {
        // Generated call IDs differ when the same example is imported twice.
        // Preserve the links and order, ignoring the IDs themselves.
        var copy = dialog
        var refs = [String: String]()
        for i in copy.messages.indices {
            for j in copy.messages[i].calls.indices {
                let id = String(refs.count)
                refs[copy.messages[i].calls[j].id] = id
                copy.messages[i].calls[j].id = id
            }
            if let ref = copy.messages[i].resultFor { copy.messages[i].resultFor = refs[ref] }
        }
        return try digest(StudioJSON.encode(WireFormat.wire(copy, forRepair: true)))
    }

    mutating func record(_ train: [StudioRecord], test: [StudioRecord], hashes: [UUID: String],
                         aliases: [UUID: Set<String>] = [:]) {
        trained.formUnion(train.compactMap { hashes[$0.id] })
        for row in train {
            trainedKeys.formUnion(QualitySplit.keys(row).map(Self.digest))
            if let other = aliases[row.id] { trainedKeys.formUnion(other.map(Self.digest)) }
        }
        heldOut.formUnion(test.compactMap { hashes[$0.id] })
        heldOut.subtract(trained)
        var chats = heldOutChats ?? []
        for row in test {
            let keys = QualitySplit.keys(row) + Array(aliases[row.id] ?? [])
            chats.formUnion(keys.filter { $0.hasPrefix("phone:") }.map(Self.digest))
        }
        chats.subtract(trainedKeys)
        heldOutChats = chats.isEmpty ? nil : chats
    }
}

/// Prepare each set independently. A conversation may span multiple selected
/// rows within a set, never a boundary between two sets.
struct TrainingSource {
    let dataset: Dataset
    let records: Int
    let selected: Int
    let issues: Int
    let excluded: Int
    let dialogs: [StudioRecord]
    let hashes: [UUID: String]

    init(_ dataset: Dataset, rows: [StudioRecord]) throws {
        self.dataset = dataset
        let selection = TrainingSelection(rows)
        records = rows.count
        selected = selection.includedCount
        issues = rows.filter { $0.issue != nil || $0.rawDraft != nil || $0.attempt?.failure != nil }.count + selection.disconnected.count
        excluded = max(0, records - selected - issues)
        dialogs = selection.dialogs
        hashes = try Dictionary(uniqueKeysWithValues: dialogs.map { ($0.id, try TrainingHistory.fingerprint($0)) })
    }
}

enum ContinuationMode: Equatable {
    case automatic, newDialogs, extraEpochs
}

struct TrainingMix {
    var sources = [TrainingSource]()
    var train = [StudioRecord]()
    var test = [StudioRecord]()
    var repeats = 0
    var available = 0
    var duplicates = 0
    var replaySources = [String]()
    var history = TrainingHistory()
    var error: String?
    var fresh: Int { train.count - repeats }
    var ready: Bool { error == nil && !train.isEmpty }
    var replayOnly = false
    var approximateReplay = false
    var canRepeat = false

    static func assemble(sources: [TrainingSource], parent: UUID?, previous: TrainingHistory,
                         replayPercent: Int, validationPercent: Int, mode: ContinuationMode = .newDialogs) -> TrainingMix {
        var mix = TrainingMix(sources: sources, history: previous)
        var hashes = [UUID: String]()
        var firstID = [String: UUID]()
        var aliases = [UUID: Set<String>]()
        var incoming = [StudioRecord]()
        var reserved = Set<UUID>()
        var pool = [(row: StudioRecord, source: String, order: String)]()
        for source in sources {
            for row in source.dialogs {
                guard let hash = source.hashes[row.id] else { continue }
                if let original = firstID[hash] {
                    // The duplicate may provide the only link to its iPhone chat.
                    aliases[original, default: []].formUnion(QualitySplit.keys(row))
                    mix.duplicates += 1
                    continue
                }
                firstID[hash] = row.id
                hashes[row.id] = hash
                if let parent, previous.trained.contains(hash) {
                    pool.append((row, source.dataset.name, TrainingHistory.digest(parent.uuidString + hash)))
                } else {
                    if previous.heldOut.contains(hash) { reserved.insert(row.id) }
                    incoming.append(row)
                }
            }
        }
        if let chats = previous.heldOutChats {
            for row in incoming {
                let keys = QualitySplit.keys(row) + Array(aliases[row.id] ?? [])
                if keys.contains(where: { $0.hasPrefix("phone:") && chats.contains(TrainingHistory.digest($0)) }) {
                    reserved.insert(row.id)
                }
            }
        }
        let last = previous.lastTraining ?? previous.trained
        let previousPass = pool.filter { entry in
            guard let hash = hashes[entry.row.id] else { return false }
            return last.contains(hash)
        }
        mix.canRepeat = !previousPass.isEmpty
        // Even when a previous example isn't sampled this time, its prompt
        // and any duplicate's phone chat must stay out of validation.
        mix.history.record(pool.map(\.row), test: [], hashes: hashes, aliases: aliases)
        let hasNew = incoming.contains { !reserved.contains($0.id) }
        if parent != nil && (mode == .extraEpochs || (mode == .automatic && !hasNew && mix.canRepeat)) {
            mix.replayOnly = true
            mix.approximateReplay = previous.lastTraining == nil
            mix.available = previousPass.count
            mix.train = previousPass.map(\.row)
            mix.repeats = mix.train.count
            mix.replaySources = Array(Set(previousPass.map(\.source))).sorted()
            // Extra epochs never consume new or validation dialogs, even with validation off.
            if validationPercent > 0 {
                mix.test = incoming.filter { row in
                    guard let hash = hashes[row.id], previous.heldOut.contains(hash) else { return false }
                    let keys = QualitySplit.keys(row) + Array(aliases[row.id] ?? [])
                    return !keys.contains { mix.history.trainedKeys.contains(TrainingHistory.digest($0)) }
                }
            }
            mix.history.record(mix.train, test: mix.test, hashes: hashes, aliases: aliases)
            mix.history.lastTraining = Set(mix.train.compactMap { hashes[$0.id] })
            return mix
        }
        (mix.train, mix.test) = QualitySplit.partition(incoming, percent: validationPercent,
                                                       trainedKeys: mix.history.trainedKeys, reserved: reserved, aliases: aliases)
        if validationPercent > 0, mix.train.contains(where: { reserved.contains($0.id) }) {
            mix.error = "Один диалог связывает прежнюю проверку с обучающими запросами. Исключите пересекающиеся примеры или отключите проверку, чтобы учиться на всех."
            return mix
        }
        mix.available = pool.count
        if replayPercent > 0, !mix.train.isEmpty, !pool.isEmpty {
            let percent = min(50, replayPercent)
            let target = Double(mix.train.count * percent) / Double(100 - percent)
            // Same preview and worker input, a different sample for the next version.
            let chosen = pool.sorted { $0.order < $1.order }.prefix(max(1, Int(target.rounded())))
            mix.repeats = chosen.count
            mix.train.append(contentsOf: chosen.map(\.row))
            mix.replaySources = Array(Set(chosen.map(\.source))).sorted()
        }
        mix.history.record(mix.train, test: mix.test, hashes: hashes, aliases: aliases)
        mix.history.lastTraining = Set(mix.train.compactMap { hashes[$0.id] })
        return mix
    }
}
