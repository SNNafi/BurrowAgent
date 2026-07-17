//
//  PathValidator.swift
//  BurrowAgent
//
//  Enforces SPEC §5.5: every command path must resolve strictly inside the
//  app container; top-level system directories and the mailbox itself are
//  protected. Validation is lexical — symlinks are never followed.
//

import Foundation
#if canImport(BurrowAgentProtocol)
import BurrowAgentProtocol   // SPM: separate module; CocoaPods: same module, no import
#endif

enum PathValidationError: Error, Equatable {
    case invalid(String)
    case protected(String)

    var agentCode: AgentErrorCode {
        switch self {
        case .invalid: return .invalidPath
        case .protected: return .protectedPath
        }
    }

    var message: String {
        switch self {
        case .invalid(let path): return "Invalid path: \(path)"
        case .protected(let path): return "Refusing to modify protected path: \(path)"
        }
    }
}

struct PathValidator {
    /// The app container root (NSHomeDirectory() in production).
    let containerRoot: URL

    private static let protectedTopLevel: Set<String> = ["Documents", "Library", "SystemData", "tmp"]
    private static let mailboxPrefix = ["tmp", ".burrow"]

    /// Resolves a container-relative path for a *mutating* operation.
    /// `allowStaging` permits paths inside tmp/.burrow/staging (atomic-replace sources).
    func resolve(_ relativePath: String, allowStaging: Bool = false) -> Result<URL, PathValidationError> {
        // Reject absolute paths, empties, and anything that lexically escapes.
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/") else {
            return .failure(.invalid(relativePath))
        }

        guard case .success(let components) = normalize(relativePath) else {
            return .failure(.invalid(relativePath))
        }

        // The container root itself is never a valid operand.
        guard !components.isEmpty else { return .failure(.invalid(relativePath)) }

        // Top-level system directories can't be deleted/moved wholesale.
        if components.count == 1, Self.protectedTopLevel.contains(components[0]) {
            return .failure(.protected(relativePath))
        }

        // The mailbox is off limits, except staged files when explicitly allowed.
        if isMailboxPath(components) {
            let isStagingEntry = components.count > 2 && components[2] == "staging"
            if !(allowStaging && isStagingEntry) {
                return .failure(.protected(relativePath))
            }
        }

        return .success(url(for: components))
    }

    /// Resolves a path for a *read-only* operation (watching). Unlike mutate
    /// resolution: "" (container root) and top-level system directories are
    /// legitimate targets. Escapes and the mailbox remain off limits.
    func resolveForRead(_ relativePath: String) -> Result<URL, PathValidationError> {
        guard !relativePath.hasPrefix("/") else {
            return .failure(.invalid(relativePath))
        }
        guard case .success(let components) = normalize(relativePath) else {
            return .failure(.invalid(relativePath))
        }
        if isMailboxPath(components) {
            return .failure(.protected(relativePath))
        }
        return .success(url(for: components))
    }

    // MARK: - Shared plumbing

    /// Lexical normalization (never touches the filesystem, never follows
    /// symlinks). Failure = the path escapes the container.
    private func normalize(_ relativePath: String) -> Result<[String], PathValidationError> {
        var components: [String] = []
        for component in relativePath.split(separator: "/", omittingEmptySubsequences: true).map(String.init) {
            switch component {
            case ".":
                continue
            case "..":
                guard !components.isEmpty else { return .failure(.invalid(relativePath)) }
                components.removeLast()
            default:
                components.append(component)
            }
        }
        return .success(components)
    }

    private func isMailboxPath(_ components: [String]) -> Bool {
        components.count >= Self.mailboxPrefix.count
            && Array(components.prefix(Self.mailboxPrefix.count)) == Self.mailboxPrefix
    }

    private func url(for components: [String]) -> URL {
        var url = containerRoot
        for component in components {
            url.appendPathComponent(component)
        }
        return url
    }
}
