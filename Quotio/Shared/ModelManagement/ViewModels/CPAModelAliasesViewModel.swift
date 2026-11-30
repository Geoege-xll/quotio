import Foundation
import Observation

/// 两个界面入口共用此状态与服务，不将别名策略保存到 UserDefaults 或 agent 私有配置中。
@MainActor @Observable
final class CPAModelAliasesViewModel {
    var sources: [CPAModelAliasSource] = []
    var aliases: [CPAModelAlias] = []
    var unavailableChannels: [String] = []
    var isLoading = false
    var isSaving = false
    var errorMessage: String?
    private(set) var status: WriteStatus?
    var canWrite: Bool { revision != nil && session?.isCurrent == true && !isLoading && !isSaving }

    enum WriteStatus: Equatable {
        case acceptedPending, observed

        var message: String {
            switch self {
            case .acceptedPending: "cpaAliases.acceptedPending".localized()
            case .observed: "cpaAliases.observed".localized()
            }
        }
    }

    @MainActor private struct Session {
        let host: QuotaViewModel
        let client: ManagementAPIClient
        let source: QuotaViewModel.RefreshContext
        let endpoint: URL

        var isCurrent: Bool {
            host.apiClient === client && host.canUseRefreshSource(source)
                && host.proxyManager.isCurrentLocalCatalog(endpoint, session: source.sessionID)
                && client.isBound(to: ManagementAPIClient.managementURL(for: host.proxyManager.baseURL))
        }
    }

    private var revision: ManagementAPIClient.ConfigVersion?
    private var receipt: CPAModelAliasService.Receipt?
    private var session: Session?
    private var service: CPAModelAliasService?
    private var generation = UUID()

    func load(host: QuotaViewModel?) async {
        guard !isSaving else { return }
        let request = UUID()
        generation = request
        guard let host, let client = host.apiClient,
              let endpoint = ModelCatalogClient.modelsURL(baseURL: host.proxyManager.baseURL + "/v1") else {
            clearSession()
            return
        }
        let current = Session(host: host, client: client, source: host.refreshContext(), endpoint: endpoint)
        guard current.isCurrent else { clearSession(); return }
        if session?.isCurrent != true || session?.client !== client || session?.host !== host {
            receipt = nil
            status = nil
            clearSnapshot()
        }
        session = current
        let service = CPAModelAliasService(client: client, isCurrent: { await current.isCurrent })
        self.service = service
        isLoading = true
        errorMessage = nil
        defer { if generation == request { isLoading = false } }
        await loadSnapshot(with: service, session: current, request: request)
    }

    func create(sourceID: String, alias: String, effort: String) async -> Bool {
        guard let source = sources.first(where: { $0.id == sourceID }) else { return false }
        return await write { service, revision in
            try await service.create(source: source, alias: alias, effort: effort, expectedRevision: revision)
        }
    }

    func delete(_ entry: CPAModelAlias) async {
        _ = await write { service, revision in
            try await service.delete(entry, expectedRevision: revision)
        }
    }

    private func write(_ submit: (CPAModelAliasService, ManagementAPIClient.ConfigVersion) async throws -> CPAModelAliasService.Receipt) async -> Bool {
        guard canWrite, let service, let session, let revision else { return false }
        isSaving = true
        status = nil
        receipt = nil
        errorMessage = nil
        defer { isSaving = false }
        let accepted: CPAModelAliasService.Receipt
        do { accepted = try await submit(service, revision) }
        catch {
            // 不显示解析器、网络或服务器正文。明确冲突与丢回执均要求用户重读，不自动续写。
            self.revision = nil
            if let error = error as? ManagementAPIClient.ProviderConfigError {
                errorMessage = error == .conflict ? "cpaAliases.conflict".localized() : error.localizedDescription
            } else if let error = error as? CPAModelAliasService.ValidationError {
                errorMessage = error.localizedDescription
            } else {
                errorMessage = "cpaAliases.writeRejected".localized()
            }
            return false
        }
        self.revision = nil
        receipt = accepted
        status = .acceptedPending
        // 回执成立即刻失效原目录；即使随后加载失败或会话换代，也不撤回已接受状态。
        guard session.isCurrent else { clearSnapshot(); return true }
        let refresh = session.host.invalidateModelsAfterCPAAccountChange(source: session.source)
        await loadSnapshot(with: service, session: session, request: generation)
        if session.isCurrent { await session.host.refreshModelsAfterCPAAccountChange(refresh) }
        if !session.isCurrent {
            clearSnapshot()
            status = .acceptedPending
        }
        return true
    }

    private func loadSnapshot(with service: CPAModelAliasService, session: Session, request: UUID) async {
        do {
            let snapshot = try await service.load()
            guard generation == request, session.isCurrent else { return }
            if let receipt, status == .acceptedPending {
                let observed = await service.confirms(receipt, snapshot: snapshot)
                guard generation == request, session.isCurrent else { return }
                if observed { status = .observed }
            }
            revision = snapshot.revision
            sources = snapshot.sources
            aliases = snapshot.aliases
            unavailableChannels = snapshot.unavailableChannels
            if snapshot.revision == nil { errorMessage = "cpaAliases.versionUnavailable".localized() }
            else if snapshot.catalogIDs == nil { errorMessage = "cpaAliases.catalogUnavailable".localized() }
        } catch {
            guard generation == request, session.isCurrent else { return }
            revision = nil
            errorMessage = "cpaAliases.reloadNeeded".localized()
        }
    }

    private func clearSnapshot() {
        revision = nil
        sources = []
        aliases = []
        unavailableChannels = []
    }

    private func clearSession() {
        session = nil
        service = nil
        receipt = nil
        status = nil
        clearSnapshot()
        errorMessage = "cpaAliases.startProxy".localized()
        isLoading = false
    }
}
