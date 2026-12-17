import SwiftUI
import PolarLicensing

public struct LicenseView: View {
    @ObservedObject var license: LicenseManager
    var onContinue: () -> Void
    private let theme: LicenseTheme

    public init(license: LicenseManager, theme: LicenseTheme = .init(), onContinue: @escaping () -> Void = {}) {
        self.license = license
        self.theme = theme
        self.onContinue = onContinue
    }
    @State private var key = ""
    @State private var showingActivation = false

    public var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 10) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().frame(width: 24, height: 24).accessibilityHidden(true)
                Text("\(license.configuration.appName) License")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                if license.hasCredential {
                    Menu {
                        Button("Deactivate this Mac", role: .destructive) {
                            Task { await license.deactivate() }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(theme.muted)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                    .accessibilityLabel("License options")
                    .disabled(license.isBusy)
                }
            }

            HStack(alignment: .top, spacing: 12) {
                Image(systemName: license.isLicensed ? "checkmark.seal" : "key")
                    .font(.system(size: 19)).foregroundStyle(theme.accent)
                    .frame(width: 24).padding(.top, 1)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.system(size: 14, weight: .medium))
                    Text(details).font(.system(size: 12)).foregroundStyle(theme.muted)
                        .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.surface, in: RoundedRectangle(cornerRadius: 10))

            if let message = license.message {
                Text(message).font(.system(size: 12)).foregroundStyle(theme.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if license.isUnlocked && !license.isLicensed {
                Button(action: onContinue) {
                    Text("Continue").frame(maxWidth: .infinity).frame(height: 38)
                }
                .buttonStyle(LicenseActionStyle(theme: theme))
                .keyboardShortcut(.defaultAction)
                .disabled(!license.canUseApp || license.isBusy)
            } else if !license.isLicensed, trialAvailable, let days = license.configuration.trialDays {
                Button { license.startTrial() } label: {
                    Text("Start \(days)-day free trial").frame(maxWidth: .infinity).frame(height: 44)
                }
                .buttonStyle(LicenseActionStyle(theme: theme))
                .keyboardShortcut(.defaultAction)
                .disabled(license.isBusy || !license.configuration.isConfigured)
            }

            if !license.isLicensed {
                if license.isUnlocked || trialAvailable {
                    Button {
                        showingActivation.toggle()
                    } label: {
                        HStack {
                            Text("Activate a license")
                            Spacer()
                            Image(systemName: showingActivation ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .font(.system(size: 13, weight: .medium))
                        .frame(minHeight: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(theme.muted)
                    .accessibilityValue(showingActivation ? "Expanded" : "Collapsed")
                }
                if showingActivation || (!license.isUnlocked && !trialAvailable) {
                    activationForm
                }
            }

            if case .unavailable = license.trialStatus, license.configuration.trialDays != nil, !license.isLicensed {
                Button("Retry trial check") { Task { await license.refresh() } }
                    .buttonStyle(.plain).foregroundStyle(theme.accent).font(.system(size: 12))
                    .disabled(license.isBusy)
            }
            if license.isLicensed {
                HStack {
                    Spacer()
                    Button(action: onContinue) {
                        Text("Done").font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 18).frame(height: 30)
                            .foregroundStyle(theme.text)
                            .background(theme.surface, in: RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain).keyboardShortcut(.defaultAction)
                    .disabled(license.isBusy)
                }
            }
        }
        .padding(24).frame(width: 380)
        .background(theme.canvas.ignoresSafeArea())
        .foregroundStyle(theme.text).tint(theme.accent).preferredColorScheme(theme.colorScheme)
        .onDisappear { key = "" }
    }

    private var activationForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !license.hasCredential {
                SecureField("License key", text: $key)
                    .font(.system(size: 13)).textFieldStyle(.plain).padding(14)
                    .background(theme.surface, in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityLabel("License key").disabled(license.isBusy)
                    .onSubmit { activate() }
            }
            Button {
                if license.hasCredential { Task { await license.refresh() } } else { activate() }
            } label: {
                HStack(spacing: 8) {
                    if license.isBusy { ProgressView().controlSize(.small) }
                    Text(license.isBusy ? "Verifying…" : license.hasCredential ? "Verify license" : "Activate license")
                }.frame(maxWidth: .infinity).frame(height: 44)
            }
            .buttonStyle(LicenseActionStyle(theme: theme))
            .disabled(license.isBusy
                || (!license.hasCredential && key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                || !license.configuration.isConfigured)
        }
    }

    private var trialAvailable: Bool {
        if case .available = license.trialStatus { return true }
        return false
    }

    private var title: String {
        if license.isLicensed { return "License active" }
        if case .active = license.trialStatus { return "Your trial is active" }
        if case .expired = license.trialStatus { return "Your trial has ended" }
        if trialAvailable { return "Try \(license.configuration.appName) free" }
        return "Activate \(license.configuration.appName)"
    }

    private var details: String {
        if license.isLicensed { return "Activated on this Mac." }
        if case .active(let expiresAt) = license.trialStatus {
            return "Trial ends \(expiresAt.formatted(date: .abbreviated, time: .shortened))."
        }
        if trialAvailable, let days = license.configuration.trialDays {
            return "Full access for \(days) days. No payment details required."
        }
        if case .expired = license.trialStatus { return "Activate a license to keep using \(license.configuration.appName)." }
        return "Enter your license key to get started."
    }

    private func activate() {
        guard !license.isBusy, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let submitted = key
        key = ""
        Task { await license.activate(key: submitted) }
    }
}

public struct LicenseTheme: Sendable {
    public var canvas: Color
    public var surface: Color
    public var text: Color
    public var muted: Color
    public var accent: Color
    public var colorScheme: ColorScheme?

    public init(canvas: Color = Color(nsColor: .windowBackgroundColor),
                surface: Color = Color(nsColor: .controlBackgroundColor), text: Color = .primary,
                muted: Color = .secondary, accent: Color = .accentColor, colorScheme: ColorScheme? = nil) {
        self.canvas = canvas
        self.surface = surface
        self.text = text
        self.muted = muted
        self.accent = accent
        self.colorScheme = colorScheme
    }
}

private struct LicenseActionStyle: ButtonStyle {
    let theme: LicenseTheme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .semibold))
            .foregroundStyle(theme.canvas)
            .background(theme.accent.opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.3),
                        in: RoundedRectangle(cornerRadius: 10))
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
