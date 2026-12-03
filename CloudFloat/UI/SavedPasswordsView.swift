import SwiftUI

/// Settings detail for the optional local web-password store. It only shows host + username;
/// passwords stay in the Keychain and are never displayed here.
struct SavedPasswordsView: View {
    let store: CredentialStore

    @State private var entries: [SavedCredentialSummary] = []
    @State private var showClearConfirmation = false
    @State private var showError = false
    @State private var errorMessage = ""

    var body: some View {
        List {
            if entries.isEmpty {
                Section {
                    Text("暂无已保存的密码。开启“记住密码”后，登录网页时可以选择保存到本机。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach(entries) { entry in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.host)
                                .font(.headline)
                            Text(entry.username)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(entry.host)，账号 \(entry.username)")
                    }
                    .onDelete(perform: delete)
                }
                Section {
                    Button("清除全部已保存的密码", role: .destructive) {
                        showClearConfirmation = true
                    }
                }
            }
        }
        .navigationTitle("已保存的密码")
        .onAppear(perform: reload)
        .confirmationDialog(
            "清除全部已保存的密码？",
            isPresented: $showClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("清除全部", role: .destructive, action: clearAll)
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删除本机 Keychain 中的网页登录信息，不会退出当前网站登录，也不会清除网站 Cookie。")
        }
        .alert("操作失败", isPresented: $showError) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMessage)
        }
    }

    private func reload() {
        entries = store.summaries()
    }

    private func delete(at offsets: IndexSet) {
        let hosts = offsets.map { entries[$0].host }
        var failed = false
        for host in hosts {
            do {
                try store.delete(host: host)
            } catch {
                failed = true
            }
        }
        reload()
        if failed {
            errorMessage = "部分条目删除失败，请重试。"
            showError = true
        }
    }

    private func clearAll() {
        do {
            try store.clearAll()
        } catch {
            errorMessage = "清除失败，请重试。"
            showError = true
        }
        reload()
    }
}
