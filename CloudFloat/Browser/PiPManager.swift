import AVKit
import Combine
import Foundation

/// Owns Picture-in-Picture separately from the currently selected tab.
///
/// A PiP source is the tab whose media started PiP. Switching tabs must never rebind this
/// manager to another tab; closing a source tab is protected while PiP is active.
@MainActor
final class PiPManager: ObservableObject {
    @Published private(set) var activePiPTabID: UUID?
    @Published private(set) var activePagePiPTabID: UUID?
    @Published private(set) var coordinators: [UUID: WebPictureInPictureCoordinator] = [:]
    @Published private(set) var pageSessions: [UUID: WebPagePictureInPictureSession] = [:]
    /// Tabs the user asked to close while they were the PiP source. They stay alive until the
    /// system reports PiP has stopped (or a timeout fallback fires).
    @Published private(set) var pendingCloseTabIDs: Set<UUID> = []

    var onAnyChange: (() -> Void)?
    var onStateChanged: ((UUID, WebPictureInPictureCoordinator.State) -> Void)?
    var onOutcome: ((UUID, PiPRequestOutcome, PiPAvailability) -> Void)?
    var onPagePiPStateChanged: ((UUID, WebPagePiPSessionState) -> Void)?
    var onPagePiPMetricsChanged: ((UUID, WebPagePiPMetrics) -> Void)?
    var onPagePiPRestoreRequested: ((UUID) -> Void)?

    private var observationCancellables: [UUID: AnyCancellable] = [:]
    private var pageObservationCancellables: [UUID: AnyCancellable] = [:]
    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    func coordinator(for session: BrowserSession) -> WebPictureInPictureCoordinator {
        if let existing = coordinators[session.id] {
            return existing
        }
        let coordinator = WebPictureInPictureCoordinator(
            mediaDetector: session.mediaDetector,
            configurationAllowsPiP: { [weak session] in
                session?.pictureInPictureAllowedByConfiguration ?? false
            },
            now: now
        )
        coordinators[session.id] = coordinator
        observationCancellables[session.id] = coordinator.objectWillChange.sink { [weak self] _ in
            self?.onAnyChange?()
        }
        coordinator.onStateChanged = { [weak self, weak session] state in
            guard let self, let session else { return }
            if state == .active {
                // One system PiP window exists. A native-video session must also relinquish
                // a whole-page session from the same tab, not only from another tab.
                if let pageSource = activePagePiPTabID {
                    pageSessions[pageSource]?.stop()
                    activePagePiPTabID = nil
                }
                activePiPTabID = session.id
            } else if state == .available {
                // A coordinator can briefly move to available while reconciling snapshots.
                // Only clear when an explicit leave event has been observed by AppCoordinator.
            }
            onStateChanged?(session.id, state)
            onAnyChange?()
        }
        coordinator.onOutcome = { [weak self, weak session] outcome, availability in
            guard let self, let session else { return }
            if case .success = outcome {
                activePiPTabID = session.id
            }
            onOutcome?(session.id, outcome, availability)
        }
        onAnyChange?()
        return coordinator
    }

    func pageSession(for session: BrowserSession) -> WebPagePictureInPictureSession {
        if let existing = pageSessions[session.id] {
            return existing
        }
        let pageSession = WebPagePictureInPictureSession(
            tabID: session.id,
            webView: session.webView,
            runtimeMonitor: session.runtimeMonitor,
            now: now
        )
        pageSessions[session.id] = pageSession
        pageObservationCancellables[session.id] = pageSession.objectWillChange.sink { [weak self] _ in
            self?.onAnyChange?()
        }
        pageSession.onStateChanged = { [weak self, weak session] state in
            guard let self, let session else { return }
            if state == .active {
                // The system exposes one PiP window. Starting the page session supersedes an
                // HTML5-video session, and vice versa below.
                if let videoSource = activePiPTabID {
                    coordinators[videoSource]?.exitPiP()
                    activePiPTabID = nil
                }
                activePagePiPTabID = session.id
            } else if state == .idle || isFailure(state) {
                if activePagePiPTabID == session.id {
                    activePagePiPTabID = nil
                }
            }
            onPagePiPStateChanged?(session.id, state)
            onAnyChange?()
        }
        pageSession.onMetricsChanged = { [weak self] metrics in
            guard let self else { return }
            onPagePiPMetricsChanged?(session.id, metrics)
        }
        pageSession.onRestoreRequested = { [weak self, weak session] in
            guard let self, let session else { return }
            onPagePiPRestoreRequested?(session.id)
        }
        onAnyChange?()
        return pageSession
    }

    func coordinator(for tabID: UUID) -> WebPictureInPictureCoordinator? {
        coordinators[tabID]
    }

    var activePiPCoordinator: WebPictureInPictureCoordinator? {
        activePiPTabID.flatMap { coordinators[$0] }
    }

    var activePagePiPSession: WebPagePictureInPictureSession? {
        activePagePiPTabID.flatMap { pageSessions[$0] }
    }

