import Foundation
#if os(iOS)
import SwiftUI
import UIKit
#endif

enum MarkdownBlock: Equatable {
    enum Alignment: Equatable { case leading, center, trailing }
    struct ListLine: Equatable {
        let marker: String
        let text: String
        let depth: Int
    }
    case paragraph(String)
    case heading(Int, String)
    case fence(String, String)
    case quote(String)
    case list([ListLine])
    case table([String], [Alignment], [[String]])
    case rule

    static func parse(_ source: String) -> [MarkdownBlock] {
        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var blocks: [MarkdownBlock] = []
        var index = 0

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                index += 1
            } else if let fence = fenceStart(trimmed) {
                index += 1
                let start = index
                while index < lines.count && !isFenceEnd(lines[index], token: fence.token, count: fence.count) { index += 1 }
                blocks.append(.fence(fence.language, lines[start..<index].joined(separator: "\n")))
                if index < lines.count { index += 1 }
            } else if let title = heading(trimmed) {
                blocks.append(.heading(title.level, title.text))
                index += 1
            } else if isRule(trimmed) {
                blocks.append(.rule)
                index += 1
            } else if let (headers, alignments) = tableStart(at: index, lines: lines) {
                index += 2
                var rows: [[String]] = []
                while index < lines.count, !startsBlock(lines[index]),
                      let row = tableCells(lines[index]) {
                    rows.append(Array(row.prefix(headers.count)) + Array(repeating: "", count: max(0, headers.count - row.count)))
                    index += 1
                }
                blocks.append(.table(headers, alignments, rows))
            } else if trimmed.hasPrefix(">") {
                var quote: [String] = []
                while index < lines.count {
                    let current = lines[index].trimmingCharacters(in: .whitespaces)
                    guard current.hasPrefix(">") else { break }
                    quote.append(String(current.dropFirst()).trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                blocks.append(.quote(quote.joined(separator: "\n")))
            } else if let firstItem = listLine(line) {
                var items = [firstItem]
                index += 1
                while index < lines.count {
                    let current = lines[index]
                    if let item = listLine(current) {
                        items.append(item)
                    } else if let last = items.last,
                              !current.trimmingCharacters(in: .whitespaces).isEmpty,
                              current.first?.isWhitespace == true,
                              !startsBlock(current) {
                        items[items.count - 1] = ListLine(marker: last.marker, text: last.text + "\n" + current.trimmingCharacters(in: .whitespaces), depth: last.depth)
                    } else { break }
                    index += 1
                }
                blocks.append(.list(items))
            } else {
                let start = index
                index += 1
                while index < lines.count && !startsBlock(lines[index]) && tableStart(at: index, lines: lines) == nil {
                    index += 1
                }
                blocks.append(.paragraph(lines[start..<index].joined(separator: "\n")))
            }
        }
        return blocks
    }

    private static func startsBlock(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || trimmed.hasPrefix(">") || fenceStart(trimmed) != nil ||
               heading(trimmed) != nil || isRule(trimmed) || listLine(line) != nil
    }

    private static func heading(_ line: String) -> (level: Int, text: String)? {
        guard line.hasPrefix("#") else { return nil }
        let count = line.prefix(while: { $0 == "#" }).count
        let tail = line.dropFirst(count)
        guard (1...6).contains(count), tail.first?.isWhitespace == true else { return nil }
        var title = String(tail).trimmingCharacters(in: .whitespaces)
        if let closing = title.lastIndex(where: { $0 != "#" }), title[closing].isWhitespace {
            title = String(title[...closing]).trimmingCharacters(in: .whitespaces)
        }
        return (count, title)
    }

    private static func fenceStart(_ line: String) -> (token: Character, count: Int, language: String)? {
        guard let token = line.first, token == "`" || token == "~" else { return nil }
        let count = line.prefix(while: { $0 == token }).count
        guard count >= 3 else { return nil }
        let rest = line.dropFirst(count).trimmingCharacters(in: .whitespaces)
        guard !rest.contains(token) else { return nil }
        return (token, count, String(rest.prefix(while: { !$0.isWhitespace }).prefix(32)))
    }

