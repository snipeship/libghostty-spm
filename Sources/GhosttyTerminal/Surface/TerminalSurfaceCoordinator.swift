//
//  TerminalSurfaceCoordinator.swift
//  libghostty-spm
//
//  Created by Lakr233 on 2026/3/16.
//

import Foundation
import GhosttyKit

/// Shared terminal state and logic used by both UIKit and AppKit views.
///
/// Platform views own a `TerminalSurfaceCoordinator` instance and set
/// platform-specific hooks via closures. The core handles surface lifecycle
/// and metrics synchronization.
///
/// Rendering is owned by libghostty, matching upstream Ghostty.app: each
/// surface runs its own renderer thread, and the IOSurfaceLayer that ghostty
/// installs as the view's layer redraws synchronously from the CA display
/// callback whenever its bounds change (`needsDisplayOnBoundsChange`). The
/// embedder never calls `ghostty_surface_draw`; "please repaint" signals
/// (render/config-change actions, visibility restore) reduce to
/// `ghostty_surface_refresh`, a renderer-thread wakeup.
@MainActor
final class TerminalSurfaceCoordinator {
    weak var delegate: (any TerminalSurfaceViewDelegate)? {
        didSet { bridge.delegate = delegate }
    }

    var controller: TerminalController? {
        didSet {
            guard controller !== oldValue else { return }
            rebuildIfReady(removingBridgeFrom: oldValue)
        }
    }

    var configuration: TerminalSurfaceOptions = .init() {
        didSet {
            guard !configuration.isEquivalent(to: oldValue) else { return }
            rebuildIfReady()
        }
    }

    var surface: TerminalSurface?
    let bridge = TerminalCallbackBridge()

    // MARK: - Platform Hooks

    var isAttached: () -> Bool = { false }
    var scaleFactor: () -> Double = { 2.0 }
    var viewSize: () -> (width: Double, height: Double) = { (0, 0) }
    var platformSetup: ((inout ghostty_surface_config_s) -> Void)?
    var onMetricsUpdate: (() -> Void)?
    var onCellSizeDidChange: (() -> Void)?

    private var lastMetrics: TerminalViewportMetrics?
    private var isDisplayVisible = true
    private var isApplicationActive = true
    private var isWindowOccluded = false
    private var isViewAttached = true
    /// The last pixel size + scale actually sent to ghostty. AppKit calls both
    /// `setFrameSize` and `layout` per resize (and layout passes run with an
    /// unchanged size during sibling animations); without this, every pass
    /// repeated `ghostty_surface_set_size` + the grid query + delegate fan-out.
    private var lastSyncedSurfaceSize: (width: UInt32, height: UInt32, scale: Double)?

    init() {
        bridge.onCellSizeChange = { [weak self] width, height in
            self?.handleCellSizeChange(width: width, height: height)
        }
        // Core-driven repaint requests (GHOSTTY_ACTION_RENDER /
        // CONFIG_CHANGE) wake the surface's renderer thread; they must not
        // force a synchronous main-thread draw.
        bridge.onRenderRequest = { [weak self] in
            self?.surface?.refresh()
        }
    }

    // MARK: - Surface Lifecycle

    func rebuildIfReady(removingBridgeFrom previousController: TerminalController? = nil) {
        tearDownSurface(removingBridgeFrom: previousController ?? controller)
        guard let controller else {
            TerminalDebugLog.log(.lifecycle, "surface rebuild skipped: missing controller")
            return
        }
        guard isAttached() else {
            TerminalDebugLog.log(.lifecycle, "surface rebuild skipped: view detached")
            return
        }
        guard hasValidViewSize else {
            let size = viewSize()
            TerminalDebugLog.log(
                .lifecycle,
                "surface rebuild skipped: invalid view size=\(String(format: "%.2f", size.width))x\(String(format: "%.2f", size.height))"
            )
            return
        }

        let scale = scaleFactor()
        TerminalDebugLog.log(
            .lifecycle,
            "surface rebuild scale=\(String(format: "%.2f", scale)) \(configuration.debugSummary)"
        )
        let rawSurface = controller.createSurface(
            bridge: bridge,
            configuration: configuration,
            platformSetup: { [self] config in
                platformSetup?(&config)
                config.scale_factor = scale
            }
        )
        guard let rawSurface else {
            TerminalDebugLog.log(.lifecycle, "surface rebuild failed")
            return
        }

        bridge.rawSurface = rawSurface
        let newSurface = TerminalSurface(rawSurface)
        surface = newSurface
        newSurface.setOcclusion(effectiveSurfaceVisible)
        TerminalDebugLog.log(.lifecycle, "surface rebuild succeeded")
        (delegate as? any TerminalSurfaceLifecycleDelegate)?
            .terminalDidAttachSurface(newSurface)
        synchronizeMetrics()
        newSurface.refresh()
    }

