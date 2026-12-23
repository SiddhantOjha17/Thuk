import SwiftUI

struct RootView: View {
    @Environment(APIClient.self) private var api
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab = 0
    @State private var chat = ChatViewModel()

    var selectedTabBinding: Binding<Int> {
        Binding(get: { selectedTab }, set: { selectedTab = $0 })
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            HomeView(switchToChat: { selectedTab = 1 })
                .tabItem { Label("Home",     systemImage: "house") }
                .tag(0)

            ChatView()
                .tabItem { Label("Chat",     systemImage: "bubble.left") }
                .badge(chat.pendingCategoryCount)
                .tag(1)

            ExpenseListView()
                .tabItem { Label("Expenses", systemImage: "list.bullet") }
                .tag(2)

            InsightsView()
                .tabItem { Label("Insights", systemImage: "chart.pie") }
                .tag(3)

            WalletView()
                .tabItem { Label("Wallet",   systemImage: "wallet.bifold") }
                .tag(4)
        }
        .toolbarBackground(Color.thukSurface, for: .tabBar)
        .toolbarBackground(.visible, for: .tabBar)
        .environment(chat)
        .task { await chat.loadOpenImports() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await chat.loadOpenImports() } }
        }
    }
}