    private static func isFenceEnd(_ line: String, token: Character, count: Int) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count >= count && trimmed.allSatisfy { $0 == token }
    }

    private static func isRule(_ line: String) -> Bool {
        guard let marker = line.first, marker == "-" || marker == "*" || marker == "_" else { return false }
        let compact = line.filter { !$0.isWhitespace }
        return compact.count >= 3 && compact.allSatisfy { $0 == marker }
    }

    private static func listLine(_ line: String) -> ListLine? {
        let indentation = line.prefix(while: \.isWhitespace).reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        let start = line.drop(while: \.isWhitespace)
        let depth = min(3, indentation / 2)
        if let first = start.first, ["-", "+", "*"].contains(first), start.dropFirst().first?.isWhitespace == true {
            let text = start.dropFirst().trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("[ ] ") { return ListLine(marker: "○", text: String(text.dropFirst(4)), depth: depth) }
            if text.hasPrefix("[x] ") || text.hasPrefix("[X] ") {
                return ListLine(marker: "✓", text: String(text.dropFirst(4)), depth: depth)
            }
            return ListLine(marker: "•", text: text, depth: depth)
        }
        let numbers = start.prefix(while: { $0.isASCII && $0.isNumber }).prefix(10)
        guard !numbers.isEmpty, numbers.count <= 9 else { return nil }
        let tail = start.dropFirst(numbers.count)
        guard let delimiter = tail.first, delimiter == "." || delimiter == ")",
              tail.dropFirst().first?.isWhitespace == true else { return nil }
        return ListLine(marker: String(numbers) + ".", text: tail.dropFirst().trimmingCharacters(in: .whitespaces), depth: depth)
    }

    private static func tableStart(at index: Int, lines: [String]) -> ([String], [Alignment])? {
        guard index + 1 < lines.count, lines[index + 1].contains("-"),
              let headers = tableCells(lines[index]), let separators = tableCells(lines[index + 1]),
              !headers.isEmpty, headers.count == separators.count else { return nil }
        var alignments: [Alignment] = []
        for rule in separators {
            let left = rule.hasPrefix(":")
            let right = rule.hasSuffix(":")
            let dashes = rule.dropFirst(left ? 1 : 0).dropLast(right ? 1 : 0)
            guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            alignments.append(left && right ? .center : right ? .trailing : .leading)
        }
        return (headers, alignments)
    }

    private static func tableCells(_ line: String) -> [String]? {
        guard line.contains("|") else { return nil }
        let line = line.trimmingCharacters(in: .whitespaces)
        var cells: [String] = []
        var cell = ""
        var separators = 0
        var delimiterAtEnd = false
        var activeCodeFence = 0
        var index = line.startIndex
        while index < line.endIndex {
            let character = line[index]
            let nextIndex = line.index(after: index)
            if character == "\\", nextIndex < line.endIndex, line[nextIndex] == "|" {
                cell.append("|")
                delimiterAtEnd = false
                index = line.index(after: nextIndex)
            } else if character == "`" {
                let count = line[index...].prefix(while: { $0 == "`" }).count
                let end = line.index(index, offsetBy: count)
                if activeCodeFence == count {
                    activeCodeFence = 0
                } else if activeCodeFence == 0 && hasClosingTickRun(line[end...], count: count) {
                    activeCodeFence = count
                }
                cell += String(line[index..<end])
                delimiterAtEnd = false
                index = end
            } else {
                if character == "|" && activeCodeFence == 0 {
                    cells.append(cell.trimmingCharacters(in: .whitespaces))
                    cell = ""
                    separators += 1
                    delimiterAtEnd = true
                } else {
                    cell.append(character)
                    delimiterAtEnd = false
                }
                index = nextIndex
            }
        }
        guard separators > 0 else { return nil }
        if !delimiterAtEnd { cells.append(cell.trimmingCharacters(in: .whitespaces)) }
        if line.hasPrefix("|") { cells.removeFirst() }
        return cells.isEmpty ? nil : cells
    }

    private static func hasClosingTickRun(_ line: Substring, count: Int) -> Bool {
        var ticks = 0
        for char in line {
            if char == "`" {
                ticks += 1
            } else {
                if ticks == count { return true }
                ticks = 0
            }
        }
        return ticks == count
    }
}

#if os(iOS)
struct RichMessage: View {
    let source: String
    var streaming = false
    var fillsWidth = true

    @State private var document: [MarkdownBlock] = []
    @State private var pending = ""
    @State private var update: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(document.enumerated()), id: \.offset) { _, block in
                MarkdownBlockView(block: block).equatable()
            }
        }
        .frame(maxWidth: fillsWidth ? .infinity : nil, alignment: .leading)
        .environment(\.openURL, OpenURLAction { url in
            guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme), url.host != nil else {
                return .discarded
            }
            return .systemAction
        })
        .onChange(of: source, initial: true) { _, text in render(text, immediately: !streaming || document.isEmpty) }
        .onChange(of: streaming) { _, isStreaming in if !isStreaming { render(source, immediately: true) } }
        .onDisappear {
            update?.cancel()
            update = nil
        }
    }

    private func render(_ text: String, immediately: Bool) {
        pending = text
        if immediately {
            update?.cancel()
            update = nil
            document = MarkdownBlock.parse(text)
        } else if update == nil {
            update = Task { @MainActor in
                do {
                    try await Task.sleep(for: .milliseconds(65))
                } catch { return }
                document = MarkdownBlock.parse(pending)
                update = nil
            }
        }
    }
}

