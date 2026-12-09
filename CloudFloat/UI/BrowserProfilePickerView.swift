import SwiftUI

/// Lightweight account switcher used by the browser toolbar, the start page header and
/// Settings. It only manages local profiles; it never touches cookies or credentials.
struct BrowserProfilePickerView: View {
    @EnvironmentObject private var coordinator: AppCoordinator
    @Environment(\.dismiss) private var dismiss

    @State private var editorTarget: ProfileEditorTarget?
    @State private var pendingDeletion: BrowserProfile?
    @State private var deletingProfileID: UUID?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if coordinator.profileUnlock.isUnlocked {
                    profileList
                } else {
                    BrowserProfileUnlockView(store: coordinator.profileUnlock)
                }
            }
            .navigationTitle("浏览器账户")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(item: $editorTarget) { target in
                BrowserProfileEditorView(target: target)
                    .environmentObject(coordinator)
            }
            .confirmationDialog(
                deletionTitle,
                isPresented: Binding(
                    get: { pendingDeletion != nil },
                    set: { if !$0 { pendingDeletion = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingDeletion
            ) { profile in
                // SwiftUI writes `false` through the presentation binding before running the
                // button action. Capture the profile in `presenting:` instead of reading
                // `pendingDeletion`, which has already been cleared at that point.
                Button("删除账户", role: .destructive) {
                    pendingDeletion = nil
                    Task { await delete(profile) }
                }
                Button("取消", role: .cancel) { pendingDeletion = nil }
            } message: { _ in
                Text(deletionMessage)
            }
            .alert(
                "无法删除账户",
                isPresented: Binding(
                    get: { errorMessage != nil },
                    set: { if !$0 { errorMessage = nil } }
                )
            ) {
                Button("知道了") { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private var profileList: some View {
        List {
            Section {
                ForEach(coordinator.profileManager.profiles) { profile in
                    profileRow(profile)
                }
            } header: {
                Text("浏览器账户")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("每个账户独立保存 Cookie、网站登录状态、标签页、历史记录与书签。切换账户不会退出登录，也不会刷新已打开的网页。")
                    if let pipName = coordinator.pipSourceProfileName {
                        Label(
                            "画中画正在「\(pipName)」账户中播放",
                            systemImage: "pip.fill"
                        )
                        .foregroundStyle(.tint)
                    }
                }
            }

            Section {
                Button {
                    editorTarget = .create
                } label: {
                    Label("添加账户", systemImage: "plus.circle")
                }
                .accessibilityIdentifier("profile-add-button")
            } footer: {
                Text("新账户从空白主页开始，不复制其他账户的登录状态。")
            }
        }
        .listStyle(.insetGrouped)
    }

    // MARK: - Rows

    private func profileRow(_ profile: BrowserProfile) -> some View {
        HStack(spacing: 12) {
            Button {
                switchTo(profile)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: profile.iconName)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(.tint)
                        .frame(width: 32)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(profile.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if profile.isDefault {
                                Text("默认")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.secondary.opacity(0.12), in: Capsule())
                            }
                        }
                        Text("最近使用 \(relativeTime(profile.lastUsedAt))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if profile.id == coordinator.profileManager.activeProfileID {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.tint)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("profile-row-\(profile.name)")

            Menu {
                Button {
                    editorTarget = .edit(profile)
                } label: {
                    Label("编辑名称与图标", systemImage: "pencil")
                }
                if !profile.isDefault {
                    Button(role: .destructive) {
                        presentDeletionConfirmation(for: profile)
                    } label: {
                        Label("删除账户…", systemImage: "trash")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("管理账户 \(profile.name)")
        }
        .padding(.vertical, 2)
    }

    private var deletionTitle: String {
        "删除账户「\(pendingDeletion?.name ?? "")」？"
    }

    private var deletionMessage: String {
        "删除后，该账户的 Cookie、网站登录状态、标签页、历史记录和书签都会被删除，且无法恢复。"
    }

    // MARK: - Actions

    /// A `Menu` action can be followed by SwiftUI dismissing the menu and re-laying out the
    /// list. Present the confirmation only after that dismissal, otherwise the dialog can be
    /// swallowed by the menu's own presentation transaction on iOS 26.
    private func presentDeletionConfirmation(for profile: BrowserProfile) {
        pendingDeletion = nil
        Task { @MainActor in
            await Task.yield()
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard coordinator.profileManager.profile(withID: profile.id) != nil else { return }
            pendingDeletion = profile
        }
    }

    private func switchTo(_ profile: BrowserProfile) {
        guard coordinator.switchProfile(id: profile.id) else { return }
        dismiss()
    }

    private func delete(_ profile: BrowserProfile) async {
        guard deletingProfileID == nil else { return }
        deletingProfileID = profile.id
        defer { deletingProfileID = nil }
        do {
            try await coordinator.deleteProfile(id: profile.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func relativeTime(_ date: Date) -> String {
        if abs(Date().timeIntervalSince(date)) < 60 { return "刚刚" }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - Editor

private enum ProfileEditorTarget: Identifiable {
    case create
    case edit(BrowserProfile)

    var id: String {
        switch self {
        case .create: return "create"
        case .edit(let profile): return profile.id.uuidString
        }
    }
}

private struct BrowserProfileEditorView: View {
    @EnvironmentObject private var coordinator: AppCoordinator
    @Environment(\.dismiss) private var dismiss

    private static let iconPresets = [
        "person.crop.circle",
        "gamecontroller",
        "person.2",
        "briefcase",
        "sparkles",
        "house",
        "star",
        "flame",
        "bolt",
        "leaf",
        "cart",
        "book"
    ]

    private let existingProfile: BrowserProfile?
    @State private var name: String
    @State private var iconName: String
    @State private var errorMessage: String?
    @State private var isSaving = false
    @State private var showDeleteConfirmation = false

    init(target: ProfileEditorTarget) {
        switch target {
        case .create:
            existingProfile = nil
            _name = State(initialValue: "")
            _iconName = State(initialValue: "person.crop.circle")
        case .edit(let profile):
            existingProfile = profile
            _name = State(initialValue: profile.name)
            _iconName = State(initialValue: profile.iconName)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("账户名称") {
                    TextField("例如：崩铁 A", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("profile-name-field")
                }

                Section("图标") {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 52), spacing: 10)],
                        spacing: 10
                    ) {
                        ForEach(Self.iconPresets, id: \.self) { icon in
                            Button {
                                iconName = icon
                            } label: {
                                Image(systemName: icon)
                                    .font(.system(size: 21, weight: .semibold))
                                    .foregroundStyle(iconName == icon ? Color.accentColor : .secondary)
                                    .frame(width: 46, height: 46)
                                    .background(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(
                                                iconName == icon
                                                    ? Color.accentColor.opacity(0.14)
                                                    : Color.primary.opacity(0.05)
                                            )
                                    )
                                    .overlay {
                                        if iconName == icon {
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .stroke(Color.accentColor, lineWidth: 1.5)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("图标 \(icon)")
                            .accessibilityIdentifier("profile-icon-\(icon)")
                        }
                    }
                    .padding(.vertical, 4)
                }

                if let profile = existingProfile, !profile.isDefault {
                    Section {
                        Button(role: .destructive) {
                            showDeleteConfirmation = true
                        } label: {
                            Label("删除账户…", systemImage: "trash")
                        }
                        .disabled(isSaving)
                        .accessibilityIdentifier("profile-delete-button")
                    } footer: {
                        Text("删除后，该账户的 Cookie、网站登录状态、标签页、历史记录和书签都会被删除，且无法恢复。")
                    }
                }
            }
            .navigationTitle(existingProfile == nil ? "添加账户" : "编辑账户")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        save()
                    } label: {
                        if isSaving {
                            ProgressView()
                        } else {
                            Text("保存")
                        }
                    }
                    .disabled(
                        isSaving
                            || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                    .accessibilityIdentifier("profile-save-button")
                }
            }
            .confirmationDialog(
                "删除账户「\(existingProfile?.name ?? "")」？",
                isPresented: $showDeleteConfirmation,
                titleVisibility: .visible
            ) {
                Button("删除账户", role: .destructive) {
                    delete()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除后，该账户的 Cookie、网站登录状态、标签页、历史记录和书签都会被删除，且无法恢复。")
            }
            .alert(
                "操作失败",
                isPresented: Binding(
                    get: { errorMessage != nil },
                    set: { if !$0 { errorMessage = nil } }
                )
            ) {
                Button("知道了") { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            if let profile = existingProfile {
                try coordinator.renameProfile(id: profile.id, name: trimmed)
                coordinator.updateProfileIcon(id: profile.id, iconName: iconName)
            } else {
                _ = try coordinator.createProfile(name: trimmed, iconName: iconName)
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func delete() {
        guard let profile = existingProfile, !profile.isDefault else { return }
        isSaving = true
        Task { @MainActor in
            do {
                try await coordinator.deleteProfile(id: profile.id)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
            isSaving = false
        }
    }
}
