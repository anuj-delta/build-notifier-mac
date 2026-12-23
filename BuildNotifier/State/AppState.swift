import Foundation
import SwiftUI

// MARK: - App State

enum AppScreen {
    case loading
    case onboarding
    case projectSelection
    case main
}

@MainActor
@Observable
final class AppState {
    // MARK: - Navigation
    var currentScreen: AppScreen = .loading
    
    // MARK: - User Data (CircleCI)
    var currentUser: User?
    var projects: [Project] = []
    var buildsByProject: [String: [Build]] = [:] { didSet { updateBuildActivity() } }
    var pendingApprovals: [PendingApproval] = []
    /// Workflows the user canceled. They read as canceled before CircleCI reports it.
    private(set) var canceledWorkflowIds: Set<String> = [] { didSet { updateBuildActivity() } }
    var workflowApprovalSupport: [String: Bool] = [:]
    /// Keyed by workflow id, and saved so a restart does not drop them.
    var armedAutoApprovals: [String: ArmedAutoApproval] = [:] {
        didSet {
            guard armedAutoApprovals != oldValue else { return }
            UserDefaults.standard.set(try? JSONEncoder().encode(armedAutoApprovals), forKey: Self.armedAutoApprovalsKey)
        }
    }
    var notifiedApprovals: Set<String> = []
    var notifiedSuccessWorkflows: Set<String> = []
    var notifiedFailedWorkflows: Set<String> = []
    var notifiedStartedWorkflows: Set<String> = []

    // Celebration dedup (in-memory; seeded at baseline so relaunch doesn't re-fire)
    var celebratedSuccessWorkflows: Set<String> = []
    var playedFailureSoundWorkflows: Set<String> = []

    // Branches the user deployed via the Deploy-a-Branch modal this session.
    // Their success fires confetti and their failure plays the failure sound,
    // even when the branch isn't in `productionBranches`. Cleared on relaunch.
    var deployedBranchKeys: Set<String> = []
    var celebratedVercelDeployments: Set<String> = []
    var playedFailureVercelDeployments: Set<String> = []

    // MARK: - User Data (Vercel)
    var vercelUser: VercelUserInfo?
    var vercelTeams: [VercelTeam] = []
    var vercelProjects: [VercelProject] = []
    var deploymentsByProject: [String: [VercelDeployment]] = [:] { didSet { updateBuildActivity() } }
    var notifiedVercelDeployments: Set<String> = []

    // MARK: - Preferences
    var preferences: UserPreferences = .load()
    
    // MARK: - UI State
    var isLoading = false
    var error: String?
    var showingSettings = false
    var availableUpdate: ReleaseInfo?
    
    // MARK: - Services
    let poller: BuildPoller
    let vercelPoller: VercelPoller
    let autoApprovalPoller: AutoApprovalPoller
    
    init(
        poller: BuildPoller? = nil,
        vercelPoller: VercelPoller? = nil,
        autoApprovalPoller: AutoApprovalPoller? = nil
    ) {
        self.poller = poller ?? BuildPoller()
        self.vercelPoller = vercelPoller ?? VercelPoller()
        self.autoApprovalPoller = autoApprovalPoller ?? AutoApprovalPoller()
        self.poller.appState = self
        self.vercelPoller.appState = self
        self.autoApprovalPoller.appState = self
    }
    
    // MARK: - Computed Properties
    
    var watchedProjects: [WatchedProject] {
        preferences.watchedProjects.filter { $0.isEnabled }
    }
    
    var watchedVercelProjects: [WatchedVercelProject] {
        preferences.watchedVercelProjects.filter { $0.isEnabled }
    }

    var armedAutoApprovalWorkflowIds: Set<String> {
        Set(armedAutoApprovals.keys)
    }

    var approvalCapableWorkflowIds: Set<String> {
        Set(workflowApprovalSupport.compactMap { workflowId, supportsApproval in
            supportsApproval ? workflowId : nil
        })
    }
    
    var hasCircleCIToken: Bool {
        KeychainService.shared.hasToken()
    }
    
    var hasVercelToken: Bool {
        KeychainService.shared.hasVercelToken()
    }
    
    var hasAnyIntegration: Bool {
        hasCircleCIToken || hasVercelToken
    }
    
