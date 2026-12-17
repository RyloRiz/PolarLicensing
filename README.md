# PolarLicensing

Reusable licensing for macOS 14+ apps, with no third-party package dependencies.

- **PolarLicensing**: Polar API client, observable license manager, configuration, and device-only Keychain storage.
- **PolarLicensingUI**: optional SwiftUI activation/management view with native default colors and a configurable theme. The host owns its windows, navigation, and protected operations.

## Installation

Add `PolarLicensing` using Swift Package Manager:

1. In Xcode, choose **File → Add Package Dependencies…** and enter your repository URL (or choose **Add Local…** for a local checkout).
2. Add `PolarLicensing` to your app target, and optionally add `PolarLicensingUI` if you want the supplied SwiftUI interface.

Or add it to your `Package.swift` dependencies:

```swift
.package(url: "https://github.com/YOUR-USERNAME/PolarLicensing.git", from: "1.0.0")
```

Create one manager for your app using your own public Polar organization and license benefit IDs. Use a stable, unique Keychain service for each app. Do not change it after shipping unless you migrate saved credentials. No organization access token is needed or embedded.

```swift
import SwiftUI
import PolarLicensing
import PolarLicensingUI

@MainActor
struct LicensedRoot: View {
    @StateObject private var license = LicenseManager(configuration: .init(
        organizationId: "YOUR-ORGANIZATION-UUID",
        benefitId: "YOUR-LICENSE-BENEFIT-UUID",
        appName: "My App",
        keychainService: "com.example.myapp.license",
        trialDays: 7 // Omit to disable trials.
    ))
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if license.isUnlocked {
                Text("Your app content")
            } else {
                LicenseView(license: license)
            }
        }
        .task {
            license.onLock = {
                // Stop protected work and close any protected auxiliary windows.
            }
            await license.monitor()
        }
        .onChange(of: scenePhase) { _, phase in
            license.enforceDeadline()
            if phase == .active { Task { await license.refresh() } }
        }
    }
}
```

Keep the monitoring task on a stable root outside the conditional content. For multiple windows, share one manager and preferably one app-owned monitoring task. Cancellation stops monitoring without releasing the activation. On foreground/resume, enforce the deadline before refreshing. Call `canUseApp` immediately before protected operations and again after asynchronous preparation; hiding the UI alone does not protect work.

Use `LicenseView(license:theme:onContinue:)` in your own license window or Settings screen. The view reads the app name from configuration and the icon from the running host. `LicenseTheme` accepts canvas, surface, text, muted, accent colors, and an optional color scheme. `onContinue` lets the host navigate or close a window. Deactivation is provided by the view and by `license.deactivate()`.

## Free trials

Trials are disabled by default. Set `trialDays: 7` in `LicenseConfiguration` to offer a seven-day trial (any positive number of days is supported). The included `LicenseView` shows **Start 7-day free trial**, the expiration date, and the license key form during the trial. A trial begins only when the user clicks Start, with no license key, payment information, or Polar API call. Custom interfaces can call `license.startTrial()`.

`isUnlocked` and `canUseApp` include both a paid license and an active trial. Use `isLicensed` to distinguish paid access, `isTrialActive` for trial access, and `trialStatus` for disabled, unavailable, available, active(expiration date), or expired states. Continue to check `canUseApp` at protected operations and run `monitor()` plus the foreground hooks shown above: expiry locks access and invokes `onLock`, including while a license request is pending.

Trial dates are stored in a separate device-only Keychain item, scoped by app service, organization, benefit, and production/sandbox environment. Relaunching or reinstalling normally retains that item. License deactivation never removes trial history. Existing trial deadlines are not extended by changing `trialDays` or pressing Start again. Successful paid validation takes precedence over trial expiry; if paid validation fails or the license is deactivated, any remaining trial time is still available.

Trial access works offline. A clock rollback greater than five minutes relative to the latest observed time invalidates the trial; minor time corrections are tolerated. Observations are persisted during refresh and when the trial expires or is invalidated. Storage or decoding failures do not create a replacement trial, and unavailable trial storage does not block a valid paid license. `TrialVault` and `TrialRecord` support isolated tests or a custom persistence implementation.

This is a local trial, not server-enforced entitlement tracking: deleting or editing Keychain records, modifying the app, using another Mac, or manipulating the clock between observations can bypass it. There is no customer-level cross-device trial limit or trial analytics in Polar. A stricter policy requires a server-backed design.

## Behavior and configuration

The manager validates on startup and every four minutes while monitoring. An independent timer enforces a five-minute verification deadline, bounded by the license expiry. Network or validation failures lock paid access immediately and retain the saved activation for retry; a remaining active trial can still provide access. There is no persistent offline paid unlock. The host must stop protected work through `onLock`.

`requiresActivation` defaults to true; use false only for a Polar benefit configured without device activations. `activationLabel` defaults to the app name followed by “for macOS”. `useSandbox` defaults to false; enable it explicitly for Polar sandbox testing. Production and sandbox credentials use separate Keychain accounts, scoped by organization and benefit.

The API client uses Polar's public customer-portal endpoints with API version `2026-10`. Keep endpoint/version compatibility under review when updating this package. Live activation, device limits, revocation, expiry, and release signing still need acceptance checks for each product.

`LicenseService`, `LicenseVault`, response initializers, and the manager's clock injection support offline testing without real licenses. From this directory:

```sh
swift test
```
