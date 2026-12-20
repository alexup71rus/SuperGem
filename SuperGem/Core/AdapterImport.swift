import Foundation
import CryptoKit

#if canImport(llama)
/// Normalize external LoRA weights before they can reach the native loader.
/// The persisted file is always bound to the selected GGUF checkpoint.
enum AdapterImport {
    typealias Invalid = StudioAdapter.Failure
    private enum Scalar: String { case half = "F16", single = "F32", bfloat = "BF16" }

    private struct Factor {
        let name: String
        let width, height, offset: Int
        let type: Scalar
        var length: Int { width * height * (type == .single ? 4 : 2) }
    }

    private struct Pack {
        var title: String
        let alpha: Float
        let start: Int
        let factors: [Factor]
        var declaredRank: Int?
    }

    static func install(_ urls: [URL], baseURL: URL, checksum: String, directory: URL) throws -> String {
        guard urls.allSatisfy(\.isFileURL),
              let url = urls.first(where: { ["gguf", "safetensors"].contains($0.pathExtension.lowercased()) })
        else { throw Invalid.invalid }
        let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        let config: Data?
        if url.pathExtension.lowercased() == "safetensors" {
            guard urls.count == 2, let metadata = urls.first(where: { $0.lastPathComponent == "adapter_config.json" }) else {
                throw SuperGemError("Через «+» → «Файлы» выберите вместе .safetensors и adapter_config.json от одной LoRA.")
            }
            guard try StudioAdapter.identity(of: metadata).size <= 1_048_576 else { throw Invalid.invalid }
            config = try StudioAdapter.read(from: metadata)
        } else {
            guard urls.count == 1 else { throw SuperGemError("Выберите один адаптер GGUF.") }
            config = nil
        }
        let base = try StudioAdapter.inspectBase(at: baseURL, checksum: checksum)
        let bytes = try normalize(StudioAdapter.read(from: url), config: config,
                                  title: url.deletingPathExtension().lastPathComponent, base: base)
        let title = try StudioAdapter.validate(bytes, against: base)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let destination = directory.appendingPathComponent(checksum + "." + hash + ".gguf")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path),
           try StudioAdapter.checksum(of: destination, checkCancellation: {}) == hash { return title }
        try bytes.write(to: destination, options: .atomic)
        return title
    }

    static func normalize(_ data: Data, config: Data?, title: String, base: StudioAdapter.Base) throws -> Data {
        guard data.count <= StudioAdapter.maximumFileBytes else { throw Invalid.invalid }
        return try data.withUnsafeBytes { raw in
            var reader = StudioAdapter.Reader(bytes: raw)
            let pack: Pack
            if let config {
                pack = try peft(&reader, config: config, title: title, base: base)
            } else {
                guard let external = try gguf(&reader, title: title, base: base) else {
                    _ = try StudioAdapter.validate(data, against: base)
                    return data
                }
                pack = external
            }
            return try encode(pack, raw: raw, base: base)
        }
    }

    private static func gguf(_ reader: inout StudioAdapter.Reader, title: String, base: StudioAdapter.Base) throws -> Pack? {
        guard try reader.integer(UInt32.self) == 0x4655_4747,
              try reader.integer(UInt32.self) == 3 else { throw Invalid.invalid }
        let count = try reader.integer(UInt64.self)
        let entries = try reader.integer(UInt64.self)
        guard (2...UInt64(StudioAdapter.maximumTargets * 2)).contains(count), count.isMultiple(of: 2),
              (3...4096).contains(entries) else { throw Invalid.invalid }
        var keys = Set<String>(), fields = [String: String]()
        var alpha: Float?
        var alignment = 32
        for _ in 0..<entries {
            let key = try reader.string(maximum: 256)
            guard keys.insert(key).inserted else { throw Invalid.invalid }
            let type = try reader.integer(UInt32.self)
            switch key {
            case "general.type", "general.architecture", "adapter.type", "general.name", "supergem.base_sha256":
                guard type == 8 else { throw Invalid.invalid }
                fields[key] = try reader.string(maximum: 256)
            case "adapter.lora.alpha":
                guard type == 6 else { throw Invalid.invalid }
                alpha = Float(bitPattern: try reader.integer(UInt32.self))
            case "general.alignment":
                guard type == 4 else { throw Invalid.invalid }
                alignment = Int(try reader.integer(UInt32.self))
                guard (1...4096).contains(alignment), alignment.nonzeroBitCount == 1 else { throw Invalid.invalid }
            default:
                try reader.skipMetadata(type)
            }
            guard reader.offset <= 4 * 1_048_576 else { throw Invalid.invalid }
        }
        if fields["supergem.base_sha256"] != nil { return nil }
        guard fields["general.type"] == "adapter", fields["adapter.type"] == "lora", let alpha else {
            throw SuperGemError("Нужен файл LoRA для llama.cpp. Полная модель и модуль зрения не подходят.")
        }
        guard fields["general.architecture"] == base.architecture else { throw Invalid.incompatible }
        var factors = [Factor]()
        for _ in 0..<count {
            let name = try reader.string(maximum: 64)
            guard try reader.integer(UInt32.self) == 2 else { throw Invalid.invalid }
            let x = try reader.integer(UInt64.self), y = try reader.integer(UInt64.self)
            let scalar: Scalar
            switch try reader.integer(UInt32.self) {
            case 0: scalar = .single
            case 1: scalar = .half
            case 30: scalar = .bfloat
            default: throw Invalid.invalid
            }
            let offset = try reader.integer(UInt64.self)
            guard (1...65_536).contains(x), (1...65_536).contains(y), offset <= reader.bytes.count,
                  Int(offset).isMultiple(of: alignment) else { throw Invalid.invalid }
            factors.append(Factor(name: name, width: Int(x), height: Int(y), offset: Int(offset), type: scalar))
        }
        let start = (reader.offset + alignment - 1) & ~(alignment - 1)
        return Pack(title: fields["general.name"] ?? title, alpha: alpha, start: start, factors: factors)
    }

    private static func peft(_ reader: inout StudioAdapter.Reader, config: Data, title: String,
                             base: StudioAdapter.Base) throws -> Pack {
        guard ["gemma3", "gemma4"].contains(base.architecture) else {
            throw SuperGemError("Для этой модели выберите LoRA в формате GGUF. Прямой импорт PEFT доступен для Gemma.")
        }
        guard let settings = try JSONSerialization.jsonObject(with: config) as? [String: Any],
              settings["peft_type"] as? String == "LORA", let rank = settings["r"] as? Int,
              (1...1024).contains(rank), let alpha = settings["lora_alpha"] as? NSNumber,
              let source = settings["base_model_name_or_path"] as? String,
              source.lowercased().replacingOccurrences(of: "-", with: "").contains(base.architecture),
              ["use_dora", "use_rslora", "fan_in_fan_out", "lora_bias", "use_qalora"].allSatisfy({ settings[$0] as? Bool != true }),
              ["rank_pattern", "alpha_pattern"].allSatisfy({ (settings[$0] as? [String: Any] ?? [:]).isEmpty }),
              (settings["modules_to_save"] as? [String] ?? []).isEmpty,
              (settings["bias"] as? String ?? "none") == "none" else {
            throw SuperGemError("Нужна стандартная LoRA для выбранной Gemma с единым рангом и масштабом.")
        }
        let length = try reader.integer(UInt64.self)
        guard (2...4_194_304).contains(length), length <= reader.bytes.count - 8 else { throw Invalid.invalid }
        let start = 8 + Int(length)
        let header = Data(reader.bytes[8..<start])
        guard var tensors = try JSONSerialization.jsonObject(with: header) as? [String: Any] else { throw Invalid.invalid }
        tensors.removeValue(forKey: "__metadata__")
        guard (2...StudioAdapter.maximumTargets * 2).contains(tensors.count) else { throw Invalid.invalid }
        let names = ["self_attn.q_proj": "attn_q", "self_attn.k_proj": "attn_k", "self_attn.v_proj": "attn_v",
                     "self_attn.o_proj": "attn_output", "mlp.gate_proj": "ffn_gate", "mlp.up_proj": "ffn_up",
                     "mlp.down_proj": "ffn_down"]
        var factors = [Factor]()
        for (key, value) in tensors {
            let path = key.components(separatedBy: ".layers.")
            guard path.count == 2, ["base_model.model.model", "base_model.model.model.language_model",
                    "base_model.model.language_model.model", "model.language_model", "model"].contains(path[0]) else {
                throw Invalid.incompatible
            }
            let parts = path[1].split(separator: ".").map(String.init)
            guard parts.count == 5, let layer = Int(parts[0]), layer >= 0,
                  let label = names[parts[1] + "." + parts[2]], ["lora_A", "lora_B"].contains(parts[3]),
                  parts[4] == "weight", let tensor = value as? [String: Any],
                  let shape = tensor["shape"] as? [Int], shape.count == 2, shape.allSatisfy({ (1...65_536).contains($0) }),
                  let offsets = tensor["data_offsets"] as? [Int], offsets.count == 2, offsets[0] >= 0,
                  offsets[1] >= offsets[0], let type = Scalar(rawValue: tensor["dtype"] as? String ?? "")
            else { throw Invalid.invalid }
            let factor = Factor(name: "blk.\(layer).\(label).weight." + parts[3].lowercased(),
                                width: shape[1], height: shape[0], offset: offsets[0], type: type)
            guard offsets[1] - offsets[0] == factor.length else { throw Invalid.invalid }
            factors.append(factor)
        }
        return Pack(title: title, alpha: alpha.floatValue, start: start, factors: factors, declaredRank: rank)
    }

    private static func encode(_ pack: Pack, raw: UnsafeRawBufferPointer, base: StudioAdapter.Base) throws -> Data {
        guard pack.alpha.isFinite, pack.alpha > 0, pack.start <= raw.count else { throw Invalid.invalid }
        var previous = 0, table = [String: Factor]()
        for t in pack.factors.sorted(by: { $0.offset < $1.offset }) {
            guard t.offset >= previous, t.length <= raw.count - pack.start - t.offset,
                  table.updateValue(t, forKey: t.name) == nil else { throw Invalid.invalid }
            previous = t.offset + t.length
        }
        let keys = table.keys.filter { $0.hasSuffix(".lora_a") }.sorted()
        guard !keys.isEmpty, keys.count * 2 == table.count else { throw Invalid.invalid }
        var ordered = [Factor]()
        var rank = pack.declaredRank
        for key in keys {
            let target = String(key.dropLast(".lora_a".count))
            guard let a = table[key], let b = table[target + ".lora_b"], let shape = base.targetsByKey[target],
                  a.width == shape.input, b.height == shape.output, b.width == a.height,
                  (1...1024).contains(a.height), rank == nil || rank == a.height else { throw Invalid.incompatible }
            rank = a.height
            ordered += [a, b]
        }

        var result = Data()
        func put<T: FixedWidthInteger>(_ x: T) {
            withUnsafeBytes(of: x.littleEndian) { result.append(contentsOf: $0) }
        }
        func string(_ s: String) { put(UInt64(s.utf8.count)); result.append(contentsOf: s.utf8) }
        func aligned(_ n: Int) -> Int { (n + 31) & ~31 }
        put(UInt32(0x4655_4747)); put(UInt32(3)); put(UInt64(ordered.count)); put(UInt64(6))
        for (key, value) in [("general.name", pack.title), ("general.architecture", base.architecture),
                             ("general.type", "adapter"), ("adapter.type", "lora"), ("supergem.base_sha256", base.checksum)] {
            string(key); put(UInt32(8)); string(value)
        }
        string("adapter.lora.alpha"); put(UInt32(6)); put(pack.alpha.bitPattern)
        var size = 0
        for t in ordered {
            string(t.name); put(UInt32(2)); put(UInt64(t.width)); put(UInt64(t.height))
            put(UInt32(1)); put(UInt64(size))
            size += aligned(t.width * t.height * 2)
        }
        var offset = aligned(result.count)
        guard size <= StudioAdapter.maximumFileBytes - offset else { throw Invalid.invalid }
        result.count = offset + size
        try result.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            for t in ordered {
                try Task.checkCancellation()
                let source = pack.start + t.offset
                if t.type == .half {
                    UnsafeMutableRawBufferPointer(rebasing: out[offset..<(offset + t.length)])
                        .copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[source..<(source + t.length)]))
                } else {
                    for i in 0..<(t.width * t.height) {
                        let bits = t.type == .single
                            ? raw.loadUnaligned(fromByteOffset: source + 4 * i, as: UInt32.self)
                            : UInt32(raw.loadUnaligned(fromByteOffset: source + 2 * i, as: UInt16.self)) << 16
                        let value = Float16(Float(bitPattern: bits))
                        guard value.isFinite else { throw Invalid.invalid }
                        out.storeBytes(of: value.bitPattern, toByteOffset: offset + i * 2, as: UInt16.self)
                    }
                }
                offset += aligned(t.width * t.height * 2)
            }
        }
        return result
    }
}
#endif
