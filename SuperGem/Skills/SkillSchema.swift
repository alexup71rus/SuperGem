import Foundation
import CoreFoundation

enum SkillSchema {
    private static let types: Set<String> = ["object", "array", "string", "number", "integer", "boolean", "null"]
    private static let supported: Set<String> = [
        "type", "description", "title", "default", "examples", "properties", "required",
        "additionalProperties", "items", "minItems", "maxItems", "minLength", "maxLength",
        "minimum", "maximum", "enum"
    ]

    static func check(_ schema: [String: Any], depth: Int = 0) throws {
        guard depth < 16, let type = primaryType(schema), types.contains(type),
              Set(schema.keys).isSubset(of: supported) else { throw invalidSchema }
        if let source = schema["properties"] {
            guard type == "object", let properties = source as? [String: [String: Any]] else { throw invalidSchema }
            for rule in properties.values { try check(rule, depth: depth + 1) }
        }
        if let source = schema["required"] {
            guard type == "object", let names = source as? [String] else { throw invalidSchema }
            let properties = schema["properties"] as? [String: Any] ?? [:]
            guard names.allSatisfy({ properties[$0] != nil }) else { throw invalidSchema }
        }
        if let source = schema["additionalProperties"] {
            guard type == "object", let flag = source as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID()
            else { throw invalidSchema }
        }
        if let source = schema["items"] {
            guard type == "array", let items = source as? [String: Any] else { throw invalidSchema }
            try check(items, depth: depth + 1)
        }
        for (lower, upper, allowedTypes, whole) in [
            ("minItems", "maxItems", ["array"], true),
            ("minLength", "maxLength", ["string"], true),
            ("minimum", "maximum", ["number", "integer"], false)
        ] {
            for key in [lower, upper] {
                guard let source = schema[key] else { continue }
                guard allowedTypes.contains(type), let value = number(source),
                      !whole || (value >= 0 && value.rounded() == value) else { throw invalidSchema }
            }
            if let minimum = number(schema[lower]), let maximum = number(schema[upper]), minimum > maximum {
                throw invalidSchema
            }
        }
        if let source = schema["enum"] {
            guard let choices = source as? [Any], !choices.isEmpty else { throw invalidSchema }
            var base = schema
            base.removeValue(forKey: "enum")
            for choice in choices {
                guard (try? validate(choice, against: base)) != nil else { throw invalidSchema }
            }
        }
    }

    static func validate(_ value: Any, against schema: [String: Any], path: String = "Данные") throws {
        let nullable = schema["type"] is [String]
        let type = nullable && value is NSNull ? "null" : primaryType(schema)
        let error = SuperGemError("\(path) — ожидается значение типа \(type ?? "?") с ограничениями из схемы.")
        switch type {
        case "object":
            guard let object = value as? [String: Any] else { throw error }
            let properties = schema["properties"] as? [String: [String: Any]] ?? [:]
            for name in schema["required"] as? [String] ?? [] where object[name] == nil {
                throw SuperGemError("\(path) — отсутствует поле «\(name)».")
            }
            for (name, field) in object {
                if let rule = properties[name] {
                    try validate(field, against: rule, path: "\(path).\(name)")
                } else if schema["additionalProperties"] as? Bool == false {
                    throw SuperGemError("\(path) — лишнее поле. Разрешены только: " + properties.keys.sorted().joined(separator: ", ") + ".")
                }
            }
        case "array":
            guard let array = value as? [Any], within(Double(array.count), schema, "minItems", "maxItems")
            else { throw error }
            if let items = schema["items"] as? [String: Any] {
                for (index, item) in array.enumerated() {
                    try validate(item, against: items, path: "\(path)[\(index + 1)]")
                }
            }
        case "string":
            guard let string = value as? String,
                  within(Double(string.unicodeScalars.count), schema, "minLength", "maxLength") else { throw error }
        case "number", "integer":
            guard let number = number(value), type != "integer" || number.rounded() == number,
                  within(number, schema, "minimum", "maximum") else { throw error }
        case "boolean":
            guard let boolean = value as? NSNumber, CFGetTypeID(boolean) == CFBooleanGetTypeID() else { throw error }
        case "null":
            guard value is NSNull else { throw error }
        default:
            throw invalidSchema
        }
        if let choices = schema["enum"] as? [Any] {
            let options: JSONSerialization.WritingOptions = [.fragmentsAllowed, .sortedKeys]
            let encoded = try? JSONSerialization.data(withJSONObject: value, options: options)
            guard encoded != nil, choices.contains(where: {
                (try? JSONSerialization.data(withJSONObject: $0, options: options)) == encoded
            }) else {
                if let names = choices as? [String], let data = try? JSONEncoder().encode(names), data.count <= 512 {
                    throw SuperGemError("\(path) — выбери одно из допустимых значений \(String(decoding: data, as: UTF8.self)).")
                }
                throw error
            }
        }
    }

    private static func primaryType(_ schema: [String: Any]) -> String? {
        if let type = schema["type"] as? String { return type }
        guard let union = schema["type"] as? [String], union.count == 2, union.contains("null"),
              let type = union.first(where: { $0 != "null" }) else { return nil }
        return type
    }

    private static func within(_ value: Double, _ schema: [String: Any], _ minimum: String, _ maximum: String) -> Bool {
        value >= (number(schema[minimum]) ?? -.infinity) && value <= (number(schema[maximum]) ?? .infinity)
    }

    private static func number(_ value: Any?) -> Double? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite else { return nil }
        return value.doubleValue
    }

    private static var invalidSchema: SuperGemError {
        SuperGemError("Схема карточки содержит неподдерживаемые или некорректные поля.")
    }
}
