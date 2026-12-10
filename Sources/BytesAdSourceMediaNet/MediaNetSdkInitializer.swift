import Foundation
import os
import MediaNetAdSDK
import MediaNetRendererAdSDK
import GoogleMobileAds

/// Brings up the Media.net stack, the renderer plugin
/// (`MNRPluginRenderer.initialize`) and the Ad SDK
/// (`MediaNetAdSDKClient.shared.configure(...)`, plus GMA's
/// `MobileAds.shared.start()`), behind a seam that unit tests can mock.
/// Production uses ``DefaultMediaNetSdkInitializer``, a process-wide
/// singleton that coalesces concurrent init requests and runs the real init
/// at most once per process. Tests inject a fake.
///
/// `then` is invoked with `true` once the renderer has registered and the Ad
/// SDK has configured, `false` as soon as either fails. Once a terminal
/// result is known (success or failure), all future `ensureInitialized`
/// calls fire `then` with that result immediately. A failed init is never
/// retried within the process: no ads until the next launch, whether the
/// cause is the host's config (wrong accountID, Info.plist) or a config
/// fetch that failed at launch.
internal protocol MediaNetSdkInitializer {
    func ensureInitialized(
        accountID: String,
        bundleIdentifier: String,
        then: @escaping (Bool) -> Void
    )
}

/// Runs the real init of both legs; ``DefaultMediaNetSdkInitializer`` makes
/// that once per process. Production uses ``DefaultMediaNetSdkInitRunner``;
/// tests inject a fake to drive the state machine deterministically.
internal protocol MediaNetSdkInitRunner {
    func runInit(
        accountID: String,
        bundleIdentifier: String,
        completion: @escaping (Bool) -> Void
    )
}

/// Starts the renderer plugin and the Ad SDK in parallel and reports one
/// result: `true` once the renderer has registered and the Ad SDK has
/// configured, `false` as soon as either fails, without waiting for the
/// other (Android does the same). Without the renderer, bids meant for it
/// would render through Prebid's default renderer, so ads stay off instead.
internal final class DefaultMediaNetSdkInitRunner: MediaNetSdkInitRunner {
    /// Registers the renderer plugin for `customerId` and reports whether it
    /// registered.
    typealias RegisterRenderer = (
        _ customerId: String,
        _ completion: @escaping (_ registered: Bool) -> Void
    ) -> Void
    /// Configures the Ad SDK and reports `true` only if it is ready to serve.
    typealias Configure = (
        _ accountID: String,
        _ bundleIdentifier: String,
        _ completion: @escaping (_ ok: Bool) -> Void
    ) -> Void

    private let registerRenderer: RegisterRenderer
    private let configure: Configure

    /// The defaults call the real SDKs; tests inject fakes.
    init(
        registerRenderer: @escaping RegisterRenderer = DefaultMediaNetSdkInitRunner.registerMediaNetRenderer,
        configure: @escaping Configure = DefaultMediaNetSdkInitRunner.configureMediaNetSdk
    ) {
        self.registerRenderer = registerRenderer
        self.configure = configure
    }

    func runInit(
        accountID: String,
        bundleIdentifier: String,
        completion: @escaping (Bool) -> Void
    ) {
        // Held by both legs' callbacks, so the result still arrives if this
        // runner is released first.
        let outcome = InitOutcome(completion: completion)
        // The renderer's `customerId` is the same Media.net account ID used
        // for the auction.
        registerRenderer(accountID) { registered in
            log.notice("MNRPluginRenderer registered=\(registered, privacy: .public)")
            outcome.record(.renderer, ok: registered)
        }
        configure(accountID, bundleIdentifier) { ok in
            outcome.record(.adSdk, ok: ok)
        }
    }

    /// Registers the Media.net plugin renderer so bids tagged
    /// `rendererName: MediaNetRenderer` render through MNRPluginRenderer.
    /// The renderer answers on the main queue, once per call; a second call
    /// after it registered answers `true` without registering again.
    static func registerMediaNetRenderer(customerId: String, completion: @escaping (Bool) -> Void) {
        #if DEBUG
        MNRPluginRenderer.shared.logLevel = .debug
        #endif
        MNRPluginRenderer.initialize(customerId: customerId, completion: completion)
    }

    static func configureMediaNetSdk(accountID: String, bundleIdentifier: String, completion: @escaping (Bool) -> Void) {
        #if DEBUG
        MediaNetAdSDKClient.shared.logLevel = .debug
        #endif
        MediaNetAdSDKClient.shared.configure(
            accountID: accountID,
            bundleIdentifier: bundleIdentifier
        ) { status, _ in
            if status == .disabled {
                // Media.net's server-side kill switch: serving is off for this
                // account on purpose, nothing is broken. No ads this session;
                // the next launch's configure re-checks the server.
                log.notice("Media.net SDK disabled by kill switch — no ads this session")
            }
            let ready = isReady(status)
            if ready {
                MobileAds.shared.start(completionHandler: nil)
            }
            completion(ready)
        }
    }

