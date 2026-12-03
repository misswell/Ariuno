import UIKit

/// Presents the native save/fill confirmation above the current browser UI. The alert shows
/// only the real host and username; the password stays inside the session until approval.
enum CredentialPromptPresenter {
    @MainActor
    static func present(_ prompt: CredentialPrompt, completion: @escaping (Bool) -> Void) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first,
            let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first,
            var top = window.rootViewController else {
            completion(false)
            return
        }
        while let presented = top.presentedViewController {
            top = presented
        }
        // Do not stack alerts; a pending system alert/dialog keeps the credential prompt closed.
        guard !(top is UIAlertController) else {
            completion(false)
            return
        }
        let alert = UIAlertController(
            title: prompt.title,
            message: prompt.message,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: prompt.confirmTitle, style: .default) { _ in
            completion(true)
        })
        alert.addAction(UIAlertAction(title: prompt.cancelTitle, style: .cancel) { _ in
            completion(false)
        })
        top.present(alert, animated: true)
    }
}
