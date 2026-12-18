import SwiftUI

/// Flat fields cover the native tools, including the distinction between omitting
/// an optional value and explicitly sending the empty string. Retain raw JSON for
/// nested and unrecognised schemas instead of losing information in a form.
struct ArgumentsEditor: View {
    @Binding var call: StudioCall
    let spec: StudioTool?
    @State private var json = false
    private var schema: StudioJSON.Object { (try? spec?.spec().schema) ?? [:] }
    private var required: [String] { schema["required"] as? [String] ?? [] }
    private var properties: [String: StudioJSON.Object] { schema["properties"] as? [String: StudioJSON.Object] ?? [:] }
    private var object: StudioJSON.Object? { try? StudioJSON.object(call.arguments, field: "Аргументы") }
    private var canUseForm: Bool {
        guard let object, spec != nil, Set(object.keys).isSubset(of: properties.keys) else { return false }
        if properties.isEmpty { return schema["additionalProperties"] as? Bool == false }
        return properties.values.allSatisfy { ["boolean", "string", "integer", "number"].contains($0["type"] as? String ?? "") }
            && object.values.allSatisfy { $0 is String || $0 is NSNumber }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if canUseForm {
                HStack {
                    Text(properties.isEmpty ? "Без аргументов" : "Аргументы").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                    Spacer()
                    Button(json ? "По полям" : "JSON") { json.toggle() }.buttonStyle(.link)
                }
            }
            if !canUseForm || json {
                TextArea(text: $call.arguments, prompt: "Аргументы в формате JSON", mono: true, minHeight: 74)
                    .frame(height: call.arguments.count > 140 ? 145 : 82)
                if !canUseForm, let keys = (try? spec?.spec().schema["properties"]) as? [String: Any], !keys.isEmpty {
                    Text("Поля — " + keys.keys.sorted().joined(separator: ", ")).muted()
                }
            } else {
                let names = required + properties.keys.filter { !required.contains($0) }.sorted()
                ForEach(names, id: \.self) { key in
                    let field = properties[key] ?? [:]
                    let kind = field["type"] as? String ?? "string"
                    let active = object?[key] != nil
                    let mandatory = required.contains(key)
                    HStack(spacing: 9) {
                        HStack(spacing: 5) {
                            if mandatory {
                                Image(systemName: "asterisk").font(.system(size: 8)).frame(width: 14)
                                    .foregroundStyle(Color.brand).help("Обязательное поле")
                            } else {
                                Toggle("Передать \(key)", isOn: Binding(get: { object?[key] != nil }, set: { enabled in
                                    if enabled {
                                        if kind == "boolean" { put(false, key) }
                                        else if kind == "number" || kind == "integer" { put(0, key) }
                                        else { put("", key) }
                                    } else { put(nil, key) }
                                })).labelsHidden().toggleStyle(.checkbox)
                            }
                            Text(key).font(.system(.callout, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                                .help(field["description"] as? String ?? key)
                        }.frame(width: 155, alignment: .leading)
                        if kind == "boolean" {
                            Picker(key, selection: Binding(get: { object?[key] as? Bool }, set: { put($0, key) })) {
                                Text("Выберите").tag(Bool?.none)
                                Text("Да").tag(Bool?.some(true))
                                Text("Нет").tag(Bool?.some(false))
                            }.labelsHidden()
                        } else if let options = field["enum"] as? [String] {
                            Picker(key, selection: text(key, kind)) {
                                Text("Выберите").tag("")
                                ForEach(options, id: \.self) { Text($0) }
                            }.labelsHidden()
                        } else {
                            TextField(mandatory ? "Обязательно" : active ? "Пустое значение" : "Необязательно",
                                      text: text(key, kind), axis: .vertical)
                                .lineLimit(1...4).textFieldStyle(.roundedBorder).accessibilityLabel(key)
                        }
                    }
                }
            }
        }
    }

    private func put(_ value: Any?, _ name: String) {
        guard var input = object else { return }
        input[name] = value
        if let json = try? StudioJSON.encode(input, pretty: true) { call.arguments = json }
    }

    private func text(_ name: String, _ kind: String) -> Binding<String> {
        Binding(get: {
            if let value = object?[name] as? NSNumber { return value.stringValue }
            return object?[name] as? String ?? ""
        }, set: { value in
            if kind == "integer", let n = Int(value) { put(n, name) }
            else if kind == "number", !value.hasSuffix("."), !value.hasSuffix(","),
                    let n = Double(value.replacingOccurrences(of: ",", with: ".")), n.isFinite { put(n, name) }
            else if value.isEmpty && required.contains(name) { put(nil, name) }
            else { put(value, name) }
        })
    }
}