private struct MarkdownBlockView: View, Equatable {
    let block: MarkdownBlock

    var body: some View {
        switch block {
        case .paragraph(let value):
            inline(value).lineSpacing(3)
        case .heading(let level, let value):
            inline(value)
                .font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
                .accessibilityAddTraits(.isHeader)
        case .fence(let language, let content):
            CodeBlock(language: language, content: content)
        case .quote(let value):
            HStack(spacing: 10) {
                Capsule().fill(.indigo.opacity(0.35)).frame(width: 3)
                inline(value)
                    .lineSpacing(3)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .list(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(items.indices, id: \.self) { index in
                    let item = items[index]
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(item.marker).foregroundStyle(.indigo).monospacedDigit()
                        inline(item.text).lineSpacing(3)
                    }
                    .padding(.leading, CGFloat(item.depth) * 17)
                }
            }
        case .table(let headers, let alignments, let rows):
            MarkdownTable(headers: headers, alignments: alignments, rows: rows)
        case .rule:
            Divider()
        }
    }
}

private struct CodeBlock: View {
    let language: String
    let content: String
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(language.isEmpty ? "Код" : language)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = content
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.footnote.weight(.medium))
                        .frame(width: 32, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(copied ? "Код скопирован" : "Скопировать код")
            }
            .padding(.leading, 14)
            .padding(.trailing, 5)
            .background(.secondary.opacity(0.07))
            Divider()
            ScrollView(.horizontal) {
                Text(content.isEmpty ? " " : content)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .lineSpacing(3)
                    .padding(.all, 12)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .defaultScrollAnchor(.leading)
        }
        .background(.secondary.opacity(0.055), in: .rect(cornerRadius: 13))
        .overlay {
            RoundedRectangle(cornerRadius: 13).strokeBorder(.secondary.opacity(0.14))
        }
        .clipShape(.rect(cornerRadius: 13))
        .onChange(of: content) { _, _ in copied = false }
    }
}

private struct MarkdownTable: View {
    let headers: [String]
    let alignments: [MarkdownBlock.Alignment]
    let rows: [[String]]

    @State private var visibleWidth: CGFloat = 0

    private var widths: [CGFloat] {
        let minimums = headers.indices.map { column in
            let longest = rows.prefix(40).reduce(headers[column].count) { max($0, $1[column].count) }
            return min(240, max(98, CGFloat(longest) * 6.7 + 25))
        }
        let extra = max(0, visibleWidth - minimums.reduce(0, +)) / CGFloat(max(1, headers.count))
        return minimums.map { $0 + extra }
    }

    var body: some View {
        let widths = widths
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                row(headers, widths: widths, header: true)
                    .background(.indigo.opacity(0.10))
                ForEach(rows.indices, id: \.self) { index in
                    Divider()
                    row(rows[index], widths: widths, header: false)
                        .background(index.isMultiple(of: 2) ? Color.clear : Color.secondary.opacity(0.045))
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .background(.secondary.opacity(0.036), in: .rect(cornerRadius: 13))
        .overlay {
            RoundedRectangle(cornerRadius: 13).strokeBorder(.secondary.opacity(0.16))
        }
        .clipShape(.rect(cornerRadius: 13))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { visibleWidth = $0 }
        .accessibilityLabel("Таблица")
    }

    private func row(_ values: [String], widths: [CGFloat], header: Bool) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(values.indices, id: \.self) { column in
                inline(values[column])
                    .font(header ? .footnote.weight(.semibold) : .footnote)
                    .multilineTextAlignment(textAlignment(alignments[column]))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .frame(width: widths[column], alignment: frameAlignment(alignments[column]))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(header ? .isHeader : [])
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func textAlignment(_ alignment: MarkdownBlock.Alignment) -> TextAlignment {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    private func frameAlignment(_ alignment: MarkdownBlock.Alignment) -> Alignment {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }
}

private func inline(_ value: String) -> some View {
    let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    let content = (try? AttributedString(markdown: value, options: options)) ?? AttributedString(value)
    return Text(content).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
}
#endif