    /// Whether the Ad SDK can serve after `configure`: only `.succeeded`.
    /// The kill switch (`.disabled`) and any status added later count as
    /// not ready.
    static func isReady(_ status: MediaNetAdSDKInitializationStatus) -> Bool {
        switch status {
        case .succeeded: return true
        case .failed, .disabled: return false
        @unknown default: return false
        }
    }
}

/// Joins the two legs' answers into one result, reported exactly once.
/// Each leg's first answer counts; later answers are ignored.
private final class InitOutcome {
    enum Leg {
        case renderer
        case adSdk

        var notReadyDescription: String {
            switch self {
            case .renderer: return "renderer plugin not registered"
            case .adSdk: return "Ad SDK not ready"
            }
        }
    }

    private let lock = NSLock()
    private var rendererOk: Bool?
    private var adSdkOk: Bool?
    private var completion: ((Bool) -> Void)?

    init(completion: @escaping (Bool) -> Void) {
        self.completion = completion
    }

    func record(_ leg: Leg, ok: Bool) {
        lock.lock()
        switch leg {
        case .renderer where rendererOk == nil: rendererOk = ok
        case .adSdk where adSdkOk == nil: adSdkOk = ok
        default: break
        }
        let result: Bool?
        if rendererOk == false || adSdkOk == false {
            result = false
        } else if rendererOk == true && adSdkOk == true {
            result = true
        } else {
            result = nil
        }
        let toFire = result == nil ? nil : completion
        if toFire != nil { completion = nil }
        lock.unlock()

        guard let toFire, let result else { return }
        if !result {
            // Only the leg that just answered can be the one not ready: an
            // earlier one would already have reported.
            log.notice("Media.net init: \(leg.notReadyDescription, privacy: .public) — no ads this session")
        }
        toFire(result)
    }
}

/// Default implementation. Thread-safe; the first call kicks off the
/// Media.net init and any concurrent callers queue their callbacks until
/// init finishes. After completion (success or fail), subsequent
/// callers get the cached result without re-init. A failed init is
/// terminal — it never auto-retries.
///
/// Backed by the ``MediaNetSdkInitRunner`` injected at construction so
/// the state machine can be exercised in unit tests without the real
/// wrapper.
internal final class DefaultMediaNetSdkInitializer: MediaNetSdkInitializer {

    private let initRunner: MediaNetSdkInitRunner
    private let lock = NSLock()

    /// `nil` = init not yet finished. `true` = succeeded. `false` = failed.
    private var result: Bool?

    private var started: Bool = false
    private var pending: [(Bool) -> Void] = []

    init(initRunner: MediaNetSdkInitRunner = DefaultMediaNetSdkInitRunner()) {
        self.initRunner = initRunner
    }

    func ensureInitialized(
        accountID: String,
        bundleIdentifier: String,
        then: @escaping (Bool) -> Void
    ) {
        // Fast-path: init finished, cached result.
        lock.lock()
        if let cached = result {
            lock.unlock()
            then(cached)
            return
        }
        pending.append(then)
        let shouldStart = !started
        if shouldStart { started = true }
        lock.unlock()

        guard shouldStart else { return }

        // Synchronous-throw equivalent on iOS is harder (Swift throws are
        // explicit), but a misbehaving wrapper could still e.g. assert.
        // We let any Swift-level exception propagate; the trap will be
        // visible in logs. Init failures from either leg (renderer or
        // wrapper) come through the completion handler as `false`.
        initRunner.runInit(accountID: accountID, bundleIdentifier: bundleIdentifier) { [weak self] ok in
            self?.complete(ok)
        }
    }

    private func complete(_ ok: Bool) {
        var toFire: [(Bool) -> Void] = []
        lock.lock()
        // Terminal: a second complete() (e.g. wrapper fires its listener
        // twice) must not flip the cached result for late callers.
        if result == nil {
            result = ok
            toFire = pending
            pending.removeAll()
        }
        lock.unlock()
        toFire.forEach { $0(ok) }
    }
}

internal enum MediaNetSdkInitializers {
    /// One instance per process; the Media.net wrapper is itself a
    /// process-wide singleton, so init runs at most once.
    static let `default`: MediaNetSdkInitializer = DefaultMediaNetSdkInitializer()
}

private let log = Logger(subsystem: "net.media.bytessdk.adsource.medianet", category: "MediaNetSdkInit")
