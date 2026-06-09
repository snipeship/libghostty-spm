//
//  TerminalController+Surface.swift
//  libghostty-spm
//

import Foundation
import GhosttyKit

extension TerminalController {
    /// Creates a new Ghostty surface with the given configuration.
    ///
    /// The `platformSetup` closure lets the caller fill in
    /// platform-specific fields (`platform_tag`, `platform`, `scale_factor`)
    /// on the raw surface config struct before the surface is created.
    func createSurface(
        bridge: TerminalCallbackBridge,
        configuration: TerminalSurfaceOptions,
        platformSetup: (inout ghostty_surface_config_s) -> Void
    ) -> ghostty_surface_t? {
        guard let app else { return nil }

        var surfaceConfig = ghostty_surface_config_new()
        surfaceConfig.userdata = Unmanaged.passUnretained(bridge).toOpaque()
        surfaceConfig.context = configuration.context.ghosttyValue
        configureBackend(&surfaceConfig, from: configuration)

        if let fontSize = configuration.fontSize {
            surfaceConfig.font_size = fontSize
        }

        return finalizeSurface(
            app: app,
            bridge: bridge,
            configuration: configuration,
            config: &surfaceConfig,
            workingDirectory: configuration.workingDirectory,
            platformSetup: platformSetup
        )
    }

    func retain(_ bridge: TerminalCallbackBridge) {
        retainedBridges.append(bridge)
    }

    func remove(_ bridge: TerminalCallbackBridge) {
        retainedBridges.removeAll { $0 === bridge }
    }

    var retainedBridgeCount: Int {
        retainedBridges.count
    }

    private func configureBackend(
        _ config: inout ghostty_surface_config_s,
        from options: TerminalSurfaceOptions
    ) {
        guard case let .inMemory(session) = options.backend else {
            config.backend = GHOSTTY_SURFACE_IO_BACKEND_EXEC
            return
        }

        config.backend = GHOSTTY_SURFACE_IO_BACKEND_HOST_MANAGED
        config.receive_userdata = Unmanaged.passUnretained(session).toOpaque()
        config.receive_buffer = InMemoryTerminalSession.receiveBufferCallback
        config.receive_resize = InMemoryTerminalSession.receiveResizeCallback
    }

    private func finalizeSurface(
        app: ghostty_app_t,
        bridge: TerminalCallbackBridge,
        configuration: TerminalSurfaceOptions,
        config: inout ghostty_surface_config_s,
        workingDirectory: String?,
        platformSetup: (inout ghostty_surface_config_s) -> Void
    ) -> ghostty_surface_t? {
        return withExecConfiguration(configuration.execConfiguration, config: &config) { config in
            guard let workingDirectory else {
                return buildSurface(
                    app: app,
                    bridge: bridge,
                    configuration: configuration,
                    config: &config,
                    platformSetup: platformSetup
                )
            }

            return workingDirectory.withCString { ptr in
                config.working_directory = ptr
                return buildSurface(
                    app: app,
                    bridge: bridge,
                    configuration: configuration,
                    config: &config,
                    platformSetup: platformSetup
                )
            }
        }
    }

    private func withExecConfiguration(
        _ execConfiguration: TerminalExecConfiguration?,
        config: inout ghostty_surface_config_s,
        body: (inout ghostty_surface_config_s) -> ghostty_surface_t?
    ) -> ghostty_surface_t? {
        guard let execConfiguration else {
            return body(&config)
        }

        var allocations: [UnsafeMutablePointer<CChar>] = []
        var envStorage: UnsafeMutableBufferPointer<ghostty_env_var_s>?
        defer {
            envStorage?.deallocate()
            allocations.forEach { free($0) }
        }

        if let command = execConfiguration.command {
            let pointer = strdup(command)
            allocations.append(pointer!)
            config.command = UnsafePointer(pointer)
        }
        if let initialInput = execConfiguration.initialInput {
            let pointer = strdup(initialInput)
            allocations.append(pointer!)
            config.initial_input = UnsafePointer(pointer)
        }
        config.wait_after_command = execConfiguration.waitAfterCommand

        let environment = execConfiguration.environment
            .sorted { $0.key < $1.key }
            .filter { !$0.key.isEmpty }
        if !environment.isEmpty {
            let buffer = UnsafeMutableBufferPointer<ghostty_env_var_s>.allocate(
                capacity: environment.count
            )
            for (index, pair) in environment.enumerated() {
                let key = strdup(pair.key)
                let value = strdup(pair.value)
                allocations.append(key!)
                allocations.append(value!)
                buffer[index] = ghostty_env_var_s(
                    key: UnsafePointer(key),
                    value: UnsafePointer(value)
                )
            }
            envStorage = buffer
            config.env_vars = buffer.baseAddress
            config.env_var_count = environment.count
        }

        return body(&config)
    }

    private func buildSurface(
        app: ghostty_app_t,
        bridge: TerminalCallbackBridge,
        configuration: TerminalSurfaceOptions,
        config: inout ghostty_surface_config_s,
        platformSetup: (inout ghostty_surface_config_s) -> Void
    ) -> ghostty_surface_t? {
        platformSetup(&config)
        guard let surface = ghostty_surface_new(app, &config) else {
            return nil
        }

        retain(bridge)

        if case let .inMemory(session) = configuration.backend {
            session.setSurface(surface)
        }

        return surface
    }
}
