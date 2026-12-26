import SwiftUI
import UIKit
import UniformTypeIdentifiers
import CryptoKit

// MARK: - UTType policy (unchanged)
private enum PatchPackagePickerPolicy {
    static let packageType = UTType(filenameExtension: "3105") ?? .data
    static let allowedContentTypes: [UTType] = [packageType, .data]
    static let copiesSelectedDocument = true
}

// MARK: - Main Patch Projects View

struct PatchProjectsView: View {
    @StateObject private var store = PatchProjectStore()
    @ObservedObject private var appearance = AppearanceSettings.shared
    @StateObject private var patchState = PatchToggleStore()

    /// Nhóm các patch theo game/ứng dụng từ các gói có sẵn trong IPA và thư viện cục bộ
    private var groups: [PatchAppGroup] {
        PatchAppGrouping.makeGroups(from: store.items)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                GlobalBackground()

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 18) {
                        LazyVGrid(
                            columns: [
                                GridItem(.flexible(minimum: 0), spacing: 8),
                                GridItem(.flexible(minimum: 0), spacing: 8)
                            ],
                            alignment: .center,
                            spacing: 8
                        ) {
                            ForEach(groups) { group in
                                NavigationLink(value: group) {
                                    PatchAppCard(group: group, appearance: appearance)
                                }
                                .buttonStyle(.plain).techButtonChrome()
                            }
                        }

                        if groups.isEmpty {
                            emptyState
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    .padding(.bottom, 96)
                }

            }
            .navigationTitle("Chức năng")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: PatchAppGroup.self) { group in
                PatchAppDetailView(
                    group: group,
                    appearance: appearance,
                    patchState: patchState,
                    store: store
                )
            }
            .refreshable {
                store.reload()
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(appearance.resolvedAppButtonColor)
            Text("Chưa có chức năng")
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
            Text("Các nhóm FFTH, FFVN, FFM, CAPCUT, PUBG và LIÊN QUÂN đã được chuẩn bị sẵn.")
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 80)
    }
}

// MARK: - Patch toggle state

@MainActor
final class PatchToggleStore: ObservableObject {
    @Published private(set) var enabledIDs: Set<UUID>
    @Published private(set) var busyIDs: Set<UUID> = []
    @Published private(set) var remainingSeconds: [UUID: Int] = [:]
    @Published var errorMessage: String?

    private let storageKey = "PatchProjects.enabledPatchIDs.v2"
    private let deadlinesStorageKey = "PatchProjects.autoDisableDeadlines.v1"
    private var autoDisableTasks: [UUID: Task<Void, Never>] = [:]
    private var autoDisableDeadlines: [UUID: Date] = [:]
    private var autoDisableSettingsObserver: NSObjectProtocol?