    var overallStatus: OverallStatus {
        // Check for pending approvals first
        if !pendingApprovals.isEmpty {
            return .pendingApproval
        }
        
        // Check builds - look at the LATEST build per branch per project
        var hasRunning = false
        var hasFailure = false
        var hasSuccess = false
        
        // CircleCI builds
        for (_, builds) in buildsByProject {
            var branchLatest: [String: Build] = [:]
            for build in builds {
                let branch = build.branch ?? "unknown"
                if branchLatest[branch] == nil || build.buildNum > (branchLatest[branch]?.buildNum ?? 0) {
                    branchLatest[branch] = build
                }
            }
            
            for (_, build) in branchLatest {
                let status = build.buildStatus
                if status.isRunning { hasRunning = true }
                if status.isFailure { hasFailure = true }
                if status.isSuccess { hasSuccess = true }
            }
        }
        
        // Vercel deployments
        for (_, deployments) in deploymentsByProject {
            if let latest = deployments.first {
                let status = latest.deploymentStatus
                if status.isRunning { hasRunning = true }
                if status.isFailure { hasFailure = true }
                if status.isSuccess { hasSuccess = true }
            }
        }
        
        if hasFailure { return .failing }
        if hasRunning { return .running }
        if hasSuccess { return .passing }
        return .unknown
    }

    /// Stored so the menu bar spinner, which reads it on every frame, does not re-derive the
    /// status of every build each time.
    private(set) var hasActiveBuildActivity = false

    private func updateBuildActivity() {
        let active = buildsByProject.values.contains { $0.contains { $0.buildStatus.isRunning && !isCanceled($0) } }
            || deploymentsByProject.values.contains { $0.contains { $0.deploymentStatus.isRunning } }
        if active != hasActiveBuildActivity { hasActiveBuildActivity = active }
    }

    /// A deploy to any tracked environment is in flight (its workflow is still
    /// running; a held one waits on a person and does not count). Drives the deploying glyph.
    var isDeploying: Bool {
        deployingBranchBySlugByEnv.values.contains { !$0.isEmpty }
    }

    /// Rotation phase (0..<1) for the animated menu bar spinner. `MenuBarExtra`
    /// only re-renders its label - and thus redraws the status item - when a
    /// tracked observable input changes, not on the label's own `@State` or a
    /// `TimelineView`. So a timer advances this observable phase and the label
    /// reads it, which is the same path that swaps the idle/spinner/approval icon.
    var deploySpinnerPhase: Double = 0
    private var deploySpinnerTimer: Timer?

    /// Whether the animated loader should be spinning: any build/deploy is active
    /// and the user hasn't turned the loader off.
    private var wantsSpinnerAnimation: Bool {
        preferences.showDeployLoader && hasActiveBuildActivity
    }

