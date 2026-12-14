import SwiftUI
import WebKit

struct ArtifactView: View {
    let artifact: Artifact
    var photo: Data? = nil
    let viewportHeight: CGFloat
    let expanded: Bool
    let toggleExpansion: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme
    @State private var unavailable = false

    var body: some View {
        if let seed = artifact.qr {
            QRCard(seed: seed, photo: photo)
                .clipShape(.rect(cornerRadius: 22))
        } else {
            VStack(spacing: 0) {
                if !unavailable, let toggleExpansion {
                    HStack {
                        Button(action: toggleExpansion) {
                            Label(expanded ? "Вернуться к чату" : "Развернуть карточку",
                                  systemImage: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                                .frame(height: 44)
                                .padding(.horizontal, 12)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(artifact.title)
                        .accessibilityIdentifier(expanded ? "collapseArtifact" : "expandArtifact")
                        Spacer(minLength: 0)
                    }
                }
                Group {
                    if unavailable {
                        ContentUnavailableView("Карточка недоступна", systemImage: "doc.text")
                    } else {
                        LocalArtifactPage(artifact: artifact, colorScheme: colorScheme, scrolls: expanded) {
                            unavailable = true
                            if expanded { toggleExpansion?() }
                        }
                    }
                }
                .frame(height: pageHeight)
                .frame(maxWidth: .infinity)
                .clipShape(.rect(cornerRadius: 22))
                .accessibilityLabel(artifact.title)
            }
        }
    }

    private var pageHeight: CGFloat {
        let preferred = CGFloat(artifact.height)
        guard viewportHeight > 0 else { return preferred }
        if toggleExpansion == nil { return viewportHeight }
        let available = max(1, viewportHeight - 44 - (expanded ? 12 : 0))
        return expanded ? available : min(preferred, available)
    }
}

private struct LocalArtifactPage: UIViewRepresentable {
    let artifact: Artifact
    let colorScheme: ColorScheme
    let scrolls: Bool
    let onError: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.dataDetectorTypes = []
        // Peer connections can bypass the page's subresource loader.
        let disablePeerConnections = """
        for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection']) {
            Object.defineProperty(window, name, { value: undefined, configurable: false, writable: false });
        }
        """
        config.userContentController.addUserScript(WKUserScript(
            source: disablePeerConnections, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page
        ))
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.underPageBackgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.bounces = false
        webView.scrollView.keyboardDismissMode = .interactive
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsLinkPreview = false
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        webView.overrideUserInterfaceStyle = colorScheme == .dark ? .dark : .light
        if webView.scrollView.isScrollEnabled && !scrolls {
            webView.endEditing(true)
        }
        webView.scrollView.isScrollEnabled = scrolls
        context.coordinator.load(artifact, in: webView, onError: onError)
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.loading?.cancel()
        webView.stopLoading()
        webView.navigationDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        private var artifactID: UUID?
        private var authorizedLoad: WKNavigation?
        private var expectsDocument = false
        private var onError: (() -> Void)?
        var loading: Task<Void, Never>?

        private static let resourceRule = """
        [
                {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
                {"trigger":{"url-filter":"^about:blank$"},"action":{"type":"ignore-previous-rules"}},
                {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}}
            ]
        """

        private static let ruleList = Task<WKContentRuleList, Error> {
            guard let list = try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "supergem-local-artifact-v1", encodedContentRuleList: resourceRule
            ) else {
                throw SuperGemError("Не удалось изолировать карточку.")
            }
            return list
        }

        func load(_ artifact: Artifact, in webView: WKWebView, onError: @escaping () -> Void) {
            self.onError = onError
            guard artifactID != artifact.id else { return }
            artifactID = artifact.id
            loading?.cancel()
            loading = Task { [weak self, weak webView] in
                do {
                    let ruleList = try await Self.ruleList.value
                    guard !Task.isCancelled, let self, let webView else { return }
                    webView.configuration.userContentController.removeAllContentRuleLists()
                    webView.configuration.userContentController.add(ruleList)
                    self.expectsDocument = true
                    self.authorizedLoad = webView.loadHTMLString(artifact.html, baseURL: nil)
                } catch {
                    if !Task.isCancelled { self?.onError?() }
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard expectsDocument, action.targetFrame?.isMainFrame == true,
                  action.navigationType == .other, action.request.url?.absoluteString == "about:blank" else {
                return .cancel
            }
            expectsDocument = false
            return .allow
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            if navigation === authorizedLoad { onError?() }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            if navigation === authorizedLoad { onError?() }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            onError?()
        }
    }
}
