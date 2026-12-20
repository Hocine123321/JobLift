import SwiftUI

@main
struct RenderNodeApp: App {
    @StateObject private var connection: ConnectionManager
    @StateObject private var settings: AppSettings
    @StateObject private var environment: EnvironmentMonitor
    @StateObject private var history: JobHistoryStore
    @StateObject private var engine: WorkerEngine
    @StateObject private var liveActivity: LiveActivityManager
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let connection = ConnectionManager()
        let settings = AppSettings()
        let environment = EnvironmentMonitor()
        let history = JobHistoryStore()
        let engine = WorkerEngine(
            connection: connection,
            settings: settings,
            environment: environment,
            history: history
        )
        _connection = StateObject(wrappedValue: connection)
        _settings = StateObject(wrappedValue: settings)
        _environment = StateObject(wrappedValue: environment)
        _history = StateObject(wrappedValue: history)
        _engine = StateObject(wrappedValue: engine)
        _liveActivity = StateObject(
            wrappedValue: LiveActivityManager(
                engine: engine,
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
                .preferredColorScheme(settings.appearance.colorScheme)
                .tint(Theme.accent)
                .task {
                    engine.start()
                    liveActivity.start()
                }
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
        Group {
            if #available(iOS 18.0, *) {
                liquidGlassTabs
            } else {
                classicTabs
            }
        }
        .background(Theme.background.ignoresSafeArea())
        .fullScreenCover(item: $engine.viewerSession) { session in
            SiteViewerView(session: session)
        }
        .sensoryFeedback(.selection, trigger: tab)
        .sensoryFeedback(trigger: engine.lastFinishSignal) { _, signal in
            guard let signal else { return nil }
            switch signal.state {
            case "completed": return .success
            case "failed": return .error
            case "interrupted": return .warning
            default: return nil
            }
        }
    }

    /// The system Liquid Glass tab bar. On iOS 27 the Dashboard tab takes the
    /// prominent role, which lifts it out of the bar into its own glass circle
    /// at the trailing edge; the remaining destinations stay in the bar.
    ///
    /// `TabRole.prominent` shipped with the iOS 27 SDK (Xcode 27 / Swift 6.4),
    /// so builds with the iOS 26 SDK fall back to a regular tab.
    @available(iOS 18.0, *)
    private var liquidGlassTabs: some View {
        TabView(selection: $tab) {
            #if compiler(>=6.4)
            if #available(iOS 27.0, *) {
                Tab(
                    AppTab.dashboard.title,
                    systemImage: AppTab.dashboard.symbol,
                    value: AppTab.dashboard,
                    role: .prominent
                ) {
                    DashboardView(selectedTab: $tab)
                }
            } else {
                Tab(
                    AppTab.dashboard.title,
                    systemImage: AppTab.dashboard.symbol,
                    value: AppTab.dashboard
                ) {
                    DashboardView(selectedTab: $tab)
                }
            }
            #else
            Tab(
                AppTab.dashboard.title,
                systemImage: AppTab.dashboard.symbol,
                value: AppTab.dashboard
            ) {
                DashboardView(selectedTab: $tab)
            }
            #endif
            Tab(AppTab.jobs.title, systemImage: AppTab.jobs.symbol, value: AppTab.jobs) {
                JobsView()
            }
            .badge(engine.queuedJobs.count)
            Tab(AppTab.connection.title, systemImage: AppTab.connection.symbol, value: AppTab.connection) {
                ConnectionView()
            }
            Tab(AppTab.settings.title, systemImage: AppTab.settings.symbol, value: AppTab.settings) {
                SettingsView()
            }
        }
        .modifier(LiquidGlassTabBarBehavior())
    }

    private var classicTabs: some View {
        TabView(selection: $tab) {
            DashboardView(selectedTab: $tab)
                .tabItem { Label(AppTab.dashboard.title, systemImage: AppTab.dashboard.symbol) }
                .tag(AppTab.dashboard)
            JobsView()
                .tabItem { Label(AppTab.jobs.title, systemImage: AppTab.jobs.symbol) }
                .badge(engine.queuedJobs.count)
                .tag(AppTab.jobs)
            ConnectionView()
                .tabItem { Label(AppTab.connection.title, systemImage: AppTab.connection.symbol) }
                .tag(AppTab.connection)
            SettingsView()
                .tabItem { Label(AppTab.settings.title, systemImage: AppTab.settings.symbol) }
                .tag(AppTab.settings)
        }
    }
}

/// Keeps content readable while scrolling: the Liquid Glass tab bar shrinks out
/// of the way on scroll down and returns on scroll up. iOS 26 and later only.
private struct LiquidGlassTabBarBehavior: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.tabBarMinimizeBehavior(.onScrollDown)
        } else {
            content
        }
    }
}