    init() {
        let values = UserDefaults.standard.stringArray(forKey: storageKey) ?? []
        enabledIDs = Set(values.compactMap(UUID.init(uuidString:)))
        autoDisableDeadlines = Self.loadDeadlines()

        autoDisableSettingsObserver = NotificationCenter.default.addObserver(
            forName: .fluxCoreAutoDisableSettingsChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // A settings change starts a fresh configured interval for
                // already-enabled patches instead of retaining the old deadline.
                self.autoDisableDeadlines.removeAll()
                self.persistDeadlines()
                self.refreshAutoDisableSchedules()
            }
        }
    }

    func isEnabled(_ item: PatchLibraryItem) -> Bool {
        enabledIDs.contains(item.id)
    }

    func isBusy(_ item: PatchLibraryItem) -> Bool {
        busyIDs.contains(item.id)
    }

    /// The transaction journal is the source of truth for the actual filesystem
    /// state. UserDefaults is only a persistence hint for the UI.
    func reconcile(_ items: [PatchLibraryItem]) {
        currentItems = items
        Task.detached(priority: .utility) { [weak self, items] in
            guard let self else { return }
            var calculated: [UUID: Bool] = [:]
            for item in items {
                calculated[item.id] = (DevicePatchService.latestAppliedReceipt(projectID: item.id) != nil)
            }
            let receipts = calculated
            await MainActor.run { [weak self] in
                guard let self else { return }
                var actual = self.enabledIDs
                for (id, isApplied) in receipts {
                    if isApplied {
                        actual.insert(id)
                    } else {
                        actual.remove(id)
                    }
                }
                if actual != self.enabledIDs {
                    self.enabledIDs = actual
                    self.persist()
                }
                self.refreshAutoDisableSchedules()
            }
        }
    }

    /// Changes the real patch state, not merely the visual toggle. ON creates a
    /// transaction and writes the replacement files. OFF restores the verified
    /// originals from that transaction. The UI state is committed only after the
    /// filesystem operation succeeds.
    func setEnabled(_ enabled: Bool, for item: PatchLibraryItem) {
        guard !busyIDs.contains(item.id) else { return }

        // Manual OFF always cancels a pending automatic restore for this patch.
        if !enabled {
            autoDisableTasks[item.id]?.cancel()
            autoDisableTasks[item.id] = nil
            autoDisableDeadlines[item.id] = nil
            remainingSeconds[item.id] = nil
            persistDeadlines()
        }
        guard let baseProject = item.project else {
            errorMessage = "Patch này đang bị khóa. Hãy mở khóa package trước khi bật."
            return
        }

        let projectID = item.id
        let itemSnapshot = item
        let baseProjectSnapshot = baseProject

        busyIDs.insert(projectID)
        errorMessage = nil

        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                if enabled {
                    let project: PatchProject
                    if itemSnapshot.summary.schemaVersion >= 2 {
                        project = try PatchProjectLibrary.synchronizeWorkspace(item: itemSnapshot)
                    } else {
                        project = baseProjectSnapshot
                    }

                    // Smart replacement: terminate only active patches that
                    // conflict with the incoming target set, then apply the new
                    // transaction. Unrelated active patches remain untouched.
                    let deactivatedIDs = try DevicePatchService.deactivateConflictingPatches(
                        project: project,
                        excludingProjectID: projectID
                    )
                    if !deactivatedIDs.isEmpty {
                        await self?.markAutoDeactivated(deactivatedIDs)
                    }

                    // Replace an older transaction belonging to this same project
                    // with a fresh backup of the current originals.
                    if let previousReceipt = DevicePatchService.latestReceipt(projectID: projectID) {
                        try DevicePatchService.restore(receipt: previousReceipt)
                    }

                    _ = try DevicePatchService.apply(project: project)
                } else {
                    guard let receipt = DevicePatchService.latestReceipt(projectID: projectID) else {
                        await self?.finishToggle(projectID: projectID, enabled: false)
                        return
                    }
                    try DevicePatchService.restore(receipt: receipt)
                }

                await self?.finishToggle(projectID: projectID, enabled: enabled)
            } catch let error as PatchPackageError {
                await self?.failToggle(
                    projectID: projectID,
                    message: error.errorDescription ?? "Không thể thay đổi trạng thái patch."
                )
            } catch {
                await self?.failToggle(
                    projectID: projectID,
                    message: error.localizedDescription
                )
            }
        }
    }

    private func markAutoDeactivated(_ projectIDs: Set<UUID>) {
        for id in projectIDs {
            enabledIDs.remove(id)
            autoDisableTasks[id]?.cancel()
            autoDisableTasks[id] = nil
            autoDisableDeadlines[id] = nil
            remainingSeconds[id] = nil
        }
        persistDeadlines()
        persist()

        if !projectIDs.isEmpty {
            FluxStatusNotificationCenter.shared.post(
                title: "Patch replaced",
                detail: "Conflicting patch automatically deactivated",
                isOn: false
            )
        }
    }

    func toggle(_ item: PatchLibraryItem) {
        setEnabled(!isEnabled(item), for: item)
    }

    func clearError() {
        errorMessage = nil
    }

    private func finishToggle(projectID: UUID, enabled: Bool) {
        if enabled {
            enabledIDs.insert(projectID)
            autoDisableDeadlines[projectID] = nil
        } else {
            enabledIDs.remove(projectID)
            autoDisableTasks[projectID]?.cancel()
            autoDisableTasks[projectID] = nil
            autoDisableDeadlines[projectID] = nil
            remainingSeconds[projectID] = nil
            persistDeadlines()
        }
        persist()
        busyIDs.remove(projectID)

        if enabled {
            scheduleAutoDisableIfNeeded(for: projectID)
        }

        FluxStatusNotificationCenter.shared.post(
            title: "Patch \(enabled ? "enabled" : "disabled")",
            detail: "Patch state updated successfully",
            isOn: enabled
        )
    }

    /// Schedules exactly one restore operation per enabled patch and maintains a
    /// live UI countdown. The persisted deadline survives relaunches.
    private func scheduleAutoDisableIfNeeded(for projectID: UUID) {
        autoDisableTasks[projectID]?.cancel()
        autoDisableTasks[projectID] = nil
        remainingSeconds[projectID] = nil

        let settings = AppearanceSettings.shared
        guard settings.autoDisablePatches else {
            autoDisableDeadlines[projectID] = nil
            persistDeadlines()
            return
        }

        let now = Date()
        let deadline = autoDisableDeadlines[projectID] ?? now.addingTimeInterval(
            min(max(settings.autoDisablePatchSeconds, 1), 20)
        )
        autoDisableDeadlines[projectID] = deadline
        persistDeadlines()

        autoDisableTasks[projectID] = Task { @MainActor [weak self] in
            guard let self else { return }

            while !Task.isCancelled {
                let remaining = Int(ceil(deadline.timeIntervalSinceNow))
                if remaining <= 0 {
                    self.remainingSeconds[projectID] = 0
                    self.autoDisableTasks[projectID] = nil
                    self.autoDisableDeadlines[projectID] = nil
                    self.persistDeadlines()

                    guard settings.autoDisablePatches,
                          let item = self.itemForAutoDisable(projectID),
                          self.isEnabled(item),
                          !self.isBusy(item) else {
                        self.remainingSeconds[projectID] = nil
                        return
                    }

                    self.setEnabled(false, for: item)
                    return
                }

                if self.remainingSeconds[projectID] != remaining {
                    self.remainingSeconds[projectID] = remaining
                }
                do {
                    try await Task.sleep(nanoseconds: 500_000_000)
                } catch {
                    return
                }
            }
        }
    }

    private func itemForAutoDisable(_ projectID: UUID) -> PatchLibraryItem? {
        // The patch list is not retained by the store, so the current UI supplies
        // the concrete item through the helper below when scheduling is refreshed.
        currentItems.first { $0.id == projectID }
    }

    private var currentItems: [PatchLibraryItem] = []

    func updateAutoDisableItems(_ items: [PatchLibraryItem]) {
        currentItems = items
        refreshAutoDisableSchedules()
    }

    private func refreshAutoDisableSchedules() {
        autoDisableTasks.values.forEach { $0.cancel() }
        autoDisableTasks.removeAll()

        guard AppearanceSettings.shared.autoDisablePatches else {
            remainingSeconds.removeAll()
            autoDisableDeadlines.removeAll()
            persistDeadlines()
            return
        }

        for projectID in enabledIDs {
            scheduleAutoDisableIfNeeded(for: projectID)
        }
    }

    private func failToggle(projectID: UUID, message: String) {
        busyIDs.remove(projectID)
        errorMessage = message
    }

    deinit {
        autoDisableTasks.values.forEach { $0.cancel() }
        if let observer = autoDisableSettingsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func persistDeadlines() {
        let encoded = autoDisableDeadlines.reduce(into: [String: Double]()) { result, pair in
            result[pair.key.uuidString] = pair.value.timeIntervalSince1970
        }
        UserDefaults.standard.set(encoded, forKey: deadlinesStorageKey)
    }

    private static func loadDeadlines() -> [UUID: Date] {
        guard let raw = UserDefaults.standard.dictionary(forKey: "PatchProjects.autoDisableDeadlines.v1") as? [String: Double] else {
            return [:]
        }
        return raw.reduce(into: [UUID: Date]()) { result, pair in
            if let id = UUID(uuidString: pair.key) {
                result[id] = Date(timeIntervalSince1970: pair.value)
            }
        }
    }

    private func persist() {
        UserDefaults.standard.set(
            enabledIDs.map(\.uuidString).sorted(),
            forKey: storageKey
        )
    }
}

// MARK: - Patch function info

private enum PatchInfoTopic: Identifiable {
    case function(PatchType)
    case patch(PatchType)

    var id: String {
        switch self {
        case .function(let type): return "function-\(type.rawValue)"
        case .patch(let type): return "patch-\(type.rawValue)"
        }
    }

    var type: PatchType {
        switch self {
        case .function(let type), .patch(let type): return type
        }
    }

    var titleKey: String {
        switch self {
        case .function: return "patch.info.function.title"
        case .patch: return "patch.info.patch.title"
        }
    }

    var descriptionKey: String {
        switch self {
        case .function(let type):
            switch type {
            case .aim: return "patch.info.aim.description"
            case .visual: return "patch.info.holo.description"
            case .mod: return "patch.info.mod.description"
            case .utility: return "patch.info.utility.description"
            case .other: return "patch.info.other.description"
            }
        case .patch(let type):
            switch type {
            case .aim: return "patch.info.aim.toggle"
            case .visual: return "patch.info.holo.toggle"
            case .mod: return "patch.info.mod.toggle"
            case .utility: return "patch.info.utility.toggle"
            case .other: return "patch.info.other.toggle"
            }
        }
    }
}

