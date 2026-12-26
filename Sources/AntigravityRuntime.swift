import Darwin
import Foundation

/// 为 `agy usage --json` 准备 QuotaBar 专用的最小隔离运行环境：
/// - 独立 HOME 与空工作目录，不污染也不修改用户真实 `~/.gemini` 配置。
/// - 写入空的 `mcp_config.json`，清空 `plugins/`、移除 `hooks.json` 与 `settings.json`，避免启动任何 MCP Server、插件或自定义脚本。
/// - 刷新 `last_check.timestamp`，阻止 `agy` 启动后台自动更新子进程。
/// - 仅以符号链接暴露 `Library/Keychains` 并同步 0 字节 `antigravity-unified-session` 标记文件，不复制任何敏感凭证。
struct AntigravityIsolationContext {
    let homeURL: URL
    let workingDirectoryURL: URL
    let isEphemeral: Bool
    fileprivate let lockFD: Int32

    func cleanup() {
        if lockFD >= 0 {
            flock(lockFD, LOCK_UN)
            close(lockFD)
        }
        if isEphemeral {
            try? FileManager.default.removeItem(at: homeURL)
        }
    }
}

enum AntigravityRuntime {
    static let primaryArguments = ["--no-server", "--log-file", "/dev/null", "usage", "--json"]
    static let fallbackArguments = ["usage", "--json"]
    private static let emptyMCPConfig = Data("{\"mcpServers\":{}}\n".utf8)

    static func defaultBaseDirectory(fileManager: FileManager = .default) -> URL {
        if let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first {
            return caches.appendingPathComponent("com.hanzhang.quotabar/agy-runtime", isDirectory: true)
        }
        return URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("com.hanzhang.quotabar/agy-runtime", isDirectory: true)
    }

