import Foundation

/// Two-layer protected/warn list of files and folders that ALWAYS require explicit one-time
/// confirmation before editing or writing (`forcePrompt = true`), even when Auto-edit mode or
/// a broad project allowlist rule (`src/**`, `docs/**`) is enabled.
///
/// Layer 1: Built-in security and configuration defaults (assistant rules, CI workflows,
///          package manifests, lockfiles, containers, build scripts).
/// Layer 2: User-defined per-project protected paths stored outside the working folder
///          in `<workspace.stateDirectory>/permissions.json` (`0600`).
enum ProtectedPaths {
    struct Match: Equatable, Sendable {
        let pattern: String
        let reason: String
        let isBuiltIn: Bool
    }

    struct BuiltInRule: Equatable, Sendable {
        let pattern: String
        let reason: String
    }

    /// Built-in files and folders that always ask for one-time confirmation.
    static let builtInRules: [BuiltInRule] = [
        // Assistant instructions and custom commands (blocks silent prompt-injection self-modification).
        .init(pattern: "AGENTS.md", reason: "Workspace assistant instructions"),
        .init(pattern: "agents.md", reason: "Workspace assistant instructions"),
        .init(pattern: "CLAUDE.md", reason: "Workspace assistant instructions"),
        .init(pattern: ".desertant/**", reason: "Custom Desert Ant commands and workspace settings"),
        // CI/CD and release pipelines.
        .init(pattern: ".github/workflows/**", reason: "CI/CD workflow configuration"),
        .init(pattern: ".gitlab-ci.yml", reason: "CI/CD workflow configuration"),
        .init(pattern: "Jenkinsfile", reason: "CI/CD workflow configuration"),
        // Package manifests and dependency lockfiles.
        .init(pattern: "Package.swift", reason: "Swift package manifest"),
        .init(pattern: "Package.resolved", reason: "Swift dependency lockfile"),
        .init(pattern: "package.json", reason: "Node package manifest and scripts"),
        .init(pattern: "package-lock.json", reason: "Node dependency lockfile"),
        .init(pattern: "pnpm-lock.yaml", reason: "Node dependency lockfile"),
        .init(pattern: "yarn.lock", reason: "Node dependency lockfile"),
        .init(pattern: "Cargo.toml", reason: "Rust package manifest"),
        .init(pattern: "Cargo.lock", reason: "Rust dependency lockfile"),
        .init(pattern: "pyproject.toml", reason: "Python project configuration"),
        .init(pattern: "poetry.lock", reason: "Python dependency lockfile"),
        .init(pattern: "go.mod", reason: "Go module manifest"),
        .init(pattern: "go.sum", reason: "Go dependency checksums"),
        .init(pattern: "Gemfile", reason: "Ruby dependency manifest"),
        .init(pattern: "Gemfile.lock", reason: "Ruby dependency lockfile"),
        // Build, container, and platform entitlements.
        .init(pattern: "Dockerfile", reason: "Container build file"),
        .init(pattern: "Dockerfile.*", reason: "Container build file"),
        .init(pattern: "docker-compose*.yml", reason: "Container orchestration file"),
        .init(pattern: "docker-compose*.yaml", reason: "Container orchestration file"),
        .init(pattern: "Makefile", reason: "Build automation script"),
        .init(pattern: "**/*.entitlements", reason: "App security entitlements"),
        .init(pattern: "*.entitlements", reason: "App security entitlements"),
        .init(pattern: ".obsidian/**", reason: "Obsidian vault configuration"),
    ]

    /// Normalizes a user-supplied protected path pattern (`chapters/final/` -> `chapters/final/**`).
    static func normalizePattern(_ raw: String) throws -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while s.hasPrefix("./") { s = String(s.dropFirst(2)) }
        while s.hasPrefix("/") { s = String(s.dropFirst()) }
        guard !s.isEmpty else {
            throw PermissionStore.ParseError.invalidPattern(
                "Specify a file or folder pattern to protect, such as pricing.md or chapters/final/**."
            )
        }
        if s.split(separator: "/").contains("..") {
            throw PermissionStore.ParseError.invalidPattern(
                "Protected patterns stay inside the working folder (cannot contain '..')."
            )
        }
        if s.hasSuffix("/") {
            s += "**"
        }
        return s
    }

    /// Checks whether `relativePath` matches any user-configured or built-in protected path rule.
    static func match(
        relativePath rawPath: String,
        userPatterns: [String]
    ) -> Match? {
        var clean = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while clean.hasPrefix("./") { clean = String(clean.dropFirst(2)) }
        while clean.hasPrefix("/") { clean = String(clean.dropFirst()) }
        guard !clean.isEmpty else { return nil }
        let cleanLower = clean.lowercased()

        // User-configured project protected paths take priority so their exact pattern is shown.
        for pattern in userPatterns {
            let p = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\\", with: "/")
            guard !p.isEmpty else { continue }
            if PermissionStore.globMatch(pattern: p, text: clean, pathAware: true)
                || PermissionStore.globMatch(pattern: p.lowercased(), text: cleanLower, pathAware: true) {
                return Match(
                    pattern: p,
                    reason: "Protected path in project settings (\(p))",
                    isBuiltIn: false
                )
            }
        }

        // Built-in security and config defaults.
        for rule in builtInRules {
            if PermissionStore.globMatch(pattern: rule.pattern.lowercased(), text: cleanLower, pathAware: true) {
                return Match(
                    pattern: rule.pattern,
                    reason: rule.reason,
                    isBuiltIn: true
                )
            }
        }
        return nil
    }

    static func warningLine(for match: Match, relativePath: String) -> String {
        "Protected path (\(match.reason)): '\(relativePath)' always asks for explicit confirmation."
    }
}