private struct PatchFunctionInfoSheet: View {
    let topic: PatchInfoTopic
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appLanguage) private var language
    @ObservedObject private var appearance = AppearanceSettings.shared

    var body: some View {
        ZStack {
            Color.black.opacity(0.94).ignoresSafeArea()

            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(appearance.resolvedAppButtonColor)
                    Text(language.text(topic.titleKey, topic.type.rawValue.uppercased()))
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Spacer()
                    Button(language.text("common.close")) { dismiss() }
                        .buttonStyle(.bordered)
                        .tint(appearance.resolvedAppButtonColor)
                }

                Text(language.text(topic.descriptionKey))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.72))
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    Image(systemName: "hand.tap.fill")
                        .foregroundStyle(appearance.resolvedAppButtonColor)
                    Text(language.text("patch.info.badge_note"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                }
                .padding(12)
                .background(
                    Color.white.opacity(0.05),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.clear, lineWidth: 0)
                }

                Spacer()
            }
            .padding(20)
        }
    }
}

// MARK: - App grouping

struct PatchEntry: Identifiable, Hashable {
    let id: String
    let title: String
    let patchType: PatchType
    let installedItem: PatchLibraryItem

    static func installed(item: PatchLibraryItem) -> PatchEntry {
        PatchEntry(
            id: item.id.uuidString,
            title: PatchAppGrouping.patchDisplayTitle(for: item),
            patchType: PatchAppGrouping.patchType(for: item),
            installedItem: item
        )
    }