    /// Start or stop the spinner timer to match `wantsSpinnerAnimation`. Called by
    /// the poller after it refreshes build state, and when the preference changes.
    func refreshDeploySpinner() {
        if wantsSpinnerAnimation {
            guard deploySpinnerTimer == nil else { return }
            let step = 1.0 / Double(MenuBarGlyph.spinnerFrames)
            let interval = MenuBarGlyph.spinnerPeriod * step
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.deploySpinnerPhase = (self.deploySpinnerPhase + step)
                        .truncatingRemainder(dividingBy: 1)
                }
            }
            timer.tolerance = interval / 4
            RunLoop.main.add(timer, forMode: .common)
            deploySpinnerTimer = timer
        } else {
            deploySpinnerTimer?.invalidate()
            deploySpinnerTimer = nil
            deploySpinnerPhase = 0
        }
    }

    static let maxBranchesPerProject = 5

    /// One card per repository, newest first, each carrying the branches to show and the
    /// build and deployments on them. Stored rather than computed: the menu rebuilds this on
    /// every redraw otherwise, including on every keystroke in its search field.
    private(set) var repoCards: [RepoCard] = []

    func regroupCards() {
        var vercelByRepoSlug: [String: [WatchedVercelProject]] = [:]
        var unlinkedVercel: [WatchedVercelProject] = []
        for project in watchedVercelProjects {
            if let slug = project.repoSlug?.lowercased() {
                vercelByRepoSlug[slug, default: []].append(project)
            } else {
                unlinkedVercel.append(project)
            }
        }

        var result: [(card: RepoCard, latest: Date)] = []

        for project in watchedProjects {
            let vercel = vercelByRepoSlug.removeValue(forKey: project.slug.lowercased()) ?? []
            result.append(makeCard(
                id: project.id,
                title: project.repoName,
                circleCI: project,
                vercel: vercel
            ))
        }

        // Vercel projects deploying a repository CircleCI isn't watching get their own card,
        // one per repository so two projects on the same repo (e.g. web and docs) stay together.
        for slug in vercelByRepoSlug.keys.sorted() {
            let projects = vercelByRepoSlug[slug] ?? []
            guard let first = projects.first else { continue }
            result.append(makeCard(
                id: "vercel:\(first.id)",
                title: slug.split(separator: "/").last.map(String.init) ?? slug,
                circleCI: nil,
                vercel: projects
            ))
        }

        for project in unlinkedVercel {
            result.append(makeCard(
                id: "vercel:\(project.id)",
                title: project.projectName,
                circleCI: nil,
                vercel: [project]
            ))
        }

        repoCards = result
            .filter { !$0.card.branches.isEmpty }
            .sorted { lhs, rhs in
                if lhs.latest != rhs.latest { return lhs.latest > rhs.latest }
                if lhs.card.title != rhs.card.title {
                    return lhs.card.title.lowercased() < rhs.card.title.lowercased()
                }
                return lhs.card.id < rhs.card.id
            }
            .map(\.card)
    }

    /// One repository's card, and the timestamp it ranks by: the newest activity on it from
    /// either provider.
    private func makeCard(
        id: String,
        title: String,
        circleCI: WatchedProject?,
        vercel: [WatchedVercelProject]
    ) -> (card: RepoCard, latest: Date) {
        var buildsByBranch: [String: [Build]] = [:]
        for build in circleCI.flatMap({ buildsByProject[$0.slug] }) ?? [] {
            buildsByBranch[build.branch ?? "unknown", default: []].append(build)
        }

        var deploymentsByBranch: [String: [BranchDeployment]] = [:]
        for project in vercel {
            for deployment in deploymentsByProject[project.id] ?? [] {
                let branch = deployment.meta?.branch ?? "unknown"
                deploymentsByBranch[branch, default: []]
                    .append(BranchDeployment(project: project, deployment: deployment))
            }
        }

        // Keep the most recently active branches so feature branches surface alongside
        // main/develop instead of being crowded out. Rank and pick by timestamp rather than
        // trusting either API's response order, so the right branch wins even if the stored
        // builds or deployments are ever reordered.
        var latestByBranch: [String: Date] = [:]
        for (branch, builds) in buildsByBranch {
            latestByBranch[branch] = builds.compactMap(\.activityDate).max() ?? .distantPast
        }
        for (branch, deployments) in deploymentsByBranch {
            let latest = deployments.map(\.deployment.createdDate).max() ?? .distantPast
            latestByBranch[branch] = max(latestByBranch[branch] ?? .distantPast, latest)
        }

        let branchesByRecency = latestByBranch.keys.sorted { b1, b2 in
            let d1 = latestByBranch[b1] ?? .distantPast
            let d2 = latestByBranch[b2] ?? .distantPast
            if d1 != d2 { return d1 > d2 }
            return b1 < b2
        }

        let pinned = pinnedBranches(circleCI: circleCI, vercel: vercel)
        var selectedBranches = Array(branchesByRecency.prefix(Self.maxBranchesPerProject))
        for branch in branchesByRecency where pinned.contains(branch) && !selectedBranches.contains(branch) {
            selectedBranches.append(branch)
        }

        let branches: [BranchActivity] = selectedBranches.map { branch in
            let jobs = buildsByBranch[branch] ?? []
            let build = jobs.max(by: {
                ($0.activityDate ?? .distantPast) < ($1.activityDate ?? .distantPast)
            })
            return BranchActivity(
                branch: branch,
                build: build,
                span: build.map { WorkflowSpan(jobs: siblings(of: $0, in: jobs)) },
                deployments: newestPerTarget(deploymentsByBranch[branch] ?? [], order: vercel)
            )
        }

        return (
            card: RepoCard(id: id, title: title, circleCI: circleCI, vercel: vercel, branches: branches),
            latest: latestByBranch.values.max() ?? .distantPast
        )
    }

    /// Branches that must show even when they are older than the top-N by recency: the branch
    /// live (or mid-deploy) on each environment, and the branch in production on Vercel.
    /// Otherwise a long-lived deploy branch silently drops off and its badge never renders.
    private func pinnedBranches(circleCI: WatchedProject?, vercel: [WatchedVercelProject]) -> Set<String> {
        var pinned: Set<String> = []

        if let slug = circleCI?.slug {
            for env in DeployEnvironment.allCases {
                if let branch = deployedBranchBySlugByEnv[env]?[slug] { pinned.insert(branch) }
                if let branch = deployingBranchBySlugByEnv[env]?[slug] { pinned.insert(branch) }
            }
        }

        for project in vercel {
            let production = (deploymentsByProject[project.id] ?? [])
                .filter(\.isProduction)
                .max(by: { $0.createdDate < $1.createdDate })
            if let branch = production?.meta?.branch { pinned.insert(branch) }
        }

        return pinned
    }

    /// One deployment per project and target, newest first, so a branch redeployed ten times
    /// shows one chip per environment rather than ten. Ordered by the project's position in the
    /// watchlist, and production before preview within a project.
    private func newestPerTarget(
        _ deployments: [BranchDeployment],
        order: [WatchedVercelProject]
    ) -> [BranchDeployment] {
        var newest: [String: BranchDeployment] = [:]
        for item in deployments {
            let key = "\(item.project.id)#\(item.deployment.target ?? "preview")"
            if let existing = newest[key], existing.deployment.createdDate >= item.deployment.createdDate {
                continue
            }
            newest[key] = item
        }

        let projectRank = Dictionary(
            uniqueKeysWithValues: order.enumerated().map { ($0.element.id, $0.offset) }
        )
        return newest.values.sorted { lhs, rhs in
            let lhsRank = projectRank[lhs.project.id] ?? order.count
            let rhsRank = projectRank[rhs.project.id] ?? order.count
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            if lhs.deployment.isProduction != rhs.deployment.isProduction { return lhs.deployment.isProduction }
            return lhs.deployment.createdDate > rhs.deployment.createdDate
        }
    }

    /// The other jobs of `build`'s workflow. A build with no workflow id stands alone rather
    /// than matching every other id-less build on the branch.
    private func siblings(of build: Build, in jobs: [Build]) -> [Build] {
        guard let id = build.workflows?.workflowId else { return [build] }
        return jobs.filter { $0.workflows?.workflowId == id }
    }

    /// The branch currently live on each deploy environment per project, resolved during
    /// polling from the authoritative v2 workflow rollup status (the same status CircleCI's
    /// own pipeline list shows). Keyed by environment, then project slug. Populated by
    /// `BuildPoller`, and saved so the badges show before the first poll after a launch.
    var deployedBranchBySlugByEnv: [DeployEnvironment: [String: String]] = [:] {
        didSet {
            guard deployedBranchBySlugByEnv != oldValue else { return }
            let saved = Dictionary(uniqueKeysWithValues: deployedBranchBySlugByEnv.map { ($0.key.rawValue, $0.value) })
            UserDefaults.standard.set(saved, forKey: Self.deployedBranchesKey)
        }
    }

    private static let deployedBranchesKey = "deployedBranches"

    func restoreDeployedBranches() {
        let saved = UserDefaults.standard.dictionary(forKey: Self.deployedBranchesKey) as? [String: [String: String]] ?? [:]
        for env in DeployEnvironment.allCases {
            deployedBranchBySlugByEnv[env] = saved[env.rawValue]
        }
    }

    /// The branch with an in-flight deploy to each environment per project (its deploy
    /// workflow is still running, not held or terminal). Keyed by environment, then
    /// project slug. Replaced every poll so a finished or failed deploy clears immediately -
    /// on failure the row falls back to whatever `deployedBranchBySlugByEnv` still holds.
    var deployingBranchBySlugByEnv: [DeployEnvironment: [String: String]] = [:]

    /// v2 workflow rollup status keyed by workflow id, for the workflows backing the rows
    /// currently on screen. Populated by `BuildPoller`. Rows trust this over the v1.1 build
    /// status because v1.1 lags v2 (and CircleCI's own UI): a finished workflow can keep
    /// reporting a running job for a short window, which otherwise leaves the row spinning.
    var workflowStatusByWorkflowId: [String: String] = [:]

    /// The branch currently live on `env` for a project: the branch of the most recent deploy
    /// to that environment whose whole workflow succeeded. v1.1 alone can't tell a still-pending
    /// deploy from a finished one (it omits `not_run` jobs), so the completed-success check
    /// runs against the v2 workflow status in `BuildPoller` and the result is cached here.
    func deployedBranch(forSlug slug: String, env: DeployEnvironment) -> String? {
        deployedBranchBySlugByEnv[env]?[slug]
    }

    /// The branch live on each environment for a project, for the environments that have one.
    func deployedBranchesByEnv(forSlug slug: String) -> [DeployEnvironment: String] {
        var result: [DeployEnvironment: String] = [:]
        for env in DeployEnvironment.allCases {
            if let branch = deployedBranchBySlugByEnv[env]?[slug] {
                result[env] = branch
            }
        }
        return result
    }

    /// The branch mid-deploy to `env` for a project, if any.
    func deployingBranch(forSlug slug: String, env: DeployEnvironment) -> String? {
        deployingBranchBySlugByEnv[env]?[slug]
    }

    /// The branch mid-deploy to each environment for a project, for the environments that have one.
    func deployingBranchesByEnv(forSlug slug: String) -> [DeployEnvironment: String] {
        var result: [DeployEnvironment: String] = [:]
        for env in DeployEnvironment.allCases {
            if let branch = deployingBranchBySlugByEnv[env]?[slug] {
                result[env] = branch
            }
        }
        return result
    }

    // MARK: - Actions

    func initialize() async {
        workflowApprovalSupport.removeAll()
        restoreArmedAutoApprovals()
        restoreDeployedBranches()
        await NotificationManager.shared.requestAuthorization()
        NotificationManager.shared.setupNotificationCategories()

        Task { await checkForUpdates() }
        
        // Load Vercel token if available
        if KeychainService.shared.hasVercelToken() {
            await VercelAPI.shared.loadTokenFromKeychain()
            await restoreVercelSession()
        }
        
        // Check for existing CircleCI token
        if KeychainService.shared.hasToken() {
            await CircleCIAPI.shared.loadTokenFromKeychain()
            await validateAndLoadData()
        } else if KeychainService.shared.hasVercelToken() {
            // Vercel only - go to main
            currentScreen = .main
            startVercelPolling()
        } else {
            currentScreen = .onboarding
        }
    }
    
    func validateToken(_ token: String) async -> Bool {
        isLoading = true
        error = nil
        
        do {
            await CircleCIAPI.shared.setToken(token)
            currentUser = try await CircleCIAPI.shared.validateToken()
            try KeychainService.shared.saveToken(token)
            isLoading = false
            return true
        } catch {
            reportError(error)
            await CircleCIAPI.shared.clearToken()
            isLoading = false
            return false
        }
    }
    
    func loadProjects() async {
        isLoading = true
        error = nil
        
        do {
            projects = try await CircleCIAPI.shared.getProjects()
            isLoading = false
        } catch {
            reportError(error)
            isLoading = false
        }
    }
    
    func addToWatchlist(_ project: Project, followMode: FollowMode = .all) {
        let watchedProject = WatchedProject(from: project, followMode: followMode)
        if !preferences.watchedProjects.contains(where: { $0.id == watchedProject.id }) {
            preferences.watchedProjects.append(watchedProject)
            preferences.save()
        }
    }
    
    func removeFromWatchlist(_ project: WatchedProject) {
        preferences.watchedProjects.removeAll { $0.id == project.id }
        savePreferences()
    }

    func updateWatchedProject(_ project: WatchedProject) {
        if let index = preferences.watchedProjects.firstIndex(where: { $0.id == project.id }) {
            preferences.watchedProjects[index] = project
            savePreferences()
        }
    }
    
    func startPolling() {
        regroupCards()
        poller.startPolling(interval: TimeInterval(preferences.pollingIntervalSeconds))
        autoApprovalPoller.startPolling()
    }
    
    func stopPolling() {
        poller.stopPolling()
        autoApprovalPoller.stopPolling()
    }
    
    func startVercelPolling() {
        vercelPoller.startPolling(interval: TimeInterval(preferences.pollingIntervalSeconds))
    }
    
    func stopVercelPolling() {
        vercelPoller.stopPolling()
    }
    
    func startAllPolling() {
        if hasCircleCIToken && !preferences.watchedProjects.isEmpty {
            startPolling()
        }
        if hasVercelToken && !preferences.watchedVercelProjects.isEmpty {
            startVercelPolling()
        }
    }
    
    func stopAllPolling() {
        stopPolling()
        stopVercelPolling()
    }
    
    func refreshNow() {
        // Popover open is the reliable interaction point for an .accessory app,
        // so recover notification-permission state here too.
        Task {
            await NotificationManager.shared.checkAuthorizationStatus()
        }
        if hasCircleCIToken {
            poller.poll()
            autoApprovalPoller.poll()
        }
        if hasVercelToken {
            vercelPoller.poll()
        }
        Task { await checkForUpdates() }
    }

    func checkForUpdates() async {
        availableUpdate = await UpdateChecker.shared.checkForUpdate()
    }

    // MARK: - Celebrations

    /// Normalized key identifying a deployed branch. Case-insensitive so it
    /// matches regardless of how the branch/slug is cased in the builds API.
    nonisolated static func deployKey(projectSlug: String, branch: String) -> String {
        "\(projectSlug.lowercased())#\(branch.lowercased())"
    }

    /// Fire confetti + success sound unconditionally. Callers decide whether the
    /// branch/pref combination warrants a celebration and pass the kind so the
    /// banner reads correctly (production vs devnet).
    func celebrate(projectLabel: String, secondaryLabel: String? = nil, kind: CelebrationKind) {
        AudioPlayer.shared.play(CelebrationSound(rawValue: preferences.successSound) ?? .defaultSuccess)
        ConfettiPresenter.shared.present(projectLabel: projectLabel, secondaryLabel: secondaryLabel, kind: kind)
    }

    func celebrateProdSuccess(projectLabel: String) {
        guard preferences.celebrateProdSuccess else { return }
        celebrate(projectLabel: projectLabel, kind: .production)
    }

    func playFailureSound() {
        guard preferences.playFailureSound else { return }
        AudioPlayer.shared.play(CelebrationSound(rawValue: preferences.failureSound) ?? .defaultFailure)
    }
    
    func retryBuild(_ build: Build) async {
        guard let username = build.username, let reponame = build.reponame else { return }
        
        do {
            _ = try await CircleCIAPI.shared.retryBuild(
                vcsType: build.vcsType,
                orgName: username,
                repoName: reponame,
                buildNum: build.buildNum
            )
            // Refresh after retry
            poller.poll()
        } catch {
            reportError(error)
        }
    }
    
    func cancelBuild(_ build: Build) async {
        guard let workflowId = build.workflows?.workflowId else { return }
        await cancel(workflowId: workflowId)
    }

    func isCanceled(_ build: Build) -> Bool {
        build.workflows?.workflowId.map(canceledWorkflowIds.contains) ?? false
    }

    /// Overridable in tests.
    var sendCancel: (String) async throws -> Void = { try await CircleCIAPI.shared.cancelWorkflow(workflowId: $0) }
    var cancelConfirmationTimeout: TimeInterval = 60

    /// Shows the workflow as canceled at once, and takes that back if CircleCI refuses the
    /// cancel or does not confirm it in time.
    private func cancel(workflowId: String) async {
        canceledWorkflowIds.insert(workflowId)
        pendingApprovals.removeAll { $0.workflowId == workflowId }
        cancelAutoApprove(forWorkflowId: workflowId)
        refreshDeploySpinner()
        do {
            try await sendCancel(workflowId)
        } catch {
            canceledWorkflowIds.remove(workflowId)
            reportError(error)
            poller.poll()
            return
        }
        schedulePostTriggerRefresh()
        Task { [weak self, cancelConfirmationTimeout] in
            try? await Task.sleep(for: .seconds(cancelConfirmationTimeout))
            guard let self, self.workflowStatusByWorkflowId[workflowId] != "canceled" else { return }
            self.canceledWorkflowIds.remove(workflowId)
            self.refreshDeploySpinner()
        }
    }

    /// A workflow can finish before the cancel reaches it, and then its real result shows.
    func dropCancellations(endedOtherwise workflowIds: Set<String>) {
        guard !canceledWorkflowIds.isDisjoint(with: workflowIds) else { return }
        canceledWorkflowIds.subtract(workflowIds)
    }
    
    func triggerDeployment(project: WatchedProject, branch: String, env: String) async throws -> TriggeredPipeline {
        let params = env.isEmpty ? nil : ["env": env]
        let pipeline = try await CircleCIAPI.shared.triggerPipeline(
            vcsType: project.vcsType,
            orgName: project.orgName,
            repoName: project.repoName,
            branch: branch,
            parameters: params
        )
        markBranchDeployed(projectSlug: project.slug, branch: branch)
        schedulePostTriggerRefresh()
        return pipeline
    }

    /// Arm the deployed-branch marker so the next successful pipeline on this
    /// branch celebrates. Re-arming would otherwise let an already-completed
    /// workflow from a prior deploy fire confetti on the next poll, so baseline
    /// every workflow currently known for the branch as handled: only the
    /// freshly triggered pipeline can celebrate.
    func markBranchDeployed(projectSlug: String, branch: String) {
        deployedBranchKeys.insert(Self.deployKey(projectSlug: projectSlug, branch: branch))
        let branchKey = branch.lowercased()
        let existingWorkflowIds = (buildsByProject[projectSlug] ?? [])
            .filter { $0.branch?.lowercased() == branchKey }
            .compactMap { $0.workflows?.workflowId }
        celebratedSuccessWorkflows.formUnion(existingWorkflowIds)
    }

    /// Delays (seconds) for the follow-up polls after a trigger. Overridable in tests.
    var postTriggerRefreshDelays: [TimeInterval] = [2, 4, 6]

    /// A freshly triggered pipeline takes a few seconds to appear in the v1.1
    /// builds API, so poll immediately and then a couple more times to catch it
    /// without waiting for the next full polling interval.
    func schedulePostTriggerRefresh() {
        poller.poll()
        Task { @MainActor [weak self] in
            guard let delays = self?.postTriggerRefreshDelays else { return }
            for delaySeconds in delays {
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                guard let self else { return }
                await self.poller.checkNow()
            }
        }
    }

    /// Drops the row up front, because the next poll still reports the gate as `on_hold` for a
    /// few seconds.
    func approveJob(_ approval: PendingApproval) async {
        pendingApprovals.removeAll { $0.id == approval.id }
        do {
            try await CircleCIAPI.shared.approveJob(
                workflowId: approval.workflowId,
                approvalRequestId: approval.jobId
            )
        } catch {
            reportError(error)
        }
        poller.poll()
    }

    func rejectApproval(_ approval: PendingApproval) async {
        await cancel(workflowId: approval.workflowId)
    }

    func recordWorkflowApprovalSupport(workflowId: String, jobs: [WorkflowJob]) {
        workflowApprovalSupport[workflowId] = jobs.contains(where: \.canStillRequireApproval)
    }

    func mergeWorkflowApprovalSupport(_ supportByWorkflowId: [String: Bool]) {
        workflowApprovalSupport.merge(supportByWorkflowId) { _, new in new }
    }

    private static let armedAutoApprovalsKey = "armedAutoApprovals"

    func restoreArmedAutoApprovals() {
        guard let data = UserDefaults.standard.data(forKey: Self.armedAutoApprovalsKey) else { return }
        armedAutoApprovals = (try? JSONDecoder().decode([String: ArmedAutoApproval].self, from: data)) ?? [:]
    }

    func canAutoApprove(_ build: Build) -> Bool {
        guard let workflowId = build.workflows?.workflowId else { return false }
        return workflowApprovalSupport[workflowId] == true && !isCanceled(build)
    }

    func armAutoApprove(for build: Build) {
        guard canAutoApprove(build),
              let armedApproval = ArmedAutoApproval(build: build) else {
            return
        }
        armedAutoApprovals[armedApproval.workflowId] = armedApproval
        autoApprovalPoller.poll()
    }

    func cancelAutoApprove(forWorkflowId workflowId: String) {
        armedAutoApprovals.removeValue(forKey: workflowId)
    }
    
    func signOut() {
        stopPolling()
        KeychainService.shared.deleteToken()
        Task {
            await CircleCIAPI.shared.clearToken()
        }
        currentUser = nil
        projects = []
        buildsByProject = [:]
        pendingApprovals = []
        workflowApprovalSupport = [:]
        armedAutoApprovals = [:]
        deployedBranchBySlugByEnv = [:]
        preferences.watchedProjects = []
        preferences.save()
        regroupCards()
        currentScreen = .onboarding
    }
    
    func changeToken() {
        // Preserve watchlist but clear token and go to onboarding
        stopPolling()
        KeychainService.shared.deleteToken()
        Task {
            await CircleCIAPI.shared.clearToken()
        }
        currentUser = nil
        projects = []
        buildsByProject = [:]
        pendingApprovals = []
        workflowApprovalSupport = [:]
        armedAutoApprovals = [:]
        // Note: watchedProjects is preserved
        regroupCards()
        currentScreen = .onboarding
    }
    
    func savePreferences() {
        preferences.save()
        // Restart polling with new interval
        if poller.isPolling || vercelPoller.isPolling {
            startAllPolling()
        }
        // React immediately when the deploy-loader toggle changes.
        refreshDeploySpinner()
        regroupCards()
    }
    
    // MARK: - Vercel Actions
    
    func validateVercelToken(_ token: String) async -> Bool {
        isLoading = true
        error = nil
        
        do {
            await VercelAPI.shared.setToken(token)
            let response = try await VercelAPI.shared.validateToken()
            vercelUser = response.user
            try KeychainService.shared.saveVercelToken(token)
            isLoading = false
            return true
        } catch {
            reportError(error)
            await VercelAPI.shared.clearToken()
            isLoading = false
            return false
        }
    }
    
    func loadVercelTeams() async {
        isLoading = true
        error = nil
        
        do {
            vercelTeams = try await VercelAPI.shared.getTeams()
            isLoading = false
        } catch {
            reportError(error)
            isLoading = false
        }
    }
    
    func loadVercelProjects(teamId: String?) async {
        isLoading = true
        error = nil
        
        do {
            vercelProjects = try await VercelAPI.shared.getProjects(teamId: teamId)
            isLoading = false
        } catch {
            reportError(error)
            isLoading = false
        }
    }
    
    func addVercelToWatchlist(_ project: VercelProject, teamId: String?, followMode: FollowMode = .all) {
        let watchedProject = WatchedVercelProject(
            from: project,
            teamId: teamId,
            followMode: followMode
        )
        if let index = preferences.watchedVercelProjects.firstIndex(where: { $0.id == watchedProject.id }) {
            preferences.watchedVercelProjects[index] = watchedProject
            preferences.save()
        } else {
            preferences.watchedVercelProjects.append(watchedProject)
            preferences.save()
        }
    }
    
    func removeVercelFromWatchlist(_ project: WatchedVercelProject) {
        preferences.watchedVercelProjects.removeAll { $0.id == project.id }
        preferences.save()
    }
    
    func updateWatchedVercelProject(_ project: WatchedVercelProject) {
        if let index = preferences.watchedVercelProjects.firstIndex(where: { $0.id == project.id }) {
            preferences.watchedVercelProjects[index] = project
            preferences.save()
            regroupCards()
        }
    }
    
    /// Projects watched before the repository link was stored share no card with their CircleCI
    /// builds, so read the link off the projects endpoint once on launch. One request per team,
    /// and a project Vercel reports no link for keeps its nil slug until Settings sets one.
    func resolveMissingVercelRepoSlugs() async {
        let teamIds = preferences.watchedVercelProjects
            .filter { $0.repoSlug == nil }
            .map(\.teamId)
        guard !teamIds.isEmpty else { return }

        var slugByProjectId: [String: String] = [:]
        for teamId in Set(teamIds) {
            let projects = (try? await VercelAPI.shared.getProjects(teamId: teamId)) ?? []
            for project in projects {
                slugByProjectId[project.id] = project.repoSlug
            }
        }

        var didChange = false
        for index in preferences.watchedVercelProjects.indices
        where preferences.watchedVercelProjects[index].repoSlug == nil {
            guard let slug = slugByProjectId[preferences.watchedVercelProjects[index].id] else { continue }
            preferences.watchedVercelProjects[index].repoSlug = slug
            didChange = true
        }
        if didChange {
            preferences.save()
            regroupCards()
        }
    }

    func disconnectVercel() {
        stopVercelPolling()
        KeychainService.shared.deleteVercelToken()
        Task {
            await VercelAPI.shared.clearToken()
        }
        vercelUser = nil
        vercelTeams = []
        vercelProjects = []
        deploymentsByProject = [:]
        preferences.watchedVercelProjects = []
        preferences.selectedVercelTeamId = nil
        preferences.save()
    }
    
    // MARK: - Private

    private func restoreVercelSession() async {
        do {
            let response = try await VercelAPI.shared.validateToken()
            vercelUser = response.user
            await resolveMissingVercelRepoSlugs()
        } catch {
            // Keep the saved token for now; account details can be refreshed later.
            vercelUser = nil
        }
    }
    
    /// True for benign task / URL cancellations - e.g. the menu bar popover
    /// closing while a request is in flight. These are not real failures.
    private func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    /// Set the user-facing error, ignoring benign cancellations so a superseded
    /// or interrupted request never flashes a "cancelled" banner.
    func reportError(_ error: Error) {
        guard !isCancellation(error) else { return }
        self.error = error.localizedDescription
    }

    private func validateAndLoadData() async {
        isLoading = true
        error = nil
        
        do {
            currentUser = try await CircleCIAPI.shared.validateToken()
            
            if preferences.watchedProjects.isEmpty && preferences.watchedVercelProjects.isEmpty {
                // First time - show project selection
                await loadProjects()
                currentScreen = .projectSelection
            } else {
                // Has projects - go to main
                currentScreen = .main
                startAllPolling()
            }
        } catch {
            // Only wipe credentials when the token is actually invalid. Onboarding
            // explains the reauth, so no banner here.
            if let circleError = error as? CircleCIError, case .unauthorized = circleError {
                KeychainService.shared.deleteToken()
                await CircleCIAPI.shared.clearToken()
                currentScreen = .onboarding
                isLoading = false
                return
            }

            // Transient error (offline, RBAC/403, rate limits, a cancelled request).
            // If projects are already set up, recover silently and let the poller keep
            // retrying every interval - no banner. Only first-run setup, which has no
            // data to fall back on, surfaces the error so the user knows to retry.
            if preferences.watchedProjects.isEmpty && preferences.watchedVercelProjects.isEmpty {
                reportError(error)
                currentScreen = .onboarding
            } else {
                currentScreen = .main
                startAllPolling()
            }
        }

        isLoading = false
    }
    
    func retryStartup() {
        Task {
            await validateAndLoadData()
        }
    }
}

// MARK: - Overall Status

enum OverallStatus {
    case passing
    case failing
    case running
    case pendingApproval
    case unknown

    var title: String {
        switch self {
        case .passing: return "All clear"
        case .failing: return "Needs attention"
        case .running: return "Actively building"
        case .pendingApproval: return "Approval waiting"
        case .unknown: return "Waiting for updates"
        }
    }
    
    var iconName: String {
        switch self {
        case .passing: return "checkmark.circle.fill"
        case .failing: return "xmark.circle.fill"
        case .running: return "arrow.triangle.2.circlepath"
        case .pendingApproval: return "pause.circle.fill"
        case .unknown: return "circle"
        }
    }
    
    var color: Color {
        switch self {
        case .passing: return .green
        case .failing: return .red
        case .running: return .yellow
        case .pendingApproval: return .orange
        case .unknown: return .gray
        }
    }
    
    var menuBarIcon: String {
        switch self {
        case .passing: return "checkmark.circle.fill"
        case .failing: return "exclamationmark.circle.fill"
        case .running: return "arrow.triangle.2.circlepath.circle.fill"
        case .pendingApproval: return "pause.circle.fill"
        case .unknown: return "circle.dashed"
        }
    }
}
