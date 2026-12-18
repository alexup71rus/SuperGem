import SwiftUI

extension Color {
    static let brand = Color(nsColor: NSColor(name: nil) { style in
        if style.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor(srgbRed: 0.65, green: 0.67, blue: 1, alpha: 1)
        }
        return NSColor(srgbRed: 0.30, green: 0.28, blue: 0.79, alpha: 1)
    })
    static let action = Color(red: 0.345, green: 0.337, blue: 0.84)
    static let line = Color.primary.opacity(0.11)
    static let paper = Color(nsColor: .controlBackgroundColor)
    static let surface = Color(nsColor: .windowBackgroundColor)
    static let ink = Color.primary.opacity(0.035)
    static let success = Color(nsColor: .systemGreen)
}

extension View {
    func panel(_ padding: CGFloat = 17, radius: CGFloat = 14) -> some View {
        self.padding(padding)
            .background(Color.paper, in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(Color.line))
    }

    func mainAction() -> some View {
        self.buttonStyle(.borderedProminent).tint(Color.action).controlSize(.large)
    }

    func smallIcon(_ hint: String) -> some View {
        self.labelStyle(.iconOnly).buttonStyle(.borderless).help(hint).accessibilityLabel(hint)
    }

    func muted() -> some View {
        self.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    func heading() -> some View {
        self.font(.system(size: 15, weight: .semibold))
    }

    func chip(_ tint: Color = .secondary) -> some View {
        self.font(.system(size: 11, weight: .medium))
            .foregroundStyle(tint).padding(.horizontal, 8).padding(.vertical, 4)
            .background(tint.opacity(0.105), in: Capsule())
    }
}

struct BlockHeader<Actions: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var actions: () -> Actions
    init(_ title: String, _ subtitle: String = "", @ViewBuilder actions: @escaping () -> Actions = { EmptyView() }) {
        self.title = title
        self.subtitle = subtitle
        self.actions = actions
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 24, weight: .bold)).lineLimit(1)
                if !subtitle.isEmpty { Text(subtitle).foregroundStyle(.secondary).lineLimit(2) }
            }
            .layoutPriority(1)
            Spacer(minLength: 4)
            actions().fixedSize()
        }
        .padding(.horizontal, 26).padding(.top, 21).padding(.bottom, 19)
    }
}

struct StudioSearch: View {
    @Binding var text: String
    var placeholder = "Поиск"
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(placeholder, text: $text).textFieldStyle(.plain)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill") }.smallIcon("Очистить поиск")
            }
        }
        .padding(.horizontal, 9).frame(height: 30)
        .background(Color.ink, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.line))
    }
}

struct TextArea: View {
    @Binding var text: String
    var prompt: String
    var mono = false
    var minHeight: CGFloat = 86
    var autofocus = false
    var submit: (() -> Void)? = nil
    @State private var active = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(prompt).foregroundStyle(.tertiary).padding(.top, 9).padding(.horizontal, 12)
                    .allowsHitTesting(false)
            }
            PlainEditor(text: $text, active: $active, label: prompt, mono: mono, autofocus: autofocus, submit: submit)
                .padding(.horizontal, 7).padding(.vertical, 9)
        }
        .font(mono ? .system(size: 12.5, design: .monospaced) : .system(size: 14))
        .frame(minHeight: minHeight)
        .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(active ? Color.brand.opacity(0.85) : .line, lineWidth: active ? 2 : 1))
    }
}