    static func == (lhs: PatchEntry, rhs: PatchEntry) -> Bool {
        lhs.id == rhs.id && lhs.installedItem == rhs.installedItem
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

struct PatchAppGroup: Identifiable, Hashable {
    let id: String
    let name: String
    let bundleIdentifiers: [String]
    let entries: [PatchEntry]
    let kind: PatchAppKind

    var items: [PatchLibraryItem] {
        entries.map { $0.installedItem }
    }

    var packageNames: [String] {
        items.map { $0.packageURL.lastPathComponent }
    }

    /// Free Fire categories follow BundledPatchCatalog and name-based classification.
    func entries(for type: PatchType) -> [PatchEntry] {
        guard kind == .ffm || kind == .ffth || kind == .ffvn else { return [] }
        return entries.filter {
            $0.patchType == type
        }
    }

    func items(for type: PatchType) -> [PatchLibraryItem] {
        entries(for: type).map { $0.installedItem }
    }

    var primaryBundleID: String? { bundleIdentifiers.first }

    static func == (lhs: PatchAppGroup, rhs: PatchAppGroup) -> Bool {
        lhs.id == rhs.id && lhs.entries == rhs.entries
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

enum PatchAppKind: String, CaseIterable {
    case ffm
    case ffth
    case ffvn
    case capcut
    case pubg
    case lienQuan
    case locket
    case other

    var displayName: String {
        switch self {
        case .ffm: return "FREE FIRE MAX"
        case .ffth: return "FREE FIRE THƯỜNG"
        case .ffvn: return "FREE FIRE VN"
        case .capcut: return "CAPCUT"
        case .pubg: return "PUBG"
        case .lienQuan: return "LIÊN QUÂN"
        case .locket: return "LOCKET"
        case .other: return "Khác"
        }
    }

    var defaultBundleID: String? {
        switch self {
        case .ffm: return "com.dts.freefiremax"
        case .ffth: return "com.dts.freefireth"
        case .ffvn: return "com.garena.ffvn"
        case .capcut: return "com.lemon.lvoverseas"
        case .pubg: return "com.tencent.ig"
        case .lienQuan: return "com.garena.game.kgvn"
        case .locket: return "com.locket.Locket"
        case .other: return nil
        }
    }
}

@MainActor
enum PatchAppGrouping {
    private static let predefined: [(kind: PatchAppKind, name: String)] = [
        (.ffth, "FREE FIRE THƯỜNG"),
        (.ffvn, "FREE FIRE VN"),
        (.ffm, "FREE FIRE MAX"),
        (.capcut, "CAPCUT"),
        (.pubg, "PUBG"),
        (.lienQuan, "LIÊN QUÂN"),
        (.locket, "LOCKET")
    ]

    @MainActor private static var cachedItems: [PatchLibraryItem] = []
    @MainActor private static var cachedGroups: [PatchAppGroup] = []

    @MainActor
    static func makeGroups(
        from items: [PatchLibraryItem]
    ) -> [PatchAppGroup] {
        if !cachedGroups.isEmpty && cachedItems == items {
            return cachedGroups
        }
        var buckets: [String: [PatchEntry]] = [:]
        var kinds: [String: PatchAppKind] = [:]
        var names: [String: String] = [:]
        var bundles: [String: [String]] = [:]

        // Always create the requested top-level buttons, even before a patch exists.
        for (kind, name) in predefined {
            let key = key(for: kind)
            buckets[key] = []
            kinds[key] = kind
            names[key] = name
            if let bundleID = kind.defaultBundleID {
                bundles[key] = [bundleID]
            }
        }

        var resolvedEntries: [(kinds: [PatchAppKind], entry: PatchEntry)] = []
        for item in items {
            let raw = classificationName(for: item)
            let itemKinds = targetKinds(for: item, fallbackName: raw).filter { $0 != .other }
            let entry = PatchEntry.installed(item: item)
            resolvedEntries.append((itemKinds.isEmpty ? [.other] : itemKinds, entry))
        }

        // Add entries into buckets
        for (entryKinds, entry) in resolvedEntries {
            for kind in entryKinds {
                let groupKey = key(for: kind)
                if !(buckets[groupKey] ?? []).contains(where: { $0.id == entry.id }) {
                    buckets[groupKey, default: []].append(entry)
                }
                kinds[groupKey] = kind

                if names[groupKey] == nil {
                    names[groupKey] = kind.displayName
                }

                if let bundleID = kind.defaultBundleID {
                    if !(bundles[groupKey] ?? []).contains(bundleID) {
                        bundles[groupKey, default: []].append(bundleID)
                    }
                }

                for bundleID in entry.installedItem.project?.allBundleIdentifiers ?? [] where !bundleID.isEmpty {
                    if !(bundles[groupKey] ?? []).contains(bundleID) {
                        bundles[groupKey, default: []].append(bundleID)
                    }
                }
            }
        }

        let result: [PatchAppGroup] = buckets.compactMap { key, groupedEntries -> PatchAppGroup? in
            guard let kind = kinds[key], let name = names[key] else { return nil }
            let sortedEntries = groupedEntries.sorted {
                $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
            }

            return PatchAppGroup(
                id: key,
                name: name,
                bundleIdentifiers: bundles[key] ?? [],
                entries: sortedEntries,
                kind: kind
            )
        }
        .sorted { (lhs: PatchAppGroup, rhs: PatchAppGroup) -> Bool in
            let order: [PatchAppKind] = [.ffth, .ffvn, .ffm, .capcut, .pubg, .lienQuan, .locket, .other]
            let li = order.firstIndex(of: lhs.kind) ?? order.count
            let ri = order.firstIndex(of: rhs.kind) ?? order.count
            if li != ri { return li < ri }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        cachedItems = items
        cachedGroups = result
        return result
    }

    nonisolated static func classificationName(for item: PatchLibraryItem) -> String {
        let project = item.project?.name ?? ""
        let filename = item.packageURL.deletingPathExtension().lastPathComponent
        return project.isEmpty ? filename : "\(project) \(filename)"
    }

    nonisolated static func patchDisplayTitle(for item: PatchLibraryItem) -> String {
        if let projectName = item.project?.name.trimmingCharacters(in: .whitespacesAndNewlines),
           !projectName.isEmpty {
            return projectName
        }
        return item.packageURL.deletingPathExtension().lastPathComponent
    }

    nonisolated static func patchType(for item: PatchLibraryItem) -> PatchType {
        if let bundled = BundledPatchCatalog.metadata(for: item.summary.packageID) {
            return bundled.type
        }
        return PatchType.classify(classificationName(for: item))
    }

    private static func targetKinds(
        for item: PatchLibraryItem,
        fallbackName: String
    ) -> [PatchAppKind] {
        if let bundled = BundledPatchCatalog.metadata(for: item.summary.packageID) {
            switch bundled.game {
            case .ffth: return [.ffth]
            case .ffvn: return [.ffvn]
            case .ffm: return [.ffm]
            }
        }
        if let bundleIDs = item.project?.allBundleIdentifiers {
            let matched = bundleIDs.compactMap(kindForBundleID)
            if !matched.isEmpty {
                var seen = Set<PatchAppKind>()
                return matched.filter { seen.insert($0).inserted }
            }
        }
        let fallbackKind = classifyKind(fallbackName)
        if fallbackKind != .other {
            return [fallbackKind]
        }
        return [.ffth, .ffm]
    }

    private static func kindForBundleID(_ bundleID: String) -> PatchAppKind? {
        switch bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "com.dts.freefireth": return .ffth
        case "com.garena.ffvn": return .ffvn
        case "com.dts.freefiremax": return .ffm
        case "com.lemon.lvoverseas": return .capcut
        case "com.tencent.ig": return .pubg
        case "com.garena.game.kgvn": return .lienQuan
        case "com.locket.locket": return .locket
        default: return nil
        }
    }

    private static func classifyKind(_ raw: String) -> PatchAppKind {
        let compact = normalizedCompact(raw)

        // FF, FFVN, and FFM are intentionally checked separately and never merged.
        if containsToken(compact, token: "freefiremax") || containsToken(compact, token: "ffm") {
            return .ffm
        }
        if containsToken(compact, token: "ffvn") || containsToken(compact, token: "garenaffvn") {
            return .ffvn
        }
        if containsToken(compact, token: "ffth") || containsToken(compact, token: "freefire") {
            return .ffth
        }
        if compact.contains("capcut") { return .capcut }
        if compact.contains("pubg") { return .pubg }
        if compact.contains("lienquan") { return .lienQuan }
        if compact.contains("locket") { return .locket }
        return .other
    }

    private static func key(for kind: PatchAppKind) -> String {
        "system-\(kind.rawValue)"
    }

    private static func normalizedCompact(_ value: String) -> String {
        value
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: ".", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: "")
            .lowercased()
    }

    private static func containsToken(_ compact: String, token: String) -> Bool {
        compact.contains(token)
    }

    private static func displayName(for raw: String, item: PatchLibraryItem) -> String {
        switch classifyKind(raw) {
        case .ffm: return "FREE FIRE MAX"
        case .ffth: return "FREE FIRE THƯỜNG"
        case .ffvn: return "FREE FIRE VN"
        case .capcut: return "CAPCUT"
        case .pubg: return "PUBG"
        case .lienQuan: return "LIÊN QUÂN"
        case .locket: return "LOCKET"
        case .other:
            if let name = item.project?.name,
               !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return name
            }
            return item.packageURL.deletingPathExtension().lastPathComponent
        }
    }
}

// MARK: - App card

private struct PatchAppCard: View {
    private static let locketCoverPageURL = "https://ibb.co/8Lq2Dmd8"
    private static let locketCoverImageURL = "https://i.ibb.co/pBcZv1RX/IMG-8870.jpg"

    let group: PatchAppGroup
    @ObservedObject var appearance: AppearanceSettings
    @ObservedObject private var autoPatch = AutoPatchEngine.shared

    private var patchCount: Int { group.entries.count }

    @ViewBuilder
    private var appCardIcon: some View {
        if group.kind == .locket {
            if let localURL = DynamicAssetRouter.assetURL(for: "system-locket") {
                AsyncImage(url: localURL) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        Image(systemName: "heart.fill")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
            } else if let url = URL(string: Self.locketCoverImageURL) {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        Image(systemName: "heart.fill")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
            } else {
                Image(systemName: "heart.fill")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.white)
            }
        } else {
            InstalledAppIconView(bundleID: group.primaryBundleID)
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            appCardIcon
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(Color.clear, lineWidth: 0)
                }
                .shadow(color: appearance.resolvedAppButtonColor.opacity(0.16), radius: 12, y: 5)
                .appLaunchIconGlow()

            Text(group.name)
                .font(.system(size: 12.5, weight: appearance.fontWeight.swiftUI, design: .rounded))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            Text(group.primaryBundleID ?? "Chưa có package")
                .font(.system(size: 8, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.48))
                .lineLimit(1)
                .minimumScaleFactor(0.65)

            if group.kind == .ffm || group.kind == .ffth || group.kind == .ffvn {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(PatchType.allCases.filter { !group.entries(for: $0).isEmpty }) { type in
                            typeBadge(type.shortLabel, count: group.entries(for: type).count)
                        }
                    }
                }
            }

