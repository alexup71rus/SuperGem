import SwiftUI

@main
struct SuperGemApp: App {
    @UIApplicationDelegateAdaptor(SuperGemAppDelegate.self) private var appDelegate
    var body: some Scene {
        WindowGroup {
            #if DEBUG
            // Hosted tests own their engines and terminate the host at the end of the run.
            if NSClassFromString("XCTestCase") != nil {
                ContentUnavailableView("Идёт проверка SuperGem", systemImage: "testtube.2",
                                       description: Text("После проверки приложение закроется автоматически."))
                    .onAppear { print("SuperGem: XCTest host active") }
            } else {
                ChatWindow()
            }
            #else
            ChatWindow()
            #endif
        }
    }
}

private struct ChatWindow: View {
    @StateObject private var chat = ChatSession(catalog: ModelCatalog(), skills: SkillLibrary(), hub: ToolHub(),
                                                store: ChatStore())

    var body: some View {
        ChatView(chat: chat, catalog: chat.catalog)
            .tint(.indigo)
            .environment(\.locale, Locale(identifier: "ru_RU"))
    }
}