/// Keep straight quotes in JSON, three hyphens in TXT, and exact whitespace in pasted content.
private struct PlainEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var active: Bool
    let label: String
    let mono: Bool
    let autofocus: Bool
    let submit: (() -> Void)?

    func makeCoordinator() -> Delegate { Delegate(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        guard let editor = scroll.documentView as? NSTextView else { return scroll }
        editor.delegate = context.coordinator
        editor.drawsBackground = false
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticTextCompletionEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.smartInsertDeleteEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.writingToolsBehavior = .none
        editor.textColor = .labelColor
        editor.font = mono ? .monospacedSystemFont(ofSize: 12.5, weight: .regular) : .systemFont(ofSize: 14)
        editor.setAccessibilityLabel(label)
        editor.string = text
        if autofocus {
            DispatchQueue.main.async { [weak editor] in
                guard let editor, let window = editor.window else { return }
                window.initialFirstResponder = editor
                window.makeFirstResponder(editor)
            }
        }
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let editor = view.documentView as? NSTextView else { return }
        editor.isEditable = context.environment.isEnabled
        if !editor.hasMarkedText(), text != editor.string {
            editor.string = text
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            editor.scrollRangeToVisible(editor.selectedRange())
        }
    }

    @MainActor final class Delegate: NSObject, NSTextViewDelegate {
        var parent: PlainEditor
        init(parent: PlainEditor) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            if let editor = notification.object as? NSTextView, !editor.hasMarkedText() { parent.text = editor.string }
        }
        func textDidBeginEditing(_ notification: Notification) { parent.active = true }
        func textDidEndEditing(_ notification: Notification) { parent.active = false }
        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)), let submit = parent.submit,
                  !textView.hasMarkedText() else { return false }
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                textView.insertText("\n", replacementRange: textView.selectedRange())
            } else { submit() }
            return true
        }
    }
}

struct NumberEntry: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    var width: CGFloat = 60
    var body: some View {
        HStack(spacing: 5) {
            TextField("", value: $value, format: .number.grouping(.never))
                .monospacedDigit().multilineTextAlignment(.trailing).frame(width: width)
                .onSubmit { bound() }
            Stepper("", value: $value, in: range).labelsHidden()
        }
        .onChange(of: value) { _, v in if v > range.upperBound || v < 0 { bound() } }
        .onDisappear { bound() }
    }
    private func bound() { value = min(range.upperBound, max(range.lowerBound, value)) }
}

struct EmptyPanel<Actions: View>: View {
    var icon: String
    var title: String
    var detail: String
    @ViewBuilder var actions: () -> Actions
    init(_ icon: String, _ title: String, _ detail: String, @ViewBuilder actions: @escaping () -> Actions = { EmptyView() }) {
        self.icon = icon
        self.title = title
        self.detail = detail
        self.actions = actions
    }
    var body: some View {
        VStack(spacing: 13) {
            Image(systemName: icon).font(.system(size: 31, weight: .medium)).foregroundStyle(Color.brand)
                .frame(width: 68, height: 68).background(Color.brand.opacity(0.09), in: RoundedRectangle(cornerRadius: 20))
                .accessibilityHidden(true)
            Text(title).font(.system(size: 19, weight: .semibold)).multilineTextAlignment(.center)
            Text(detail).foregroundStyle(.secondary).lineSpacing(3).multilineTextAlignment(.center)
                .frame(maxWidth: 390).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) { actions() }.padding(.top, 5)
        }
        .padding(22).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ModalTitle<Accessory: View>: View {
    var text: String
    @ViewBuilder var accessory: () -> Accessory
    init(_ text: String, @ViewBuilder accessory: @escaping () -> Accessory = { EmptyView() }) {
        self.text = text
        self.accessory = accessory
    }
    var body: some View {
        HStack {
            Text(text).font(.system(size: 19, weight: .semibold))
            Spacer()
            accessory()
        }.padding(.horizontal, 22).padding(.vertical, 17)
        Divider()
    }
}

struct ModalFooter<Actions: View>: View {
    @Environment(\.dismiss) private var dismiss
    var error: String?
    var cancel: String = "Отмена"
    @ViewBuilder var actions: () -> Actions
    var body: some View {
        Divider()
        HStack(spacing: 12) {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                    .lineLimit(3).help(error).textSelection(.enabled)
            }
            Spacer(minLength: 0)
            Button(cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            actions()
        }.controlSize(.large).padding(.vertical, 14).padding(.horizontal, 20)
    }
}

struct ListItem<Content: View>: View {
    let active: Bool
    var action: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            content().frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 11).padding(.vertical, 9)
                .background(active ? Color.brand.opacity(0.13) : Color.primary.opacity(hover ? 0.05 : 0),
                            in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hover = $0 }
            .accessibilityAddTraits(active ? .isSelected : [])
    }
}

func exampleCount(_ n: Int) -> String {
    let word = (11...14).contains(n % 100) ? "примеров" :
        n % 10 == 1 ? "пример" : (2...4).contains(n % 10) ? "примера" : "примеров"
    return "\(n) \(word)"
}