    static func prepareContext(
        realHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        baseDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> AntigravityIsolationContext {
        let base = baseDirectory ?? defaultBaseDirectory(fileManager: fileManager)
        try createPrivateDirectory(base, fileManager: fileManager)

        let lockURL = base.appendingPathComponent("persistent.lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        let acquiredLock = fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0

        let homeURL: URL
        let isEphemeral: Bool
        let heldFD: Int32
        if acquiredLock {
            homeURL = base.appendingPathComponent("home", isDirectory: true)
            isEphemeral = false
            heldFD = fd
        } else {
            if fd >= 0 { close(fd) }
            homeURL = base.appendingPathComponent("ephemeral-\(UUID().uuidString)", isDirectory: true)
            isEphemeral = true
            heldFD = -1
        }

        do {
            try configureIsolatedHome(homeURL, realHome: realHome, fileManager: fileManager)
            let workURL = homeURL.appendingPathComponent("work", isDirectory: true)
            return AntigravityIsolationContext(
                homeURL: homeURL,
                workingDirectoryURL: workURL,
                isEphemeral: isEphemeral,
                lockFD: heldFD)
        } catch {
            if heldFD >= 0 {
                flock(heldFD, LOCK_UN)
                close(heldFD)
            }
            if isEphemeral {
                try? fileManager.removeItem(at: homeURL)
            }
            throw error
        }
    }

    static func shouldFallbackToBasicArguments(exitCode: Int32, stdout: String, stderr: String) -> Bool {
        guard exitCode != 0 else { return false }
        let combined = (stderr + "\n" + stdout).lowercased()
        return combined.contains("flag provided but not defined")
            || combined.contains("unknown flag")
            || combined.contains("unrecognized flag")
    }

    private static func configureIsolatedHome(
        _ isolatedHome: URL,
        realHome: URL,
        fileManager: FileManager
    ) throws {
        try createPrivateDirectory(isolatedHome, fileManager: fileManager)

        let workDir = isolatedHome.appendingPathComponent("work", isDirectory: true)
        if fileManager.fileExists(atPath: workDir.path) {
            try? fileManager.removeItem(at: workDir)
        }
        try createPrivateDirectory(workDir, fileManager: fileManager)

        let geminiDir = isolatedHome.appendingPathComponent(".gemini", isDirectory: true)
        let configDir = geminiDir.appendingPathComponent("config", isDirectory: true)
        let pluginsDir = configDir.appendingPathComponent("plugins", isDirectory: true)
        let cliDir = geminiDir.appendingPathComponent("antigravity-cli", isDirectory: true)
        let appDir = geminiDir.appendingPathComponent("antigravity", isDirectory: true)
        let libraryDir = isolatedHome.appendingPathComponent("Library", isDirectory: true)
        let xdgConfigDir = isolatedHome.appendingPathComponent(".config", isDirectory: true)
        let xdgCacheDir = isolatedHome.appendingPathComponent(".cache", isDirectory: true)

        for dir in [geminiDir, configDir, pluginsDir, cliDir, appDir, libraryDir, xdgConfigDir, xdgCacheDir] {
            try createPrivateDirectory(dir, fileManager: fileManager)
        }

        // 每次执行前强制写入空 MCP 配置，避免任何配置飘移。
        try writeAtomic(emptyMCPConfig, to: configDir.appendingPathComponent("mcp_config.json"))
        try writeAtomic(emptyMCPConfig, to: appDir.appendingPathComponent("mcp_config.json"))

        // 保证 plugins 目录为空且不存在 hooks.json / settings.json（避免触发外部插件、hook、statusLine/title 脚本）。
        clearDirectoryContents(pluginsDir, fileManager: fileManager)
        removeIfExists(configDir.appendingPathComponent("hooks.json"), fileManager: fileManager)
        removeIfExists(cliDir.appendingPathComponent("settings.json"), fileManager: fileManager)
        clearDirectoryContents(cliDir.appendingPathComponent("log", isDirectory: true), fileManager: fileManager)

        // 刷新 last_check.timestamp，让 agy auto_updater 走 15 分钟快路径跳过，不派生后台更新进程。
        let timestampURL = cliDir.appendingPathComponent("last_check.timestamp")
        if !fileManager.fileExists(atPath: timestampURL.path) {
            fileManager.createFile(atPath: timestampURL.path, contents: Data())
        }
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: timestampURL.path)

        // 仅同步 0 字节统一会话标记，确保 agy 读取与当前桌面/CLI 一致的 Keychain 会话槽位。
        let realUnifiedMarker = realHome.appendingPathComponent(".gemini/antigravity-unified-session")
        let isolatedUnifiedMarker = geminiDir.appendingPathComponent("antigravity-unified-session")
        if fileManager.fileExists(atPath: realUnifiedMarker.path) {
            if !fileManager.fileExists(atPath: isolatedUnifiedMarker.path) {
                fileManager.createFile(
                    atPath: isolatedUnifiedMarker.path,
                    contents: Data(),
                    attributes: [.posixPermissions: 0o600])
            }
        } else {
            removeIfExists(isolatedUnifiedMarker, fileManager: fileManager)
        }

        // 仅软链系统 Keychains 目录（不复制任何凭证文件），让 agy 原生读取登录钥匙串。
        let realKeychains = realHome.appendingPathComponent("Library/Keychains")
        let isolatedKeychains = libraryDir.appendingPathComponent("Keychains")
        if fileManager.fileExists(atPath: realKeychains.path) {
            let existingDestination = try? fileManager.destinationOfSymbolicLink(atPath: isolatedKeychains.path)
            if existingDestination != realKeychains.path {
                removeIfExists(isolatedKeychains, fileManager: fileManager)
                try fileManager.createSymbolicLink(atPath: isolatedKeychains.path, withDestinationPath: realKeychains.path)
            }
        } else {
            removeIfExists(isolatedKeychains, fileManager: fileManager)
        }
    }

    private static func createPrivateDirectory(_ url: URL, fileManager: FileManager) throws {
        try fileManager.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
    }

    private static func writeAtomic(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
    }

    private static func removeIfExists(_ url: URL, fileManager: FileManager) {
        var st = stat()
        if lstat(url.path, &st) == 0 {
            try? fileManager.removeItem(at: url)
        }
    }

    private static func clearDirectoryContents(_ dir: URL, fileManager: FileManager) {
        guard let items = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return
        }
        for item in items {
            try? fileManager.removeItem(at: item)
        }
    }
}
