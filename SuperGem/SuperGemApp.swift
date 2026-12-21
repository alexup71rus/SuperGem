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
    @StateObject private var chats = PhoneChats(catalog: ModelCatalog(), skills: SkillLibrary(), hub: ToolHub())
    @State private var showChats = false

    var body: some View {
        ChatView(chat: chats.chat, catalog: chats.chat.catalog, showChats: { showChats = true })
            .id(ObjectIdentifier(chats.chat))
            .disabled(chats.changing)
            .sheet(isPresented: $showChats) { ConversationsView(chats: chats) }
            .tint(.indigo)
            .environment(\.locale, Locale(identifier: "ru_RU"))
    }
}