            Group {
                if autoPatch.isRunning && patchCount == 0 {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(appearance.resolvedAppButtonColor)
                        .scaleEffect(0.72)
                        .frame(height: 12)
                        .accessibilityLabel("Đang cập nhật danh sách")
                } else if patchCount == 0 {
                    Text("Sẵn sàng tích hợp")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(appearance.resolvedAppButtonColor.opacity(0.82))
                } else {
                    Text("\(patchCount) patch")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(appearance.resolvedAppButtonColor.opacity(0.82))
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 154)
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(cardBackground)
        .overlay(cardBorder)
        .clipShape(RoundedRectangle(cornerRadius: appearance.appButtonStyle.cornerRadius(appearance.cardCornerRadius), style: .continuous))
        .shadow(color: appearance.resolvedAppButtonColor.opacity(0.08), radius: 12, y: 5)
        .opacity(appearance.globalOpacity)
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: appearance.appButtonStyle.cornerRadius(appearance.cardCornerRadius), style: .continuous)
            .fill(
                LinearGradient(
                    colors: [
                        appearance.resolvedAppButtonColor.opacity(0.08),
                        Color.black.opacity(appearance.cardFillOpacity)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: appearance.appButtonStyle.cornerRadius(appearance.cardCornerRadius), style: .continuous)
            .stroke(Color.clear, lineWidth: 0)
    }

    private func typeBadge(_ title: String, count: Int) -> some View {
        Text(count > 0 ? "\(title) \(count)" : title)
            .font(.system(size: 6.5, weight: .bold, design: .monospaced))
            .foregroundStyle(count > 0 ? appearance.resolvedAppButtonColor : .white.opacity(0.35))
            .padding(.horizontal, 5)
            .padding(.vertical, 4)
            .background(
                appearance.resolvedAppButtonColor.opacity(count > 0 ? 0.11 : 0.035),
                in: Capsule()
            )
        .accessibilityIdentifier(group.id == "system-locket" ? "patch.app.locket" : group.id)
    }
}

private struct InstalledAppIconView: View {
    let bundleID: String?
    @ObservedObject private var appearance = AppearanceSettings.shared

    private var suppliedIconURL: URL? {
        guard let bundleID else { return nil }

        switch bundleID {
        case "com.dts.freefireth", "com.garena.ffvn":
            return URL(string: "https://i.ibb.co/27CQSgHV/IMG-8638.png")
        case "com.dts.freefiremax":
            return URL(string: "https://i.ibb.co/jZMDVKPs/IMG-8637.png")
        case "com.lemon.lvoverseas":
            return URL(string: "https://i.ibb.co/Gv6DThXB/IMG-8639.jpg")
        case "com.tencent.ig":
            return URL(string: "https://i.ibb.co/5Xvm4Nc6/IMG-8640.jpg")
        case "com.garena.game.kgvn":
            return URL(string: "https://i.ibb.co/3mr8wR8m/IMG-8641.jpg")
        default:
            return nil
        }
    }

    @ViewBuilder
    private var fallbackIcon: some View {
        if let bundleID, let image = iconForBundleID(bundleID) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
        } else {
            ZStack {
                LinearGradient(
                    colors: [
                        appearance.resolvedAppButtonColor.opacity(0.28),
                        Color.black.opacity(0.50)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: "app.fill")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.88))
            }
        }
    }

    private var cachedIconURL: URL? {
        guard let bundleID else { return nil }
        switch bundleID {
        case "com.dts.freefireth", "com.garena.ffvn": return AssetPreloadService.cachedURL(key: "icon.ffth")
        case "com.dts.freefiremax": return AssetPreloadService.cachedURL(key: "icon.ffm")
        case "com.lemon.lvoverseas": return AssetPreloadService.cachedURL(key: "icon.capcut")
        case "com.tencent.ig": return AssetPreloadService.cachedURL(key: "icon.pubg")
        case "com.garena.game.kgvn": return AssetPreloadService.cachedURL(key: "icon.lienquan")
        default: return nil
        }
    }

    var body: some View {
        Group {
            if let cachedIconURL {
                Image(uiImage: UIImage(contentsOfFile: cachedIconURL.path) ?? UIImage())
                    .resizable()
                    .scaledToFill()
            } else if let suppliedIconURL {
                AsyncImage(url: suppliedIconURL, transaction: Transaction(animation: .easeOut(duration: 0.20))) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFill()
                    case .failure:
                        fallbackIcon
                    case .empty:
                        ZStack {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(appearance.resolvedAppButtonColor.opacity(0.12))
                            ProgressView()
                                .tint(appearance.resolvedAppButtonColor)
                                .scaleEffect(0.75)
                        }
                    @unknown default:
                        fallbackIcon
                    }
                }
            } else {
                fallbackIcon
            }
        }
        .clipped()
        .accessibilityLabel(bundleID ?? "Application icon")
    }
}

// MARK: - App detail

private struct PatchAppDetailView: View {
    let group: PatchAppGroup
    @ObservedObject var appearance: AppearanceSettings
    @ObservedObject var patchState: PatchToggleStore
    @ObservedObject var store: PatchProjectStore
    @ObservedObject private var functionSettings = PatchFunctionSettings.shared
    @Environment(\.appLanguage) private var language
    @State private var selectedType: PatchType = .aim
    @State private var openResult: String?
    @State private var infoTopic: PatchInfoTopic?

    private var activeGroup: PatchAppGroup {
        PatchAppGrouping.makeGroups(from: store.items)
            .first(where: { $0.id == group.id }) ?? group
    }

    /// Free Fire and Free Fire MAX expose the categories selected on the web.
    /// Other applications intentionally expose their patches directly so they
    /// do not inherit the Free Fire category UI.
    private var usesFunctionChannels: Bool {
        activeGroup.kind == .ffm || activeGroup.kind == .ffth || activeGroup.kind == .ffvn
    }

