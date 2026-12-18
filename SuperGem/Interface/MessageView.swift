import ImageIO
import SwiftUI

struct AttachmentButton: View {
    let item: Attachment
    let vision: Bool
    var localQR = false
    let preview: (Attachment) -> Void
    @Environment(\.displayScale) private var displayScale

    @MainActor private static let thumbnails: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    @MainActor static func clearThumbnails() { thumbnails.removeAllObjects() }

    @MainActor private var thumbnail: UIImage? {
        guard let bytes = item.jpeg else { return nil }
        let pixels = Int((42 * displayScale).rounded(.up))
        let key = "\(item.id)-\(pixels)" as NSString
        if let cached = Self.thumbnails.object(forKey: key) { return cached }
        guard let source = CGImageSourceCreateWithData(bytes as CFData, [
            kCGImageSourceShouldCache: false
        ] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: pixels,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        let result = UIImage(cgImage: image, scale: displayScale, orientation: .up)
        Self.thumbnails.setObject(result, forKey: key, cost: image.bytesPerRow * image.height)
        return result
    }

    private var summary: String {
        guard item.jpeg != nil else { return item.summary }
        if localQR { return "Фото · QR на iPhone" }
        if vision { return "Фото · В модель" }
        return item.usedOCR ? item.summary : "Фото · OCR на iPhone"
    }

    var body: some View {
        Button { preview(item) } label: {
            label.frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Открыть вложение")
    }

    @MainActor private var label: some View {
        HStack(spacing: 8) {
            if let image = thumbnail {
                Image(uiImage: image)
                    .resizable().scaledToFill()
                    .frame(width: 42, height: 42)
                    .clipShape(.rect(cornerRadius: 9))
            } else {
                Image(systemName: "doc.text.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.indigo)
                    .frame(width: 42, height: 42)
                    .background(.indigo.opacity(0.10), in: .rect(cornerRadius: 9))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).lineLimit(1).truncationMode(.middle).font(.subheadline.weight(.medium))
                Text(summary).font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct MessageView: View {
    let item: ChatItem
    let generating: Bool
    let preview: (Attachment) -> Void
    var qrPhoto: Data? = nil
    var artifactViewportHeight: CGFloat = 0
    var expandedArtifact: UUID? = nil
    var toggleArtifact: (UUID) -> Void = { _ in }

    var body: some View {
        if item.user {
            userMessage
        } else {
            assistantMessage
        }
    }

    private var userMessage: some View {
        VStack(alignment: .trailing, spacing: 4) {
            VStack(alignment: .leading, spacing: 9) {
                ForEach(item.attachments) { AttachmentButton(item: $0, vision: item.analyzesPhotos, localQR: item.localQR == true, preview: preview) }
                if !item.text.isEmpty {
                    RichMessage(source: item.text, fillsWidth: false)
                }
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 11)
            .background(.indigo.opacity(0.13), in: .rect(cornerRadius: 19))
            Text(item.createdAt, style: .time)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.trailing, 6)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 42)
    }

    private var assistantMessage: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image("Prism")
                    .resizable().frame(width: 24, height: 24)
                    .accessibilityHidden(true)
                Text("SuperGem").font(.subheadline.weight(.semibold))
                Text(item.createdAt, style: .time)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if !item.text.isEmpty && !generating {
                    Button { UIPasteboard.general.string = item.text } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.footnote.weight(.medium))
                            .frame(width: 32, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Скопировать ответ")
                    .foregroundStyle(.secondary)
                }
            }
            if item.isReasoning || !item.reasoning.isEmpty {
                ReasoningPanel(text: item.reasoning, duration: item.reasoningDuration, running: item.isReasoning)
            }
            if !item.activities.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    if item.activities.count > 1 {
                        Label("Ход работы", systemImage: "list.number")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.bottom, 5)
                    }
                    ForEach(Array(item.activities.enumerated()), id: \.element.id) { index, activity in
                        ActivityPanel(activity: activity, generating: generating, index: index,
                                      count: item.activities.count)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(.secondary.opacity(0.07), in: .rect(cornerRadius: 14))
            }
            if generating && !item.isReasoning {
                let pending = item.activities.contains { !$0.failed && $0.result.isEmpty }
                if let status = item.status, !status.isEmpty, !pending {
                    runningStatus(status)
                } else if item.text.isEmpty && !pending && item.artifacts.isEmpty {
                    runningStatus("Готовлю ответ")
                }
            }
            if !item.text.isEmpty {
                RichMessage(source: item.text, streaming: generating)
                    .padding(.vertical, 2)
            }
            if !item.sources.isEmpty { sources }
            if !item.references.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    Label("Kiwix · Источники", systemImage: "books.vertical").font(.caption.weight(.semibold))
                    ForEach(item.references) { reference in
                        DisclosureGroup {
                            Text(reference.text.isEmpty ? "Текст недоступен" : reference.text)
                                .font(.footnote).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(reference.title).font(.footnote.weight(.medium)).foregroundStyle(.primary)
                                Text(reference.archive).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(.secondary.opacity(0.08), in: .rect(cornerRadius: 14))
            }
            ForEach(item.artifacts) { artifact in
                ArtifactView(artifact: artifact, photo: qrPhoto, viewportHeight: artifactViewportHeight,
                             expanded: expandedArtifact == artifact.id) { toggleArtifact(artifact.id) }
                    .id(artifact.id)
            }
            if let problem = item.problem {
                Label(problem, systemImage: "info.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(9)
                    .background(.secondary.opacity(0.07), in: .rect(cornerRadius: 11))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sources: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(item.sources) { source in
                    Link(destination: source.url) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(source.title)
                                .lineLimit(2)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.primary)
                            Label(source.url.host ?? "", systemImage: "arrow.up.right")
                                .lineLimit(1)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .frame(width: 145, alignment: .leading)
                        .padding(10)
                        .background(.indigo.opacity(0.08), in: .rect(cornerRadius: 13))
                    }
                }
            }
        }
    }

    private func runningStatus(_ status: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
                .accessibilityHidden(true)
            Text(status).font(.caption.weight(.medium)).foregroundStyle(.secondary)
        }
    }
}