    // MARK: - Metrics

    func synchronizeMetrics() {
        guard let surface else {
            TerminalDebugLog.log(.metrics, "synchronizeMetrics skipped: missing surface")
            return
        }

        let scale = scaleFactor()
        let size = viewSize()
        guard size.width > 0, size.height > 0 else {
            TerminalDebugLog.log(
                .metrics,
                "synchronizeMetrics skipped: invalid view size=\(String(format: "%.2f", size.width))x\(String(format: "%.2f", size.height))"
            )
            return
        }

        let pixelWidth = UInt32((size.width * scale).rounded(.down))
        let pixelHeight = UInt32((size.height * scale).rounded(.down))
        guard pixelWidth > 0, pixelHeight > 0 else {
            TerminalDebugLog.log(
                .metrics,
                "synchronizeMetrics skipped: invalid pixel size=\(pixelWidth)x\(pixelHeight)"
            )
            return
        }

        if let last = lastSyncedSurfaceSize,
           last.width == pixelWidth, last.height == pixelHeight, last.scale == scale {
            TerminalDebugLog.log(.metrics, "sync skipped: surface size unchanged")
            return
        }

        TerminalDebugLog.log(
            .metrics,
            "sync view=\(String(format: "%.2f", size.width))x\(String(format: "%.2f", size.height)) scale=\(String(format: "%.2f", scale)) pixels=\(pixelWidth)x\(pixelHeight)"
        )

        // Upstream parity: the content scale is pushed only when it actually
        // changes (backing-store/screen transitions), never per size change.
        if lastSyncedSurfaceSize?.scale != scale {
            surface.setContentScale(x: scale, y: scale)
        }
        surface.setSize(width: pixelWidth, height: pixelHeight)
        lastSyncedSurfaceSize = (pixelWidth, pixelHeight, scale)
        TerminalSurfaceCoordinator.surfaceResizeObserver?(.synced)

        guard let surfaceSize = surface.size(),
              surfaceSize.columns > 0, surfaceSize.rows > 0
        else {
            TerminalDebugLog.log(.metrics, "sync missing grid metrics after resize")
            onMetricsUpdate?()
            return
        }

        let metrics = TerminalViewportMetrics(surfaceSize: surfaceSize, scale: scale)
        guard metrics != lastMetrics else {
            TerminalDebugLog.log(
                .metrics,
                "sync unchanged \(metrics.debugSummary)"
            )
            onMetricsUpdate?()
            return
        }

        lastMetrics = metrics
        TerminalDebugLog.log(.metrics, "sync updated \(metrics.debugSummary)")
        configuration.inMemorySession?.updateViewport(surfaceSize)
        if let delegate = delegate as? any TerminalSurfaceGridResizeDelegate {
            delegate.terminalDidResize(surfaceSize)
        } else if let delegate = delegate as? any TerminalSurfaceResizeDelegate {
            delegate.terminalDidResize(
                columns: Int(surfaceSize.columns),
                rows: Int(surfaceSize.rows)
            )
        }
        onMetricsUpdate?()
    }

    /// Host-installable probe counting real (non-deduped) surface size syncs.
    /// Set once at startup (e.g. by a benchmarking harness); nil in production.
    nonisolated(unsafe) static var surfaceResizeObserver: ((SurfaceResizeEvent) -> Void)?

