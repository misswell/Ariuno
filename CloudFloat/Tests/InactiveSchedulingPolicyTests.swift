import WebKit
import XCTest
@testable import Ariuno

@MainActor
final class InactiveSchedulingPolicyTests: XCTestCase {
    func testLaunchArgumentParsingDefaultsToSuspend() {
        XCTAssertEqual(
            FeatureFlags.inactiveSchedulingExperiment(from: []),
            .suspend
        )
        XCTAssertEqual(
            FeatureFlags.inactiveSchedulingExperiment(from: ["-CFInactiveScheduling"]),
            .suspend
        )
        XCTAssertEqual(
            FeatureFlags.inactiveSchedulingExperiment(
                from: ["-CFInactiveScheduling", "bogus"]
            ),
            .suspend
        )
    }

    func testLaunchArgumentParsingAcceptsAllPolicies() {
        XCTAssertEqual(
            FeatureFlags.inactiveSchedulingExperiment(
                from: ["-CFInactiveScheduling", "throttle"]
            ),
            .throttle
        )
        XCTAssertEqual(
            FeatureFlags.inactiveSchedulingExperiment(
                from: ["-CFInactiveScheduling", "none"]
            ),
            .none
        )
        XCTAssertEqual(
            FeatureFlags.inactiveSchedulingExperiment(
                from: ["-other", "x", "-CFInactiveScheduling", "suspend"]
            ),
            .suspend
        )
    }

    func testExperimentMapsToWebKitPolicy() {
        XCTAssertEqual(
            FeatureFlags.InactiveSchedulingExperiment.suspend.preferenceValue,
            .suspend
        )
        XCTAssertEqual(
            FeatureFlags.InactiveSchedulingExperiment.throttle.preferenceValue,
            .throttle
        )
        XCTAssertEqual(
            FeatureFlags.InactiveSchedulingExperiment.none.preferenceValue,
            .none
        )
    }

    func testBrowserSessionAppliesInjectedSchedulingPolicy() {
        for experiment in FeatureFlags.InactiveSchedulingExperiment.allCases {
            let session = BrowserSession(
                profileID: UUID(),
                inactiveSchedulingPolicy: experiment.preferenceValue
            )
            XCTAssertEqual(
                session.webView.configuration.preferences.inactiveSchedulingPolicy,
                experiment.preferenceValue
            )
        }
    }

    func testBrowserSessionDefaultsToTheConfiguredExperiment() {
        let session = BrowserSession(profileID: UUID())
        XCTAssertEqual(
            session.webView.configuration.preferences.inactiveSchedulingPolicy,
            FeatureFlags.inactiveSchedulingExperiment.preferenceValue
        )
    }

    /// Pins the property that the A/B runner depends on: a policy set on a fresh configuration
    /// is the policy the resulting web view reports. The runner still creates a new web view per
    /// run because whether a late mutation reaches an already-running web process is not
    /// documented and cannot be assumed.
    func testFreshConfigurationReceivesTheRequestedPolicy() {
        for experiment in FeatureFlags.InactiveSchedulingExperiment.allCases {
            let configuration = WKWebViewConfiguration()
            configuration.preferences.inactiveSchedulingPolicy = experiment.preferenceValue
            let webView = WKWebView(frame: .zero, configuration: configuration)
            XCTAssertEqual(
                webView.configuration.preferences.inactiveSchedulingPolicy,
                experiment.preferenceValue
            )
            XCTAssertEqual(
                FeatureFlags.InactiveSchedulingExperiment.name(
                    for: webView.configuration.preferences.inactiveSchedulingPolicy
                ),
                experiment.rawValue
            )
        }
    }
}