    /// The source tab of whichever PiP kind currently owns the system window.
    var systemPiPSourceTabID: UUID? {
        activePagePiPTabID ?? activePiPTabID
    }

    var isSystemPiPActive: Bool {
        systemPiPSourceTabID != nil
    }

    var isPagePiPActive: Bool {
        activePagePiPTabID != nil
    }

    func isPiPActive(for session: BrowserSession) -> Bool {
        activePiPTabID == session.id || activePagePiPTabID == session.id
    }

    func isPiPActive(for tabID: UUID) -> Bool {
        activePiPTabID == tabID || activePagePiPTabID == tabID
    }

    @discardableResult
    func requestPiP(for session: BrowserSession) async -> PiPRequestOutcome {
        // AVKit exposes one system PiP window. Relinquish a page session before asking the
        // page's HTML5 video to enter PiP; waiting for the success callback is too late,
        // because the existing sample-buffer source still owns the window.
        if let pageSource = activePagePiPTabID {
            pageSessions[pageSource]?.stop()
            activePagePiPTabID = nil
            onAnyChange?()
        }
        let coordinator = self.coordinator(for: session)
        return await coordinator.requestPiP()
    }

    func exitPiP(for session: BrowserSession) {
        coordinator(for: session).exitPiP()
        pageSessions[session.id]?.stop()
    }

    func startPagePiP(for session: BrowserSession, mode: PiPMode = .entirePage) async throws {
        // Only one system PiP window is available. Stop the current source before replacing it.
        // This includes an HTML5-video source in the same tab; starting whole-page PiP must
        // not leave two controllers claiming the same system window.
        if let videoSource = activePiPTabID {
            coordinators[videoSource]?.exitPiP()
            self.activePiPTabID = nil
        }
        if let pageSource = activePagePiPTabID, pageSource != session.id {
            pageSessions[pageSource]?.stop()
            self.activePagePiPTabID = nil
        }
        let pageSession = pageSession(for: session)
        try await pageSession.start(mode: mode)
        activePagePiPTabID = session.id
        onAnyChange?()
    }

    func stopPagePiP(for session: BrowserSession) {
        pageSessions[session.id]?.stop()
        if activePagePiPTabID == session.id {
            activePagePiPTabID = nil
        }
        onAnyChange?()
    }

    /// Two-phase close: stop PiP now, keep the WebView alive, then let the caller finish the
    /// teardown when `leavepictureinpicture` arrives.
    func beginStopBeforeClose(_ session: BrowserSession) {
        pendingCloseTabIDs.insert(session.id)
        pageSessions[session.id]?.stop()
        coordinator(for: session).exitPiP()
        onAnyChange?()
    }

    func cancelStopBeforeClose(_ session: BrowserSession) {
        guard pendingCloseTabIDs.remove(session.id) != nil else { return }
        onAnyChange?()
    }

    func exitActivePiP() {
        if let activePagePiPTabID {
            pageSessions[activePagePiPTabID]?.stop()
        }
        activePiPCoordinator?.exitPiP()
        // The user asked to close the system window. Clear ownership immediately so an
        // action taken from a non-source tab cannot keep reporting PiP as active.
        activePiPTabID = nil
        activePagePiPTabID = nil
        onAnyChange?()
    }

    func handle(event: MediaPlaybackEvent, from session: BrowserSession) {
        // Route to the source tab even when another tab is selected.
        coordinator(for: session).handle(event: event)
    }

    func handle(aggregate: MediaAggregate, snapshot: MediaFrameSnapshot, from session: BrowserSession) {
        coordinator(for: session).handle(aggregate: aggregate, snapshotReceivedAt: snapshot.receivedAt)
    }

    func clearActivePiP(for session: BrowserSession) {
        if activePiPTabID == session.id {
            activePiPTabID = nil
        }
        if activePagePiPTabID == session.id {
            activePagePiPTabID = nil
        }
        onAnyChange?()
    }

    func refreshAvailability(for session: BrowserSession) {
        coordinator(for: session).refreshAvailability()
    }

    /// Returns false when closing would destroy an active PiP source.
    func canCloseTab(_ session: BrowserSession) -> Bool {
        !isPiPActive(for: session)
    }

    func stopObserving(_ session: BrowserSession) {
        pendingCloseTabIDs.remove(session.id)
        observationCancellables.removeValue(forKey: session.id)?.cancel()
        pageObservationCancellables.removeValue(forKey: session.id)?.cancel()
        pageSessions.removeValue(forKey: session.id)?.stop()
        // Keep the coordinator alive if it is the active PiP source; otherwise release it.
        if activePiPTabID != session.id {
            coordinators.removeValue(forKey: session.id)
        }
        if activePagePiPTabID == session.id {
            activePagePiPTabID = nil
        }
        onAnyChange?()
    }

    private func isFailure(_ state: WebPagePiPSessionState) -> Bool {
        if case .failed = state { return true }
        return false
    }
}