    private var selectedEntries: [PatchEntry] {
        // Free Fire groups use the exact Patch Cloud category.
        // All other known apps (CAPCUT, PUBG, LIÊN QUÂN) expose patches directly.
        guard usesFunctionChannels else { return activeGroup.entries }
        return activeGroup.entries(for: selectedType)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.clear.ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    detailHeader
                    if usesFunctionChannels {
                        typeSelector
                    }
                    requirementsSection
                }
                .padding(16)
                .padding(.bottom, 92)
            }

            openAppBar
                .padding(.trailing, 14)
                .padding(.bottom, 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .zIndex(100)
        }
        .navigationTitle(activeGroup.name)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $infoTopic) { topic in
            PatchFunctionInfoSheet(topic: topic)
                .presentationDetents([.height(330), .medium])
                .presentationDragIndicator(.visible)
        }
        .alert("Không thể mở ứng dụng", isPresented: Binding(
            get: { openResult != nil },
            set: { if !$0 { openResult = nil } }
        )) {
            Button("OK", role: .cancel) { openResult = nil }
        } message: {
            Text(openResult ?? "Ứng dụng chưa được cài đặt hoặc không thể mở.")
        }
        .task {
            patchState.reconcile(activeGroup.items)
            if activeGroup.entries(for: selectedType).isEmpty,
               let firstAvailable = PatchType.allCases.first(where: { !activeGroup.entries(for: $0).isEmpty }) {
                selectedType = firstAvailable
            }
        }
        .alert("Không thể thay đổi patch", isPresented: Binding(
            get: { patchState.errorMessage != nil },
            set: { if !$0 { patchState.clearError() } }
        )) {
            Button("OK", role: .cancel) { patchState.clearError() }
        } message: {
            Text(patchState.errorMessage ?? "Không thể thay đổi trạng thái patch.")
        }
    }

    private var detailHeader: some View {
        // REQ 4: .other kind gets a dedicated "Khác" tech icon instead of an app icon
        let isOther = activeGroup.kind == .other
        let otherAccent = Color(red: 1.0, green: 0.72, blue: 0.10)  // amber gold for "Khác"
        let cr = appearance.appButtonStyle.cornerRadius(appearance.cardCornerRadius)

        return HStack(spacing: 14) {
            if isOther {
                // Tech icon for the "Khác" / unknown patch bucket
                ZStack {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [otherAccent.opacity(0.30), otherAccent.opacity(0.08)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Image(systemName: "puzzlepiece.extension.fill")
                        .font(.system(size: 30, weight: .bold))
                        .foregroundStyle(otherAccent)
                        .shadow(color: otherAccent.opacity(0.60), radius: 10)
                }
                .frame(width: 74, height: 74)
                .overlay {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(Color.clear, lineWidth: 0)
                }
                .shadow(color: otherAccent.opacity(0.30), radius: 12, y: 4)
            } else {
                InstalledAppIconView(bundleID: activeGroup.primaryBundleID)
                    .frame(width: 74, height: 74)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .stroke(Color.clear, lineWidth: 0)
                    }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(activeGroup.name)
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)

                if isOther {
                    // REQ 4: Explain the "Khác" bucket
                    Text("Patch không xác định loại")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(otherAccent.opacity(0.72))
                        .lineLimit(1)
                } else if let bundle = activeGroup.primaryBundleID {
                    Text(bundle)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.48))
                        .lineLimit(1)
                }

                Text(activeGroup.entries.isEmpty ? "Chưa có patch" : "\(activeGroup.entries.count) patch")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isOther ? otherAccent : appearance.resolvedAppButtonColor)
            }
            Spacer()
        }
        .padding(14)
        .background(
            Color.white.opacity(0.045),
            in: RoundedRectangle(cornerRadius: cr, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: cr, style: .continuous)
                .stroke(Color.clear, lineWidth: 0)
        }
    }

    // MARK: - FLUXCORE: Patch Cloud category selector

    /// Responsive grid of Patch Cloud category buttons.
    /// Each button carries a custom tech icon, a glow ring, and an animated
    /// selection state consistent with the Free Fire / FLUXCORE visual language.
    private var typeSelector: some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3),
            spacing: 8
        ) {
            ForEach(PatchType.allCases) { type in
                typeSelectorButton(for: type)
            }
        }
    }

    /// Returns the SF Symbol name that best represents each channel.
    /// Each website category receives a distinct icon.
    private func typeIconName(_ type: PatchType) -> String {
        switch type {
        case .aim:  return "scope"                        // crosshair/scope — precision aim
        case .visual: return "dot.radiowaves.up.forward"  // display/ESP signal
        case .mod:  return "wrench.adjustable.fill"       // mod tool
        case .utility: return "slider.horizontal.3"
        case .other: return "square.grid.2x2.fill"
        }
    }

    /// Secondary decorative icon layered behind the primary icon.
    private func typeIconSecondary(_ type: PatchType) -> String {
        switch type {
        case .aim:  return "triangle.fill"
        case .visual: return "hexagon.fill"
        case .mod:  return "gear"
        case .utility: return "circle.grid.cross.fill"
        case .other: return "diamond.fill"
        }
    }

    /// One high-tech button cell for a Patch Cloud category.
    @ViewBuilder
    private func typeSelectorButton(for type: PatchType) -> some View {
        let isSelected = selectedType == type
        let accent = functionSettings.color(for: type)
        let visualOpacity = functionSettings.opacity(for: type) * appearance.functionSelectorOpacity
        let cornerRadius = CGFloat(min(max(appearance.functionSelectorCornerRadius, 8), 36))

        ZStack(alignment: .topTrailing) {
            Button {
                selectedType = type
            } label: {
                ZStack {
                    if isSelected {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(accent.opacity(0.16))
                    }

                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(
                            isSelected
                                ? LinearGradient(
                                    colors: [
                                        accent.opacity(0.28),
                                        accent.opacity(0.10),
                                        Color.black.opacity(0.30)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                  )
                                : LinearGradient(
                                    colors: [Color.white.opacity(0.05), Color.white.opacity(0.02)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                  )
                        )

                    Image(systemName: typeIconSecondary(type))
                        .font(.system(size: 38, weight: .ultraLight))
                        .foregroundStyle(accent.opacity(isSelected ? 0.10 : 0.04))
                        .offset(x: 18, y: -10)

                    VStack(spacing: 6) {
                        ZStack {
                            Circle()
                                .fill(accent.opacity(isSelected ? 0.22 : 0.08))
                                .frame(width: 48, height: 48)

                            Image(systemName: typeIconName(type))
                                .font(.system(size: 22, weight: .bold))
                                .foregroundStyle(accent)
                        }

                        Text(type.rawValue.uppercased())
                            .font(.system(size: 11, weight: .black, design: .rounded))
                            .tracking(1.2)
                            .foregroundStyle(isSelected ? .white : Color.white.opacity(0.42))

                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)

                    if isSelected {
                        VStack {
                            Capsule()
                                .fill(accent)
                                .frame(width: 28, height: 2.5)
                            Spacer()
                        }
                        .padding(.top, 0)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
            .buttonStyle(.plain)
            .techBorder(
                enabled: appearance.technologyBorderEnabled,
                color: appearance.resolvedBorderColor,
                cornerRadius: cornerRadius,
                width: appearance.buttonBorderWidth
            )
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(Color.clear, lineWidth: 0)
            }
            .shadow(color: isSelected ? accent.opacity(0.25) : .clear, radius: 8, y: 3)
            .opacity(visualOpacity)

            .padding(7)
            .accessibilityLabel("Thông tin \(type.rawValue)")
        }
    }

    private var requirementsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(usesFunctionChannels ? "Yêu cầu chức năng" : "Chức năng")
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Spacer()
            }

            if selectedEntries.isEmpty {
                Text(
                    usesFunctionChannels
                        ? "Chưa có patch \(selectedType.rawValue) cho \(activeGroup.name)."
                        : "Chưa có patch cho \(activeGroup.name)."
                )
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.50))
                    .padding(.vertical, 20)
            } else {
                ForEach(selectedEntries) { entry in
                    patchRequirementRow(entry.installedItem, entry: entry)
                }
            }
        }
    }

    private func patchRequirementRow(_ item: PatchLibraryItem, entry: PatchEntry) -> some View {
        let busy = patchState.isBusy(item)
        let enabled = patchState.isEnabled(item)
        let itemType = entry.patchType
        let visualOpacity = functionSettings.opacity(for: itemType)

        return HStack(spacing: 12) {
            Image(systemName: item.isLocked ? "lock.doc.fill" : "shippingbox.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(appearance.resolvedAppButtonColor)
                .frame(width: 38, height: 38)
                .background(
                    appearance.resolvedAppButtonColor.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: appearance.appButtonStyle.cornerRadius(11), style: .continuous)
                )

            VStack(alignment: .leading, spacing: 4) {
                Text(entry.title)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                // Patch cards intentionally expose only the patch name and its
                // live enabled/disabled state; secondary metadata is hidden.
                Text(
                    busy ? "Đang xử lý…" :
                    enabled ? "Đang bật" : "Đang tắt"
                )
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(
                    busy ? appearance.resolvedAppButtonColor :
                    enabled ? appearance.resolvedAppButtonColor : .white.opacity(0.42)
                )
            }

            Spacer(minLength: 8)

            HStack(spacing: 7) {
                if appearance.autoDisablePatches && enabled,
                   let remaining = patchState.remainingSeconds[item.id] {
                    Text("\(remaining)s")
                        .font(.system(size: 12, weight: appearance.patchCountdownFontWeight.swiftUI, design: .monospaced))
                        .foregroundStyle((Color(hex: appearance.patchCountdownColorHex) ?? appearance.resolvedAppButtonColor)
                            .opacity(appearance.patchCountdownOpacity))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(
                            (Color(hex: appearance.patchCountdownColorHex) ?? appearance.resolvedAppButtonColor)
                                .opacity(0.10 * appearance.patchCountdownOpacity),
                            in: Capsule()
                        )
                        .overlay {
                            Capsule()
                                .stroke(Color.clear, lineWidth: 0)
                        }
                        .accessibilityLabel("Tự động tắt sau \(remaining) giây")
                }


                ZStack {
                Toggle(
                    "",
                    isOn: Binding(
                        get: { enabled },
                        set: { patchState.setEnabled($0, for: item) }
                    )
                )
                .labelsHidden()
                .tint(appearance.resolvedAppButtonColor)
                .disabled(item.isLocked || busy)

                if busy {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(appearance.resolvedAppButtonColor)
                        .scaleEffect(0.72)
                }
                }
                .frame(width: 48, height: 32)
            }
        }
        .padding(12)
        .background {
            RoundedRectangle(
                cornerRadius: appearance.appButtonStyle.cornerRadius(16),
                style: .continuous
            )
            .fill(
                appearance.appButtonStyle == .futuristic
                    ? LinearGradient(
                        colors: [
                            appearance.resolvedAppButtonColor.opacity(0.16),
                            Color.black.opacity(max(0.12, appearance.cardFillOpacity * 0.72))
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    : LinearGradient(
                        colors: [
                            Color.black.opacity(max(0.10, appearance.cardFillOpacity * 0.70)),
                            Color.black.opacity(max(0.10, appearance.cardFillOpacity * 0.70))
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
            )
        }
        .overlay {
            RoundedRectangle(cornerRadius: appearance.appButtonStyle.cornerRadius(16), style: .continuous)
                .stroke(Color.clear, lineWidth: 0)
        }
        .shadow(
            color: appearance.appButtonStyle == .futuristic
                ? appearance.resolvedAppButtonColor.opacity(0.18 * visualOpacity)
                : .clear,
            radius: appearance.appButtonStyle == .futuristic ? 10 : 0,
            y: appearance.appButtonStyle == .futuristic ? 3 : 0
        )
        .opacity(0.35 + (0.65 * visualOpacity))
    }

    private var openAppBar: some View {
        Button {
            guard let bundleID = activeGroup.primaryBundleID,
                  !bundleID.isEmpty else {
                openResult = "Chức năng này chưa có package identifier của ứng dụng đích."
                return
            }

            guard openApplicationForBundleID(bundleID) else {
                openResult = "Ứng dụng chưa được cài đặt hoặc LaunchServices không thể mở package này."
                FluxStatusNotificationCenter.shared.post(
                    title: "App launch failed",
                    detail: activeGroup.name,
                    isOn: false
                )
                return
            }

            FluxStatusNotificationCenter.shared.post(
                title: "App launched",
                detail: activeGroup.name,
                isOn: true
            )
        } label: {
            ZStack {
                // The action label is independently centered. The trailing
                // progress indicator never changes the label's center point.
                HStack(spacing: 9) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 15, weight: .black))
                    Text("MỞ APP")
                        .font(.system(size: 13, weight: .black, design: .rounded))
                        .tracking(1.0)
                }
                .frame(maxWidth: .infinity, alignment: .center)

                HStack {
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .bold))
                        .opacity(0.65)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .background(
                RoundedRectangle(cornerRadius: appearance.appButtonStyle.cornerRadius(18), style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay {
                        RoundedRectangle(cornerRadius: appearance.appButtonStyle.cornerRadius(18), style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        appearance.resolvedAppButtonColor.opacity(0.035),
                                        Color.black.opacity(0.045)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                    }
            )
            .overlay {
                if appearance.appButtonBorderEnabled {
                    RoundedRectangle(
                        cornerRadius: appearance.appButtonStyle.cornerRadius(18),
                        style: .continuous
                    )
                    .stroke(
                        appearance.resolvedAppButtonBorderColor.opacity(
                            appearance.appButtonBorderOpacity
                        ),
                        lineWidth: appearance.appButtonBorderWidth
                    )
                    .shadow(
                        color: appearance.appButtonGlowEnabled
                            ? (Color(hex: appearance.appButtonGlowColorHex) ?? appearance.resolvedAppButtonBorderColor)
                                .opacity(0.78 * appearance.appButtonGlowIntensity)
                            : .clear,
                        radius: appearance.appButtonGlowEnabled
                            ? CGFloat(appearance.appButtonGlowRadius)
                            : 0
                    )
                }
            }
            .shadow(
                color: appearance.appButtonGlowEnabled
                    ? (Color(hex: appearance.appButtonGlowColorHex) ?? appearance.resolvedAppButtonColor)
                        .opacity(0.58 * appearance.appButtonGlowIntensity)
                    : .clear,
                radius: appearance.appButtonGlowEnabled
                    ? CGFloat(appearance.appButtonGlowRadius)
                    : 0,
                y: 5
            )
            .shadow(color: .black.opacity(0.50), radius: 10, y: 5)
        }
        .buttonStyle(.plain)
        .contentShape(RoundedRectangle(cornerRadius: appearance.appButtonStyle.cornerRadius(18), style: .continuous))
        .accessibilityLabel("Mở ứng dụng")
    }

    private func count(for type: PatchType) -> Int {
        group.items(for: type).count
    }
}

// MARK: - Grid background
// Uses the shared GridBackgroundView declared in ContentView.swift.

// MARK: - Unlock view (unchanged)

private struct PatchUnlockView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: PatchProjectStore
    @State private var password = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField(language.text("patch.password"), text: $password)
                        .textContentType(.password)
                        .submitLabel(.done)
                        .onSubmit(unlock)
                        .onChange(of: password) { _ in store.clearUnlockError() }
                    if let errorKey = store.unlockErrorKey {
                        Text(language.text(errorKey))
                            .font(.footnote).foregroundStyle(.red)
                    }
                } footer: {
                    Text(language.text("patch.password_once_message"))
                }
            }
            .navigationTitle(language.text("patch.unlock"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(language.text("common.cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(language.text("patch.unlock"), action: unlock)
                        .disabled(password.isEmpty || store.isBusy)
                }
            }
        }
    }

    private func unlock() {
        guard !password.isEmpty else { return }
        store.unlock(password: password)
    }
}