private struct ReasoningPanel: View {
    let text: String
    let duration: TimeInterval?
    let running: Bool

    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if !text.isEmpty {
                RichMessage(source: text, streaming: running)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
            }
        } label: {
            HStack(spacing: 7) {
                if running {
                    ProgressView().controlSize(.small)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "sparkle.magnifyingglass").foregroundStyle(.indigo)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(running ? "Размышляю" : "Ход рассуждения").font(.footnote.weight(.semibold)).foregroundStyle(Color.primary)
                        if let duration, !running, duration.isFinite, duration >= 0 {
                            Text(durationLabel(duration)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    if running, !expanded, !text.isEmpty {
                        Text(String(text.suffix(160)).replacingOccurrences(of: "\n", with: " "))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
            }
        }
        .tint(.primary)
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(.indigo.opacity(0.075), in: .rect(cornerRadius: 12))
    }

    private func durationLabel(_ duration: TimeInterval) -> String {
        if duration < 1 { return "< 1 с" }
        let seconds = Int(min(duration, 86_400).rounded())
        return seconds < 60 ? "\(seconds) с" : "\(seconds / 60) мин \(seconds % 60) с"
    }
}

private struct ActivityPanel: View {
    let activity: ToolActivity
    let generating: Bool

    let index: Int
    let count: Int

    private var summary: String? {
        if let location = activity.resolvedPlace { return location }
        guard !activity.detail.isEmpty,
              let data = try? JSONSerialization.jsonObject(with: Data(activity.detail.utf8)) as? [String: Any]
        else { return nil }
        if let query = data["query"] as? String, let section = data["section"] as? String, !section.isEmpty {
            return query + " · " + section
        }
        for key in ["query", "city", "currency", "name", "tool", "title", "path", "category"] {
            if let value = data[key] as? String, !value.isEmpty {
                return String(value.prefix(110)).replacingOccurrences(of: "\n", with: " ")
            }
        }
        return nil
    }

    private var pending: Bool { generating && activity.result.isEmpty && !activity.failed }
    private var finished: Bool { !activity.result.isEmpty && !activity.failed }

    private var symbol: String {
        if activity.failed { return "exclamationmark.circle" }
        return finished ? "checkmark.circle" : "circle.dotted"
    }

    private var resultStatus: String {
        if activity.failed { return "Ошибка" }
        if pending { return "Выполняется" }
        return finished ? "Готово" : "Прервано"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            if count > 1 {
                VStack(spacing: 3) {
                    Text("\(index + 1)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(activity.failed ? Color.orange : Color.indigo)
                        .frame(width: 23, height: 23)
                        .background((activity.failed ? Color.orange : Color.indigo).opacity(0.12), in: Circle())
                        .accessibilityLabel("Шаг \(index + 1) из \(count)")
                    if index + 1 < count {
                        Rectangle().fill(.quaternary).frame(width: 1).frame(minHeight: 10)
                    }
                }.padding(.top, 8)
            }
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 7) {
                    if let search = activity.search {
                        SearchExcerpts(search: search)
                    } else {
                        if !activity.detail.isEmpty { detail(activity.detail) }
                        if !activity.result.isEmpty {
                            if !activity.detail.isEmpty { Divider() }
                            detail(activity.result)
                        }
                    }
                }.padding(.vertical, 7)
            } label: {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(activity.name).font(.footnote.weight(.medium)).lineLimit(2)
                            if activity.privateRead {
                                Image(systemName: "lock").font(.caption2).foregroundStyle(.secondary)
                                    .accessibilityLabel("Личные данные")
                            }
                        }
                        if let summary {
                            Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    Spacer(minLength: 2)
                    if pending {
                        ProgressView().controlSize(.small).accessibilityLabel(resultStatus)
                    } else {
                        Image(systemName: symbol)
                            .foregroundStyle(activity.failed ? Color.orange : finished ? Color.indigo : Color.secondary)
                            .accessibilityLabel(resultStatus)
                        if activity.failed {
                            Text(resultStatus).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(minHeight: 40)
                .contentShape(Rectangle())
            }
            .tint(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func detail(_ value: String) -> some View {
        Text(value.count > 16_000 ? String(value.prefix(16_000)) + "…" : value)
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SearchExcerpts: View {
    let search: SearchEvidence

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(search.provider).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            if search.pages.isEmpty && search.articles.isEmpty {
                Text("Совпадений нет").foregroundStyle(.secondary)
            }
            ForEach(Array(search.pages.enumerated()), id: \.element.id) { index, page in
                Divider()
                Link(destination: page.url) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("[\(index + 1)] \(page.title)").fontWeight(.semibold).foregroundStyle(.primary)
                        Label([page.url.host, page.published].compactMap { $0 }.joined(separator: " · "),
                              systemImage: "arrow.up.right").font(.caption).foregroundStyle(.indigo)
                    }
                }
                if let snippet = page.snippet, !snippet.isEmpty { Text(snippet).textSelection(.enabled) }
            }
            ForEach(search.articles) { article in
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    Text(article.title).fontWeight(.semibold)
                    Text(article.archive).font(.caption).foregroundStyle(.secondary)
                }
                Text(article.text.isEmpty ? "Текст недоступен" : article.text).textSelection(.enabled)
            }
            if !search.unavailable.isEmpty {
                Text("Недоступны архивы " + search.unavailable.joined(separator: ", ")).foregroundStyle(.secondary)
            }
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
