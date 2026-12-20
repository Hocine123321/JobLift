import SwiftUI

@main
struct RenderNodeApp: App {
    @StateObject private var connection: ConnectionManager
    @StateObject private var settings: AppSettings
    @StateObject private var environment: EnvironmentMonitor
    @StateObject private var history: JobHistoryStore
    @StateObject private var engine: WorkerEngine
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let connection = ConnectionManager()
        let settings = AppSettings()
        let environment = EnvironmentMonitor()
        let history = JobHistoryStore()
        _connection = StateObject(wrappedValue: connection)
        _settings = StateObject(wrappedValue: settings)
        _environment = StateObject(wrappedValue: environment)
        _history = StateObject(wrappedValue: history)
        _engine = StateObject(
            wrappedValue: WorkerEngine(
                connection: connection,
                settings: settings,
                environment: environment,
                history: history
            )
        )
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(connection)
                .environmentObject(settings)
                .environmentObject(environment)
                .environmentObject(history)
                .environmentObject(engine)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .task { engine.start() }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        engine.appWillEnterForeground()
                    case .background:
                        engine.appDidEnterBackground()
                    case .inactive:
                        break
                    @unknown default:
                        break
                    }
                }
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var engine: WorkerEngine
    @State private var tab: AppTab = .dashboard

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            Group {
                switch tab {
                case .dashboard:
                    DashboardView(selectedTab: $tab)
                case .jobs:
                    JobsView()
                case .connection:
                    ConnectionView()
                case .settings:
                    SettingsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            BottomTabBar(selection: $tab)
        }
    }
}

private struct BottomTabBar: View {
    @Binding var selection: AppTab

    var body: some View {
        HStack(spacing: 0) {
            ForEach(AppTab.allCases) { item in
                Button {
                    withAnimation(.snappy(duration: 0.22)) {
                        selection = item
                    }
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 16, weight: selection == item ? .semibold : .regular))
                        Text(item.title)
                            .font(Theme.sans(10, weight: selection == item ? .medium : .regular))
                        Capsule()
                            .fill(selection == item ? Theme.accent : Color.clear)
                            .frame(width: 13, height: 2)
                    }
                    .foregroundStyle(selection == item ? Theme.accent : Theme.textTertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 2)
        .background(
            Theme.surfaceQuiet
                .overlay(alignment: .top) {
                    Rectangle().fill(Theme.border).frame(height: 1)
                }
                .ignoresSafeArea(edges: .bottom)
        )
    }
}
