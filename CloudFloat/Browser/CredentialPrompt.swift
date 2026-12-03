import Foundation

enum CredentialPromptKind: Equatable {
    case fill
    case save
}

/// Native confirmation shown before Airpip reads or writes a saved web credential.
/// The password is deliberately absent from this value so it can never reach UI, logs or
/// diagnostics; the session keeps the pending secret only for the approved action.
struct CredentialPrompt: Identifiable, Equatable {
    let id: UUID
    let kind: CredentialPromptKind
    let host: String
    let username: String

    init(id: UUID = UUID(), kind: CredentialPromptKind, host: String, username: String) {
        self.id = id
        self.kind = kind
        self.host = host
        self.username = username
    }

    var title: String {
        switch kind {
        case .fill: return "填充已保存的密码？"
        case .save: return "保存登录信息？"
        }
    }

    var message: String {
        switch kind {
        case .fill:
            return "站点：\(host)\n账号：\(username)\n请确认这是你要登录的网站后再填充。"
        case .save:
            return "站点：\(host)\n账号：\(username)\n密码只保存在本机 Keychain，可随时在设置中删除；不会上传或同步到 iCloud。"
        }
    }

    var confirmTitle: String {
        switch kind {
        case .fill: return "填充"
        case .save: return "保存到本机"
        }
    }

    var cancelTitle: String {
        switch kind {
        case .fill: return "暂不填充"
        case .save: return "不保存"
        }
    }
}
