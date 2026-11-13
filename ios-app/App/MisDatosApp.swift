import BackgroundTasks
import MisDatosCore
import SwiftUI
import WidgetKit

@main
struct MisDatosApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = AppModel()

    init() { BackgroundRefresh.register() }

    var body: some Scene {
        WindowGroup {
            LinesView()
                .environmentObject(model)
                .onOpenURL { model.open($0) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { BackgroundRefresh.schedule() }
            if phase == .active { model.reload() }
        }
    }
}

/// Estado de la app: líneas guardadas y su último consumo.
@MainActor
final class AppModel: ObservableObject {
    @Published var accounts: [Account] = []
    @Published var panels: [String: PanelModel] = [:]
    @Published var refreshing: Set<String> = []
    @Published var messages: [String: String] = [:]
    @Published var deepLinkAccount: Account?

    let repo = UsageRepository.shared

    init() { reload() }

    func reload() {
        accounts = repo.accounts.list()
        panels = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, PanelModel.load($0, repo: repo)) })
    }

    func refresh(_ id: String) async {
        refreshing.insert(id)
        let result = await repo.refresh(id, minAge: 0)
        refreshing.remove(id)
        messages[id] = result.error
        if result.error == nil, let a = repo.accounts.get(id) { LowDataNotifier.check(a, result.entry) }
        reload()
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// Una por una, nunca en paralelo.
    func refreshAll() async {
        for a in accounts { await refresh(a.id) }
    }

    func save(_ account: Account, secret: String?) throws {
        try repo.accounts.save(account, secret: secret)
        repo.cache.delete(account.id) // datos de antes ya no aplican (pudo cambiar número o compañía)
        reload()
        WidgetCenter.shared.reloadAllTimelines()
    }

    func delete(_ id: String) {
        repo.deleteAccount(id)
        reload()
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// misdatos://line/<id>
    func open(_ url: URL) {
        guard url.scheme == "misdatos", url.host == "line" else { return }
        deepLinkAccount = repo.accounts.get(url.lastPathComponent)
    }
}

/// BGAppRefreshTask: iOS decide cuándo corre (no hay garantía de cada 30 min).
enum BackgroundRefresh {
    static let id = "mx.misdatos.refresh"

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { task in
            guard let task = task as? BGAppRefreshTask else { return }
            schedule() // siguiente oportunidad
            let work = Task {
                let repo = UsageRepository.shared
                let results = await repo.refreshAll(minAge: 25 * 60)
                for (id, r) in results where r.error == nil {
                    if let a = repo.accounts.get(id) { LowDataNotifier.check(a, r.entry) }
                }
                WidgetCenter.shared.reloadAllTimelines()
                task.setTaskCompleted(success: true)
            }
            task.expirationHandler = { work.cancel() }
        }
    }

    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: id)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}
