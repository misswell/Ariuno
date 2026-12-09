import SwiftUI

/// Paywall shown in place of the account list until the one-time browser
/// profiles unlock is owned. The default account keeps working for everyone.
struct BrowserProfileUnlockView: View {
    @ObservedObject var store: ProfileUnlockStore

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 12) {
                    Image(systemName: "person.2.crop.square.stack")
                        .font(.system(size: 42, weight: .semibold))
                        .foregroundStyle(.tint)
                        .frame(width: 88, height: 88)
                        .background(
                            Circle().fill(Color.accentColor.opacity(0.12))
                        )

                    Text("解锁浏览器多账户")
                        .font(.title2.weight(.bold))
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("profile-unlock-title")

                    Text("同一网站登录多个账号，随时切换，互不退出。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 24)

                VStack(alignment: .leading, spacing: 16) {
                    featureRow(
                        icon: "lock.shield",
                        title: "独立登录状态",
                        detail: "每个账户拥有独立的 Cookie、本地存储与缓存。"
                    )
                    featureRow(
                        icon: "square.on.square",
                        title: "独立浏览数据",
                        detail: "标签页、历史记录、书签和最近关闭分别保存。"
                    )
                    featureRow(
                        icon: "arrow.triangle.2.circlepath",
                        title: "随时自由切换",
                        detail: "切换账户不会刷新网页，也不会退出另一个账号。"
                    )
                }
                .padding(18)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                )

                VStack(spacing: 12) {
                    Button {
                        Task { await store.purchase() }
                    } label: {
                        HStack(spacing: 8) {
                            if store.isPurchasing {
                                ProgressView()
                                    .tint(.white)
                            } else {
                                Image(systemName: "lock.open.fill")
                            }
                            Text(store.isPurchasing
                                 ? "正在购买…"
                                 : "解锁多账户 · \(store.priceText)")
                                .fontWeight(.semibold)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 30)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(store.isPurchasing || store.isRestoring)
                    .accessibilityIdentifier("profile-unlock-buy-button")

                    Button {
                        Task { await store.restore() }
                    } label: {
                        Text(store.isRestoring ? "正在恢复…" : "恢复购买")
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 24)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(store.isPurchasing || store.isRestoring)
                    .accessibilityIdentifier("profile-unlock-restore-button")

                    Text("一次性购买，永久解锁。默认账户始终免费可用。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                if let message = store.errorMessage {
                    statusMessage(message, icon: "exclamationmark.triangle.fill", color: .red)
                } else if let message = store.infoMessage {
                    statusMessage(message, icon: "checkmark.circle.fill", color: .green)
                }
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 28)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .task {
            await store.prepare()
        }
    }

    private func featureRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.tint)
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    private func statusMessage(_ message: String, icon: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(color)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(color.opacity(0.08))
        )
    }
}