// MARK: - Patch Detail View (unchanged)

private struct PatchProjectDetailView: View {
    @Environment(\.appLanguage) private var language
    @ObservedObject var store: PatchProjectStore
    let projectID: UUID
    @State private var showApplyConfirmation = false
    @State private var showRestoreConfirmation = false
    @State private var isWorking = false
    @State private var actionAlert: PatchStoreAlert?

    private var item: PatchLibraryItem? { store.items.first(where: { $0.id == projectID }) }
    private var receipt: PatchTransactionReceipt? { DevicePatchService.latestReceipt(projectID: projectID) }

    var body: some View {
        ZStack {
            Color(red: 0.04, green: 0.05, blue: 0.07).ignoresSafeArea()
            GridBackgroundView(spacing: 25, lineColor: Color.white.opacity(0.04)).ignoresSafeArea()

            List {
                if let item, let project = item.project {
                    Section {
                        HStack(spacing: 12) {
                            Image(systemName: "shippingbox.fill")
                                .font(.system(size: 20)).foregroundColor(.cyan)
                                .frame(width: 32, height: 32)
                                .background(Color.cyan.opacity(0.15))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(project.name)
                                    .font(.body.weight(.semibold)).foregroundColor(.white)
                                Text(item.summary.isPasswordProtected
                                     ? language.text("patch.password_locked")
                                     : language.text("patch.no_password"))
                                    .font(.caption).foregroundColor(.gray)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .listRowBackground(Color(red: 0.12, green: 0.12, blue: 0.18).opacity(0.4))

                    Section {
                        Button { showApplyConfirmation = true } label: {
                            HStack {
                                Label("Áp Dụng Patch", systemImage: "checkmark.shield.fill")
                                    .foregroundStyle(LinearGradient(
                                        colors: [Color(red: 0.3, green: 1.0, blue: 0.55), Color.green],
                                        startPoint: .leading, endPoint: .trailing
                                    ))
                                Spacer()
                                if isWorking {
                                    ProgressView()
                                        .progressViewStyle(.circular)
                                        .tint(.green)
                                        .scaleEffect(0.8)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .disabled(isWorking)

                        Button(role: .destructive) { showRestoreConfirmation = true } label: {
                            Label("Khôi Phục File Gốc", systemImage: "arrow.uturn.backward.circle")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .disabled(isWorking || receipt == nil)
                    } header: {
                        Text("Hành Động")
                    }
                    .listRowBackground(Color(red: 0.12, green: 0.12, blue: 0.18).opacity(0.4))
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
        }
        .navigationTitle(item.map { PatchAppGrouping.patchDisplayTitle(for: $0) } ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Xác nhận Kích Hoạt", isPresented: $showApplyConfirmation, titleVisibility: .visible) {
            Button("Kích Hoạt") { apply() }
            Button(language.text("common.cancel"), role: .cancel) {}
        } message: {
            Text(language.text("patch.apply_confirm_message"))
        }
        .confirmationDialog("Xác nhận Khôi Phục", isPresented: $showRestoreConfirmation, titleVisibility: .visible) {
            Button("Khôi Phục", role: .destructive) { restore() }
            Button(language.text("common.cancel"), role: .cancel) {}
        }
        .alert(item: $actionAlert) { alert in
            Alert(
                title: Text(language.text(alert.titleKey)),
                message: Text(language.text(alert.message(language: language))),
                dismissButton: .default(Text(language.text("common.ok")))
            )
        }
    }

    private func apply() {
        guard let item, let baseProject = item.project else { return }
        isWorking = true
        Task(priority: .userInitiated) {
            do {
                let project = item.summary.schemaVersion >= 2
                    ? try PatchProjectLibrary.synchronizeWorkspace(item: item)
                    : baseProject
                _ = try DevicePatchService.apply(project: project)
                await MainActor.run {
                    store.reload()
                    isWorking = false
                    actionAlert = PatchStoreAlert(titleKey: "common.done", messageKey: "patch.applied_message")
                }
            } catch let error as PatchPackageError {
                await MainActor.run {
                    isWorking = false
                    actionAlert = PatchStoreAlert(
                        titleKey: "common.failed",
                        messageKey: error.localizationKey,
                        messageArgument: error.localizationArgument
                    )
                }
            } catch {
                await MainActor.run {
                    isWorking = false
                    actionAlert = PatchStoreAlert(titleKey: "common.failed", messageKey: "patch.error.apply")
                }
            }
        }
    }

    private func restore() {
        guard let receipt else { return }
        isWorking = true
        Task(priority: .userInitiated) {
            do {
                try DevicePatchService.restore(receipt: receipt)
                await MainActor.run {
                    store.reload()
                    isWorking = false
                    actionAlert = PatchStoreAlert(titleKey: "common.done", messageKey: "patch.restored_message")
                }
            } catch let error as PatchPackageError {
                await MainActor.run {
                    isWorking = false
                    actionAlert = PatchStoreAlert(
                        titleKey: "common.failed",
                        messageKey: error.localizationKey,
                        messageArgument: error.localizationArgument
                    )
                }
            } catch {
                await MainActor.run {
                    isWorking = false
                    actionAlert = PatchStoreAlert(titleKey: "common.failed", messageKey: "patch.error.restore")
                }
            }
        }
    }
}
