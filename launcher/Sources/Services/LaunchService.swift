import Foundation
import AppKit
import Darwin
import OSLog

private let log = Logger(subsystem: "com.antigravity.proxylauncher", category: "Launch")

enum LaunchError: LocalizedError {
    case cliSmokeTestFailed(String)
    case appBundleLaunchFailed(String)

    var errorDescription: String? {
        switch self {
        case .cliSmokeTestFailed(let output):
            return "CLI verification failed: \(output)"
        case .appBundleLaunchFailed(let reason):
            return reason
        }
    }
}

final class LaunchService {
    private var activeAppPID: pid_t?
    var onAppTerminated: (() -> Void)?

    init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.stopManagedPatchedApp()
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let pid = self.activeAppPID,
                  let terminatedApp = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  terminatedApp.processIdentifier == pid else { return }
            self.activeAppPID = nil
            self.onAppTerminated?()
        }

        // P1: proactively ensure a valid combined CA bundle at Launcher startup (silent), so the
        // target app gets a correct bundle on first launch instead of hitting a stale/partial one.
        Task.detached(priority: .utility) { [weak self] in
            _ = self?.ensureCombinedCABundle()
        }
    }

    func launchPatchedApp(settings: AppSettings? = nil) async throws -> String? {
        // CLI targets: run a smoke test, return version output
        if FileSystemPaths.activeApp.targetType == .cliBinary {
            return try await launchCLISmokeTest(settings: settings)
        }

        // 停止已有实例必须在后台线程，避免阻塞主线程（内部有轮询等待）
        stopManagedPatchedApp()

        // Pre-launch diagnostics: check critical files exist
        let patchedAppURL = FileSystemPaths.patchedApp
        guard FileManager.default.fileExists(atPath: patchedAppURL.path) else {
            throw LaunchError.appBundleLaunchFailed("Patched app not found: \(patchedAppURL.path). Repair first.")
        }

        let resourcesDir = patchedAppURL.appendingPathComponent("Contents/Resources")
        let dylibPath = resourcesDir.appendingPathComponent("libAntigravityTun.dylib").path
        guard FileManager.default.fileExists(atPath: dylibPath) else {
            throw LaunchError.appBundleLaunchFailed("dylib missing: \(dylibPath). Repair again.")
        }

        let executablePath = patchedAppURL
            .appendingPathComponent("Contents/MacOS/\(FileSystemPaths.activeApp.executableName)").path
        guard FileManager.default.isExecutableFile(atPath: executablePath) else {
            throw LaunchError.appBundleLaunchFailed("Executable unavailable: \(executablePath). Repair again.")
        }

        try? clearQuarantineAttributes()

        let config = NSWorkspace.OpenConfiguration()
        let activeApp = FileSystemPaths.activeApp
        config.arguments = activeApp.launchArguments

        var env = ProcessInfo.processInfo.environment
        // 移除代理环境变量，避免 Go 程序（language_server）
        // 错误地将系统代理当作 HTTP CONNECT 代理使用
        env.removeValue(forKey: "HTTP_PROXY")
        env.removeValue(forKey: "HTTPS_PROXY")
        env.removeValue(forKey: "http_proxy")
        env.removeValue(forKey: "https_proxy")
        env.removeValue(forKey: "ALL_PROXY")
        env.removeValue(forKey: "all_proxy")

        for (key, value) in activeApp.environmentVariables {
            env[key] = value
        }

        env["DYLD_INSERT_LIBRARIES"] = dylibPath
        env["ANTIGRAVITY_CONFIG"] = FileSystemPaths.userProxyConfigFile.path
        // Dylib 日志：始终开启文件写入，级别由代理配置控制
        env["ANTIGRAVITY_LOG_FILE"] = "1"
        let proxyCfg = (try? ProxyConfigService().loadForEditor()) ?? .default
        env["ANTIGRAVITY_LOG_LEVEL"] = proxyCfg.logLevel
        // Trust MITM proxy's CA cert for Go binaries (SSL_CERT_FILE) and Node.js (NODE_EXTRA_CA_CERTS)
        // SSL_CERT_FILE replaces the entire trust store for Go, so we must create a combined
        // bundle that includes both system root CAs AND the goproxy CA. Using goproxy CA alone
        // breaks TLS verification for all non-MITM traffic (e.g., OAuth to oauth2.googleapis.com).
        let caCertPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/antigravity/goproxy_ca.pem").path
        env["NODE_EXTRA_CA_CERTS"] = caCertPath

        // Ensure a valid combined CA bundle exists (system roots + goproxy CA) and inject it via
        // SSL_CERT_FILE. SSL_CERT_FILE REPLACES Go's entire trust store (it is not additive): if it
        // points at the goproxy CA alone, every real HTTPS endpoint (e.g. oauth2.googleapis.com)
        // fails with "x509: certificate signed by unknown authority". So we must always build a
        // bundle of SYSTEM roots + goproxy CA; if the system roots cannot be obtained we leave
        // SSL_CERT_FILE unset so Go falls back to the OS trust store (strictly safer than a
        // goproxy-only bundle). Detailed steps are logged for diagnostics.
        if let combinedCAPath = ensureCombinedCABundle() {
            env["SSL_CERT_FILE"] = combinedCAPath
        }

        config.environment = env
        config.createsNewApplicationInstance = true
        config.promptsUserIfNeeded = false

        do {
            let app = try await NSWorkspace.shared.openApplication(
                at: patchedAppURL,
                configuration: config
            )
            self.activeAppPID = app.processIdentifier
            return nil
        } catch {
            throw LaunchError.appBundleLaunchFailed("Launch failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Combined CA bundle management

    /// Serializes validation and rebuild: the startup prewarm and a launch can both
    /// get here, and concurrent rebuilds would run `security` twice for nothing.
    private static let caBundleLock = NSLock()

    /// A combined CA bundle is valid only when it holds a full set of system roots plus
    /// the goproxy CA. A partial file (the goproxy CA alone, or a few user certificates)
    /// must never be trusted: `SSL_CERT_FILE` replaces Go's whole trust store.
    private func combinedBundleIsValid(_ path: String) -> Bool {
        FileSystemPaths.certificateCount(inFileAt: path) >= FileSystemPaths.minimumSystemRootCount
    }

    /// Ensure a valid combined CA bundle (system root CAs + goproxy CA) exists.
    ///
    /// Returns the path of the valid combined bundle (for the caller to inject as
    /// `SSL_CERT_FILE`), or `nil` when no valid bundle is available (caller should
    /// leave `SSL_CERT_FILE` unset so Go falls back to the OS trust store).
    ///
    /// SSL_CERT_FILE REPLACES Go's entire trust store (not additive). If we cannot obtain the
    /// system root CAs we MUST NOT set SSL_CERT_FILE at all — leaving it unset lets Go fall back
    /// to the OS trust store, which is strictly safer than pointing it at a goproxy-only bundle
    /// (which breaks every real HTTPS, e.g. oauth2.googleapis.com → "x509: unknown authority").
    ///
    /// Every resolution step is logged so field issues can be diagnosed from the Launcher log
    /// (which source supplied the roots, how many certs, and whether the bundle is valid).
    private func ensureCombinedCABundle() -> String? {
        Self.caBundleLock.lock()
        defer { Self.caBundleLock.unlock() }

        let caCertPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/antigravity/goproxy_ca.pem").path
        let combinedCAPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/antigravity/combined_ca.pem").path

        // Only regenerate when the bundle is missing or incomplete. We never reuse a partial
        // bundle just because its mtime is newer than the goproxy CA.
        let needRegen = !FileManager.default.fileExists(atPath: combinedCAPath)
            || !combinedBundleIsValid(combinedCAPath)
        if needRegen {
            log.info("[Launch] Combined CA bundle missing or incomplete; (re)generating (path=\(combinedCAPath))")
        }

        if needRegen, let goproxyCA = try? String(contentsOfFile: caCertPath, encoding: .utf8) {
            // The system roots must come from a source that holds the full set, in priority order:
            //   1. /etc/ssl/cert.pem                  (Homebrew / Xcode CLT; absent on clean Macs)
            //   2. SystemRootCertificates.keychain    (every macOS, clean or otherwise)
            // The login keychain only adds to them; on its own it is never the system roots.
            var systemRoots = ""
            var source = "none"

            if let systemCA = try? String(contentsOfFile: "/etc/ssl/cert.pem", encoding: .utf8),
               FileSystemPaths.certificateCount(inPEM: systemCA) >= FileSystemPaths.minimumSystemRootCount {
                systemRoots = systemCA
                source = "/etc/ssl/cert.pem"
            } else {
                log.info("[Launch] /etc/ssl/cert.pem missing or incomplete; falling back to the system keychain")
                let keychainRoots = runSecurityFindCerts(keychain: "/System/Library/Keychains/SystemRootCertificates.keychain")
                if FileSystemPaths.certificateCount(inPEM: keychainRoots) >= FileSystemPaths.minimumSystemRootCount {
                    systemRoots = keychainRoots
                    source = "SystemRootCertificates.keychain"
                }
            }

            let rootCount = FileSystemPaths.certificateCount(inPEM: systemRoots)
            log.info("[Launch] System root CAs obtained: source=\(source) count=\(rootCount)")

            if systemRoots.isEmpty {
                // No complete system root set: write nothing and leave an existing bundle
                // untouched. A partial bundle would break every real HTTPS request.
                log.error("[Launch] No complete system root CAs obtained; combined CA bundle left untouched")
            } else {
                // The login keychain only supplements the roots (user / enterprise installed).
                let loginRoots = runSecurityFindCerts(keychain: "\(NSHomeDirectory())/Library/Keychains/login.keychain-db")
                if !loginRoots.isEmpty {
                    systemRoots += "\n" + loginRoots
                    source += " + login.keychain-db"
                }

                let combined = systemRoots + "\n" + goproxyCA
                do {
                    try combined.write(toFile: combinedCAPath, atomically: true, encoding: .utf8)
                    log.info("[Launch] Combined CA bundle written (source=\(source), certs=\(FileSystemPaths.certificateCount(inPEM: combined)))")
                } catch {
                    log.error("[Launch] Failed to write combined CA bundle: \(error.localizedDescription)")
                }
            }
        }

        // Inject SSL_CERT_FILE only when we have a VALID combined bundle. Otherwise leave it unset
        // so Go verifies against the system store.
        if combinedBundleIsValid(combinedCAPath) {
            log.info("[Launch] SSL_CERT_FILE -> \(combinedCAPath)")
            return combinedCAPath
        } else {
            log.warning("[Launch] No valid combined CA bundle; SSL_CERT_FILE left unset (Go uses OS trust store)")
            return nil
        }
    }

    /// Run `security find-certificate -a -p <keychain>` and return its PEM output,
    /// or an empty string when the command fails or times out.
    ///
    /// Goes through `CommandRunner`: its concurrent pipe readers handle the ~240KB the
    /// system keychain prints, which used to deadlock a hand-written `Process`.
    private func runSecurityFindCerts(keychain: String) -> String {
        guard let result = CommandRunner.captureIfAvailable(
            "/usr/bin/security",
            ["find-certificate", "-a", "-p", keychain],
            timeout: 30
        ) else {
            log.error("[Launch] security find-certificate failed or timed out for \(keychain)")
            return ""
        }
        if result.status != 0 {
            let msg = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            log.error("[Launch] security find-certificate exited \(result.status) for \(keychain)\(msg.isEmpty ? "" : ": \(msg)")")
            return ""
        }
        return result.stdout
    }

    /// 清理应用的隔离属性，避免每次启动都需要输入密码
    private func clearQuarantineAttributes() throws {
        let appPath = FileSystemPaths.patchedApp.path

        _ = try? CommandRunner.run("/usr/bin/xattr", ["-d", "com.apple.quarantine", appPath])
        _ = try? CommandRunner.run("/usr/bin/xattr", ["-cr", appPath])

        let activeApp = FileSystemPaths.activeApp
        if activeApp == .gemini || activeApp == .antigravityIDE {
            let executablePath = FileSystemPaths.patchedApp
                .appendingPathComponent("Contents/MacOS/\(activeApp.executableName)").path
            _ = try? CommandRunner.run("/usr/bin/xattr", ["-cr", executablePath])
            _ = try? CommandRunner.run("/bin/chmod", ["+x", executablePath])
        }
    }

    func launchOriginalApp() async throws {
        let config = NSWorkspace.OpenConfiguration()
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "DYLD_INSERT_LIBRARIES")
        env.removeValue(forKey: "ANTIGRAVITY_CONFIG")
        config.environment = env
        config.createsNewApplicationInstance = true
        config.promptsUserIfNeeded = false

        let app = try await NSWorkspace.shared.openApplication(
            at: FileSystemPaths.targetApp,
            configuration: config
        )
        self.activeAppPID = app.processIdentifier
    }

    func stopManagedPatchedApp() {
        if FileSystemPaths.activeApp.targetType == .cliBinary {
            stopCLIProcesses()
            return
        }

        let allRunning = allRunningPatchedProcesses()
        guard !allRunning.isEmpty else {
            activeAppPID = nil
            return
        }

        // 1. 优雅退出主程序
        if let bundleID = patchedBundleIdentifier() {
            requestGracefulQuit(bundleIdentifier: bundleID)
        }

        // 2. terminate 主程序
        for app in allRunning {
            _ = app.terminate()
        }

        // 3. 等待 1.5 秒让进程自然退出
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline {
            if allRunningPatchedProcesses().isEmpty {
                activeAppPID = nil
                return
            }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }

        // 4. 强制终止主程序及其进程组
        let remaining = allRunningPatchedProcesses()
        for app in remaining {
            let pid = app.processIdentifier
            // 杀掉整个进程组（Electron helpers 通常在同一个进程组）
            kill(-pid, SIGTERM)
        }

        // 5. 再等 0.5 秒
        var retry = allRunningPatchedProcesses()
        let forceDeadline = Date().addingTimeInterval(0.5)
        while Date() < forceDeadline {
            retry = allRunningPatchedProcesses()
            if retry.isEmpty {
                activeAppPID = nil
                return
            }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }

        // 6. 最后手段：SIGKILL 整个进程组 + helper bundle 清理
        for app in retry {
            kill(-app.processIdentifier, SIGKILL)
            _ = app.forceTerminate()
        }

        // 7. 清理所有 helper bundle ID 的残留进程
        terminateHelperProcesses()

        activeAppPID = nil
    }

    func isPatchedAppRunning() -> Bool {
        if FileSystemPaths.activeApp.targetType == .cliBinary {
            return isCLIProcessRunning()
        }
        return !allRunningPatchedProcesses().isEmpty
    }

    /// 当用户切换目标 app 时，清除上一个 app 的运行状态
    func resetForTargetChange() {
        activeAppPID = nil
    }

    func runtimeEnvironmentDescription() -> [String: String] {
        return [
            "DYLD_INSERT_LIBRARIES": FileSystemPaths.patchedApp
                .appendingPathComponent("Contents/Resources/libAntigravityTun.dylib").path,
            "ANTIGRAVITY_CONFIG": FileSystemPaths.userProxyConfigFile.path
        ]
    }

    /// 查找所有与 patched app 相关的运行进程（主程序 + helpers）
    private func allRunningPatchedProcesses() -> [NSRunningApplication] {
        let patchedPath = FileSystemPaths.patchedApp.standardizedFileURL.path

        var results: [NSRunningApplication] = []

        // 通过 bundle ID 查找主程序
        if let bundleID = patchedBundleIdentifier() {
            let matching = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            for app in matching {
                if let bundlePath = app.bundleURL?.standardizedFileURL.path {
                    if bundlePath == patchedPath {
                        results.append(app)
                    }
                }
            }
        }

        // 通过 activeAppPID 兜底（仅当 PID 对应的进程 bundle path 匹配当前 patched app）
        if results.isEmpty, let pid = activeAppPID,
           let app = NSRunningApplication(processIdentifier: pid) {
            if let bundlePath = app.bundleURL?.standardizedFileURL.path,
               bundlePath == patchedPath {
                results.append(app)
            }
        }

        // 查找 patched app 内部的 helper 进程（bundleURL 以 patchedPath 为前缀）
        for helperBundleID in FileSystemPaths.activeApp.helperBundleIdentifiers {
            let helpers = NSRunningApplication.runningApplications(withBundleIdentifier: helperBundleID)
            for helper in helpers {
                if let bundlePath = helper.bundleURL?.standardizedFileURL.path,
                   bundlePath.hasPrefix(patchedPath + "/") {
                    results.append(helper)
                }
            }
        }

        return results
    }

    /// 终止所有 helper bundle ID 对应的残留进程
    private func terminateHelperProcesses() {
        for helperBundleID in FileSystemPaths.activeApp.helperBundleIdentifiers {
            let helpers = NSRunningApplication.runningApplications(withBundleIdentifier: helperBundleID)
            for helper in helpers {
                _ = helper.forceTerminate()
            }
        }
    }

    private func patchedBundleIdentifier() -> String? {
        let infoURL = FileSystemPaths.patchedApp.appendingPathComponent("Contents/Info.plist")
        let dict = NSDictionary(contentsOf: infoURL) as? [String: Any]
        return dict?["CFBundleIdentifier"] as? String
    }

    private func requestGracefulQuit(bundleIdentifier: String) {
        let script = "tell application id \"\(bundleIdentifier)\" to quit"
        // osascript waits for the app to answer the quit request; an app that hangs would
        // stall the whole stop flow. The cap leaves the force-kill to the caller.
        _ = CommandRunner.captureIfAvailable("/usr/bin/osascript", ["-e", script], timeout: 15)
    }

    // MARK: - CLI process management

    private func launchCLISmokeTest(settings: AppSettings? = nil) async throws -> String {
        stopCLIProcesses()

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                var env = ProcessInfo.processInfo.environment
                env.removeValue(forKey: "DYLD_INSERT_LIBRARIES")
                env.removeValue(forKey: "ANTIGRAVITY_CONFIG")

                // Through CommandRunner: a failing CLI can print a whole stderr stack, more
                // than a pipe holds, and the 60s cap keeps a hung CLI from stalling the test.
                do {
                    let result = try CommandRunner.capture(
                        FileSystemPaths.patchedCLIWrapper.path,
                        FileSystemPaths.activeApp.cliVersionArgs,
                        timeout: 60,
                        environment: env
                    )
                    let output = (result.stdout + result.stderr).trimmingCharacters(in: .whitespacesAndNewlines)

                    if result.status == 0 {
                        continuation.resume(returning: output)
                    } else {
                        continuation.resume(throwing: LaunchError.cliSmokeTestFailed(output))
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func stopCLIProcesses() {
        let activeApp = FileSystemPaths.activeApp
        let processNames = [activeApp.cliRealBinaryName, activeApp.executableName]
        for name in processNames {
            do {
                let result = try CommandRunner.run("/usr/bin/pgrep", ["-f", name])
                let pids = result.stdout
                    .split(separator: "\n")
                    .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
                for pid in pids {
                    if pid == getpid() { continue }
                    kill(pid, SIGTERM)
                }
            } catch {
                // pgrep returns non-zero when no matches — expected
            }
        }
        // Brief wait then force kill
        Thread.sleep(forTimeInterval: 0.5)
        for name in processNames {
            do {
                let result = try CommandRunner.run("/usr/bin/pgrep", ["-f", name])
                let pids = result.stdout
                    .split(separator: "\n")
                    .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
                for pid in pids {
                    if pid == getpid() { continue }
                    kill(pid, SIGKILL)
                }
            } catch { }
        }
        activeAppPID = nil
    }

    private func isCLIProcessRunning() -> Bool {
        do {
            let result = try CommandRunner.run("/usr/bin/pgrep", ["-f", FileSystemPaths.activeApp.cliRealBinaryName])
            return !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } catch {
            return false
        }
    }
}
