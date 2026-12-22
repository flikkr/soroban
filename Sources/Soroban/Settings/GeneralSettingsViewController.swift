import AppKit
import ServiceManagement

final class GeneralSettingsViewController: NSViewController {
    private let launchAtLogin = NSButton(checkboxWithTitle: "Launch Soroban at login", target: nil, action: nil)
    private let launchNote = SettingsUI.note("")
    private let intervalPopup = NSPopUpButton()
    private let refreshOnOpen = NSButton(checkboxWithTitle: "Also refresh when the menu opens", target: nil, action: nil)
    private let syncButton = NSButton(title: "Sync Models", target: nil, action: nil)
    private let syncNote = SettingsUI.note(GeneralSettingsViewController.syncHint)
    private static let syncHint = "Adds models from LiteLLM that are missing from your OpenCode config."
    private let updateButton = NSButton(title: "Check for Updates", target: nil, action: nil)
    private let updateNote = SettingsUI.note("")
    /// Set once a check finds a newer version; the button then installs it.
    private var availableUpdate: Updater.Release?

    override func loadView() {
        launchAtLogin.target = self
        launchAtLogin.action = #selector(toggleLaunchAtLogin)

        for minutes in Settings.refreshOptions {
            intervalPopup.addItem(withTitle: minutes == 1 ? "1 minute" : "\(minutes) minutes")
            intervalPopup.lastItem?.tag = minutes
        }
        intervalPopup.selectItem(withTag: Int(Settings.refreshInterval / 60))
        intervalPopup.target = self
        intervalPopup.action = #selector(changeInterval)

        refreshOnOpen.state = Settings.refreshOnOpen ? .on : .off
        refreshOnOpen.target = self
        refreshOnOpen.action = #selector(toggleRefreshOnOpen)

        syncButton.target = self
        syncButton.action = #selector(syncModels)

        updateButton.target = self
        updateButton.action = #selector(checkOrInstallUpdate)
        SettingsUI.setStatus(updateNote, "")

        let grid = SettingsUI.form([
            ("Startup:", SettingsUI.vstack([launchAtLogin, launchNote])),
            ("Refresh every:", intervalPopup),
            (nil, refreshOnOpen),
            ("OpenCode:", SettingsUI.vstack([syncButton, syncNote])),
            ("Version:", SettingsUI.vstack([SettingsUI.label(Self.versionString), updateButton, updateNote], spacing: 6)),
        ])
        let size = NSSize(width: 480, height: 330)
        view = SettingsUI.container(grid, size: size)
        preferredContentSize = size
    }

    /// e.g. "1.0.0 (build 12)", read from the Info.plist that build.sh writes.
    static var versionString: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "dev"
        guard let build = info?["CFBundleVersion"] as? String else { return version }
        return "\(version) (build \(build))"
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        updateLaunchState()
    }

    private func updateLaunchState() {
        let status = SMAppService.mainApp.status
        launchAtLogin.state = (status == .enabled || status == .requiresApproval) ? .on : .off
        if status == .requiresApproval {
            SettingsUI.setStatus(launchNote, "Allow Soroban in System Settings → General → Login Items.")
        } else {
            SettingsUI.setStatus(launchNote, "")
        }
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if launchAtLogin.state == .on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            updateLaunchState()
        } catch {
            updateLaunchState()
            SettingsUI.setStatus(launchNote, "Couldn't change this: \(error.localizedDescription)", isError: true)
        }
    }

    @objc private func changeInterval() {
        UserDefaults.standard.set(intervalPopup.selectedTag(), forKey: Settings.Keys.refreshMinutes)
        NotificationCenter.default.post(name: Settings.didChange, object: nil)
    }

    @objc private func syncModels() {
        syncButton.isEnabled = false
        SettingsUI.setStatus(syncNote, "Syncing…")
        DispatchQueue.global().async {
            let config = Config.load()
            DispatchQueue.main.async {
                guard let config else {
                    self.finishSync("Not connected. Set a server URL and API key in the Connection tab.", isError: true)
                    return
                }
                LiteLLMClient(config: config).fetchDeployments { result in
                    do {
                        let added = try OpenCodeConfig.sync(result.get(), server: config.baseURL)
                        self.finishSync(added.isEmpty
                            ? "OpenCode already has every LiteLLM model."
                            : "Added \(added.count) model\(added.count == 1 ? "" : "s"): \(added.joined(separator: ", "))")
                    } catch {
                        self.finishSync("Couldn't sync: \(error.localizedDescription)", isError: true)
                    }
                }
            }
        }
    }

    private func finishSync(_ message: String, isError: Bool = false) {
        syncButton.isEnabled = true
        SettingsUI.setStatus(syncNote, message, isError: isError)
    }

    @objc private func checkOrInstallUpdate() {
        updateButton.isEnabled = false
        Task { @MainActor in
            defer { updateButton.isEnabled = true }
            do {
                if let update = availableUpdate {
                    SettingsUI.setStatus(updateNote, "Downloading and installing \(update.version)…")
                    try await Updater.install(update)
                    try Updater.relaunch()
                    return
                }
                SettingsUI.setStatus(updateNote, "Checking…")
                let release = try await Updater.latestRelease()
                if release.isNewer {
                    availableUpdate = release
                    updateButton.title = "Update to \(release.version)"
                    SettingsUI.setStatus(updateNote, "Version \(release.version) is available. Soroban will reopen after updating.")
                } else {
                    SettingsUI.setStatus(updateNote, "You have the latest version.")
                }
            } catch {
                SettingsUI.setStatus(updateNote, "Couldn't update: \(error.localizedDescription)", isError: true)
            }
        }
    }

    @objc private func toggleRefreshOnOpen() {
        UserDefaults.standard.set(refreshOnOpen.state == .on, forKey: Settings.Keys.refreshOnOpen)
    }
}
