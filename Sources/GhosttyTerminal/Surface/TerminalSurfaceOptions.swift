//
//  TerminalSurfaceOptions.swift
//  libghostty-spm
//
//  Created by Lakr233 on 2026/3/16.
//

import GhosttyKit

public struct TerminalExecConfiguration: Sendable, Hashable {
    public var command: String?
    public var environment: [String: String]
    public var initialInput: String?
    public var waitAfterCommand: Bool

    public init(
        command: String? = nil,
        environment: [String: String] = [:],
        initialInput: String? = nil,
        waitAfterCommand: Bool = false
    ) {
        self.command = command
        self.environment = environment
        self.initialInput = initialInput
        self.waitAfterCommand = waitAfterCommand
    }
}

public struct TerminalSurfaceOptions: Sendable {
    public var backend: TerminalSessionBackend
    public var fontSize: Float?
    public var workingDirectory: String?
    public var context: TerminalSurfaceContext
    public var execConfiguration: TerminalExecConfiguration?

    public init(
        backend: TerminalSessionBackend = .exec,
        fontSize: Float? = nil,
        workingDirectory: String? = nil,
        context: TerminalSurfaceContext = .window,
        execConfiguration: TerminalExecConfiguration? = nil
    ) {
        self.backend = backend
        self.fontSize = fontSize
        self.workingDirectory = workingDirectory
        self.context = context
        self.execConfiguration = execConfiguration
    }

    func isEquivalent(to other: TerminalSurfaceOptions) -> Bool {
        fontSize == other.fontSize
            && workingDirectory == other.workingDirectory
            && context == other.context
            && execConfiguration == other.execConfiguration
            && backend.isEquivalent(to: other.backend)
    }

    var inMemorySession: InMemoryTerminalSession? {
        guard case let .inMemory(session) = backend else { return nil }
        return session
    }
}