    enum SurfaceResizeEvent {
        case synced
    }

    func fitToSize() {
        if surface == nil {
            rebuildIfReady()
        } else {
            synchronizeMetrics()
        }
    }

    // MARK: - Visibility

    func setDisplayVisible(_ visible: Bool) {
        guard isDisplayVisible != visible else { return }
        isDisplayVisible = visible
        applyOcclusion(repaintOnReveal: true)
    }

    func setApplicationActive(_ active: Bool) {
        guard isApplicationActive != active else { return }
        isApplicationActive = active
        if active {
            synchronizeMetrics()
        }
        applyOcclusion(repaintOnReveal: true)
    }

    func setWindowOccluded(_ occluded: Bool) {
        guard isWindowOccluded != occluded else { return }
        isWindowOccluded = occluded
        applyOcclusion(repaintOnReveal: true)
    }

    /// A view detached from the hierarchy (warm cached tile, focus-mode
    /// sibling) still owns its layer; without this the renderer keeps
    /// drawing frames into a layer nobody composites.
    func setViewAttached(_ attached: Bool) {
        guard isViewAttached != attached else { return }
        isViewAttached = attached
        applyOcclusion(repaintOnReveal: true)
    }

    /// Pushes the effective visibility into ghostty. Occlusion only pauses
    /// ghostty's renderer; the app mailbox keeps draining on wakeups so core
    /// threads are never blocked behind a hidden surface (a suppressed,
    /// full mailbox would stall PTY/IO threads or deadlock host-managed
    /// output fed from the main thread).
    private func applyOcclusion(repaintOnReveal: Bool) {
        surface?.setOcclusion(effectiveSurfaceVisible)
        if repaintOnReveal, effectiveSurfaceVisible {
            surface?.refresh()
        }
    }

    // MARK: - Focus

    func setFocus(_ focused: Bool) {
        TerminalDebugLog.log(.lifecycle, "focus=\(focused)")
        surface?.setFocus(focused)
        (delegate as? any TerminalSurfaceFocusDelegate)?
            .terminalDidChangeFocus(focused)
    }

    // MARK: - Cleanup

    func freeSurface() {
        TerminalDebugLog.log(.lifecycle, "free surface")
        tearDownSurface(removingBridgeFrom: controller)
    }

    deinit {
        // `@MainActor` classes have a nonisolated deinit by default, but
        // `tearDownSurface` calls methods on other main-actor types (surface,
        // bridge, controller). We rely on deinit running synchronously with
        // exclusive access; assume main-actor isolation so teardown can run
        // inline without crossing isolation.
        MainActor.assumeIsolated {
            tearDownSurface(removingBridgeFrom: controller)
        }
    }

    private func tearDownSurface(removingBridgeFrom controller: TerminalController?) {
        TerminalDebugLog.log(.lifecycle, "tear down surface")
        if let session = configuration.inMemorySession {
            session.clearSurface(ifMatches: surface?.rawValue)
        }
        bridge.rawSurface = nil
        let hadSurface = surface != nil
        surface?.setFocus(false)
        surface?.free()
        surface = nil
        lastMetrics = nil
        lastSyncedSurfaceSize = nil
        controller?.remove(bridge)
        if hadSurface {
            (delegate as? any TerminalSurfaceLifecycleDelegate)?
                .terminalDidDetachSurface()
        }
    }

    private func handleCellSizeChange(width: UInt32, height: UInt32) {
        TerminalDebugLog.log(
            .metrics,
            "cell size changed width=\(width) height=\(height)"
        )
        // The grid metrics changed without the pixel size moving (e.g. a font
        // change) — invalidate the size dedupe so the sync re-queries.
        lastSyncedSurfaceSize = nil
        synchronizeMetrics()
        surface?.refresh()
        onCellSizeDidChange?()
    }

    private var effectiveSurfaceVisible: Bool {
        isDisplayVisible && isApplicationActive && !isWindowOccluded && isViewAttached
    }

    private var hasValidViewSize: Bool {
        let size = viewSize()
        return size.width > 0 && size.height > 0
    }
}
