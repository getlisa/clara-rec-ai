import AVFoundation
import CoreMedia
import MWDATCamera
import MWDATCore
import MWDATInputs
import Observation
import SwiftUI
import os

@MainActor
@Observable
final class GlassesController {

    enum RecordingState: Equatable {
        case idle
        case recording(startedAt: Date)
    }

    /// A known device plus the two properties that decide whether a session can open on it.
    struct DeviceInfo: Identifiable {
        let id: UUID
        let name: String
        let linkState: LinkState
        let compatibility: Compatibility

        var isEligible: Bool {
            linkState == .connected && compatibility == .compatible
        }

        var summary: String {
            let link: String
            switch linkState {
            case .connected: link = "connected"
            case .connecting: link = "connecting"
            case .disconnected: link = "disconnected"
            }
            return "\(link) · \(compatibility.displayString)"
        }
    }

    private(set) var registrationState: RegistrationState = .unavailable
    private(set) var devices: [DeviceIdentifier] = []
    private(set) var deviceInfos: [DeviceInfo] = []
    private(set) var sessionState: DeviceSessionState = .stopped
    private(set) var streamState: StreamState = .stopped
    private(set) var framesPerSecond: Double = 0
    /// Frames actually drawn. Diverging from framesPerSecond means the picture is frozen
    /// while frames still arrive — a rendering fault, not a Bluetooth one.
    private(set) var renderedPerSecond: Double = 0
    private(set) var recordingState: RecordingState = .idle
    private(set) var audioFromGlasses = false
    private(set) var statusMessage: String?
    private(set) var activeDevice: DeviceIdentifier?
    /// Glasses camera permission, granted through the Meta AI app — the iOS equivalent of the
    /// Android build's Wearables permission request.
    private(set) var cameraPermission: PermissionStatus?

    private let wearables = Wearables.shared
    /// One session, shared by the camera and by capture-button listening, so the Live view, a
    /// one-off still and the button never fight over the glasses. Closed once neither needs it.
    private var session: DeviceSession?
    private var sessionOpening: Task<DeviceSession?, Never>?
    private var camera: Camera?
    /// Registration and device-list listeners: app lifetime.
    private var tokens: [any AnyListenerToken] = []
    private var sessionTokens: [any AnyListenerToken] = []
    private var cameraTokens: [any AnyListenerToken] = []
    private var deviceTokens: [any AnyListenerToken] = []

    /// Held for the app's lifetime. A freshly constructed selector reports activeDevice == nil
    /// until it resolves asynchronously, so building one per use always looks like
    /// "no eligible device".
    private var autoSelector: AutoDeviceSelector?
    private var activeDeviceTask: Task<Void, Never>?

    private let recorder = RecordingWriter()
    private let microphone = MicrophoneCapture()

    /// Still photos captured from the live stream, and their upload to S3.
    let imageUploader = ImageUploader()

    /// Where a `captureStill()` has got to, for callers that show progress. Waking the glasses
    /// and reaching `.streaming` over Bluetooth takes seconds, so this is not a formality.
    enum CaptureStatus: Equatable {
        case idle
        /// Opening a session because nothing was streaming — the slow case.
        case preparing
        case capturing
    }

    private(set) var captureStatus: CaptureStatus = .idle

    /// What asked for a photo, so logs and mock photos say which route took it. Estimate photos
    /// come only from the glasses' own capture button — the app has no shutter of its own outside
    /// the Live view.
    enum CaptureTrigger: String {
        case glassesButton = "glasses capture button"
        case liveShutter = "Live view shutter"
    }

    /// Set while a capture is in progress.
    private(set) var captureTrigger: CaptureTrigger?

    /// A photo the glasses sent that this app never requested. Stays nil unless the hardware
    /// capture button turns out to reach us — shown in the live view so the answer is visible
    /// without a debug console.
    private(set) var unsolicitedPhoto: UIImage?

    func clearUnsolicitedPhoto() { unsolicitedPhoto = nil }

    /// Resolved by `handle(photo:)` when the JPEG arrives.
    private var pendingCapture: CheckedContinuation<Data?, Never>?
    private var captureTimeout: Task<Void, Never>?
    /// Set by the Live view's shutter, so its photo is not mistaken for one the glasses sent alone.
    private var shutterPhotoPending = false
    /// True when `captureStill()` opened the camera itself and must close it again. Never set
    /// when the Live view owns the stream — tearing that down would kill someone's preview.
    private var ownsTransientSession = false
    /// Keeps a `captureStill()` camera open between queued button presses, so a burst of presses
    /// doesn't wake the camera once per photo.
    private var holdTransientCamera = false
    /// The current camera's stream got going and has since stopped — the glasses ended it (heat,
    /// battery, a dropped link). Such a stream never restarts, so it must not be reused.
    private var cameraStreamBegan = false
    private var cameraStreamEnded = false

    // MARK: Capture-button state

    /// Whether a press of the glasses' capture button takes a photo in this app.
    enum ButtonCaptureState: Equatable {
        case off
        /// Opening a session and asking the glasses for button events.
        case connecting
        /// Glasses off, folded or out of range. Listening resumes when they are back on, open
        /// and connected.
        case waitingForGlasses
        /// The glasses acknowledged: a short press of the capture button takes a photo.
        case listening
        /// The glasses can't deliver button events here — old glasses software, an unsupported
        /// model, or a refused permission. Not retried until listening is started again.
        case unavailable(String)
    }

    private(set) var buttonCaptureState: ButtonCaptureState = .off
    /// Photos the capture button has produced since listening started.
    private(set) var buttonPhotoCount = 0

    private var inputs: Inputs?
    private var inputsTokens: [any AnyListenerToken] = []
    private var inputsEventsTask: Task<Void, Never>?
    private var isStartingInputs = false
    private var wantsButtonCapture = false
    private var buttonCaptureOwner: ObjectIdentifier?
    private var onButtonListening: (@MainActor () -> Void)?
    private var onButtonPhoto: (@MainActor (Data) async -> Void)?
    private var queuedPresses = 0
    private var drainingPresses = false
    /// When the current listening began, to tell a press stream that dies at once from one that ran.
    private var listeningSince: Date?
    /// Losses within seconds of listening starting, back to back. Retrying stops at three, so
    /// glasses that accept and then drop presses don't keep reopening a session.
    private var quickLosses = 0
    private var resumeRetry: Task<Void, Never>?
    /// The last worn/folded state logged, so battery and other device updates don't repeat it.
    private var lastWearLog: String?

    /// Compressed frames are handed straight to this layer, which decodes and draws them on
    /// the hardware path. Decoding to UIImage per frame and re-rendering a SwiftUI Image is
    /// far more expensive and cannot keep up at 24fps.
    let previewLayer = AVSampleBufferDisplayLayer()

    private let frameRateMeter = FrameRateMeter()
    private let previewNeedsKeyframe = AtomicFlag(true)
    private let notReadyStreak = AtomicCounter()

    /// ~1s at 24fps. Below this, back-pressure is normal and self-corrects.
    private static let notReadyLimit = 24

    private static let logger = Logger(subsystem: "ai.justclara.ClaraAssistant", category: "Glasses")

    var isRecording: Bool {
        if case .recording = recordingState { return true }
        return false
    }

    /// Shared instance: SwiftUI re-evaluates `@State` initializers on every view
    /// re-creation, so constructing a controller there would spawn one per render.
    static let shared = GlassesController()

    private var hasStarted = false

    private init() {}

    /// Registering SDK listeners is deliberately not done in init: listener callbacks mutate
    /// observed state, which re-renders the view, which would build another controller.
    func startObserving() {
        guard !hasStarted else { return }
        hasStarted = true

        registrationState = wearables.registrationState
        devices = wearables.devices
        observeWearables()

        let selector = AutoDeviceSelector(wearables: wearables)
        autoSelector = selector
        activeDeviceTask = Task { [weak self] in
            for await identifier in selector.activeDeviceStream() {
                await MainActor.run {
                    self?.activeDevice = identifier
                    Self.logger.info(
                        "DIAG activeDevice -> \(String(describing: identifier), privacy: .public)"
                    )
                }
            }
        }

        Task { await refreshCameraPermission() }
    }

    // MARK: - Glasses camera permission

    func refreshCameraPermission() async {
        do {
            let status = try await wearables.checkPermissionStatus(.camera)
            cameraPermission = status
            Self.logger.info("DIAG cameraPermission=\(String(describing: status), privacy: .public)")
        } catch let error as PermissionError {
            Self.logger.error("DIAG cameraPermission check failed: \(error.description, privacy: .public)")
            statusMessage = "Camera permission check failed: \(error.description)"
        } catch {
            Self.logger.error("DIAG cameraPermission check failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Opens the Meta AI app so the user can grant the glasses camera to this app.
    func requestCameraPermission() async {
        do {
            let status = try await wearables.requestPermission(.camera)
            cameraPermission = status
            Self.logger.info("DIAG cameraPermission requested -> \(String(describing: status), privacy: .public)")
        } catch let error as PermissionError {
            Self.logger.error("DIAG cameraPermission request failed: \(error.description, privacy: .public)")
            statusMessage = "Camera permission request failed: \(error.description)"
        } catch {
            statusMessage = "Camera permission request failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Registration

    func register() async {
        do {
            try await wearables.startRegistration()
        } catch {
            statusMessage = "Registration failed: \(error.localizedDescription)"
        }
    }

    func unregister() async {
        do {
            try await wearables.startUnregistration()
        } catch {
            statusMessage = "Unregistration failed: \(error.localizedDescription)"
        }
    }

    private func observeWearables() {
        tokens.append(wearables.addRegistrationStateListener { [weak self] state in
            Task { @MainActor in self?.registrationState = state }
        })
        tokens.append(wearables.addDevicesListener { [weak self] devices in
            Task { @MainActor in
                self?.devices = devices
                self?.refreshDeviceInfos()
            }
        })
        refreshDeviceInfos()
    }

    /// Link state changes as the glasses wake, fold, or hand off between phones, so the
    /// list is rebuilt on every change rather than read once.
    func refreshDeviceInfos() {
        // Without clearing, every refresh stacks another listener per device and each
        // callback re-enters this method.
        deviceTokens.removeAll()

        var infos: [DeviceInfo] = []
        for identifier in devices {
            guard let device = wearables.deviceForIdentifier(identifier) else { continue }
            infos.append(
                DeviceInfo(
                    id: device.deviceUUID,
                    name: device.nameOrId(),
                    linkState: device.linkState,
                    compatibility: device.compatibility()
                )
            )
            deviceTokens.append(device.addLinkStateListener { [weak self] _ in
                Task { @MainActor in self?.rebuildInfosOnly() }
            })
            // Taking the glasses off or folding them doesn't drop the Bluetooth link, so the
            // listener above never hears it. This one reports it immediately and on every change.
            deviceTokens.append(device.addDeviceStateListener { [weak self] state in
                Task { @MainActor in self?.handleDeviceState(state) }
            })
        }
        deviceInfos = infos
        logDeviceDiagnostics()
        resumeButtonCaptureIfNeeded()
    }

    private func rebuildInfosOnly() {
        deviceInfos = devices.compactMap { identifier in
            guard let device = wearables.deviceForIdentifier(identifier) else { return nil }
            return DeviceInfo(
                id: device.deviceUUID,
                name: device.nameOrId(),
                linkState: device.linkState,
                compatibility: device.compatibility()
            )
        }
        resumeButtonCaptureIfNeeded()
    }

    // MARK: - Streaming

    func startStreaming(resolution: StreamingResolution = .medium, frameRate: UInt = 24) async {
        guard camera == nil else {
            // A one-off capture's camera is already running: the Live view adopts it, so it is
            // not closed under the preview when that capture finishes.
            ownsTransientSession = false
            return
        }
        statusMessage = nil

        do {
            let status = try await wearables.checkPermissionStatus(.camera)
            if status != .granted {
                let requested = try await wearables.requestPermission(.camera)
                guard requested == .granted else {
                    statusMessage = "Camera permission denied on the glasses"
                    return
                }
            }
        } catch let error as PermissionError {
            Self.logger.error("Permission error: \(error.description, privacy: .public)")
            statusMessage = "Permission check failed: \(error.description)"
            return
        } catch {
            statusMessage = "Permission check failed: \(error.localizedDescription)"
            return
        }

        guard let session = await openSession() else { return }
        // Two callers can both get here while the session opens; only one adds the camera.
        guard camera == nil else { return }

        do {
            // hvc1 delivers compressed HEVC, which records as passthrough with no re-encode.
            let config = StreamConfiguration(
                videoCodec: .hvc1,
                resolution: resolution,
                frameRate: frameRate
            )
            guard let camera = try session.addCamera(config: config) else {
                statusMessage = "Could not add camera to session"
                closeSessionIfIdle()
                return
            }
            self.camera = camera

            let stream = camera.stream
            cameraStreamBegan = false
            cameraStreamEnded = false
            cameraTokens.append(stream.statePublisher.listen { [weak self] state in
                Diag.log("stream", "state → \(String(describing: state))")
                Task { @MainActor in
                    guard let self else { return }
                    self.streamState = state
                    if state == .stopped {
                        if self.cameraStreamBegan { self.cameraStreamEnded = true }
                    } else {
                        self.cameraStreamBegan = true
                    }
                }
            })
            cameraTokens.append(stream.errorPublisher.listen { [weak self] error in
                Diag.log("stream", "error → \(error.description)")
                Task { @MainActor in self?.statusMessage = "Stream error: \(error.description)" }
            })
            cameraTokens.append(stream.videoFramePublisher.listen { [weak self] frame in
                self?.handle(frame: frame)
            })
            // capturePhoto() only asks; the image itself arrives here, asynchronously.
            cameraTokens.append(stream.photoDataPublisher.listen { [weak self] photo in
                Task { @MainActor in self?.handle(photo: photo) }
            })

            stream.start()
        } catch let error as DeviceSessionError {
            // .description carries the specific case; localizedDescription is generic.
            Self.logger.error("Camera start failed: \(error.description, privacy: .public)")
            statusMessage = "Failed to start stream: \(error.description)"
            stopStreaming()
        } catch {
            Self.logger.error("Camera start failed: \(error.localizedDescription, privacy: .public)")
            statusMessage = "Failed to start stream: \(error.localizedDescription)"
            stopStreaming()
        }
    }

    // MARK: - Session

    /// The started session, opening one if there is none. Concurrent callers share one attempt.
    private func openSession() async -> DeviceSession? {
        if let session {
            if session.state == .started { return session }
            return await Self.waitForStarted(session, timeout: 20) ? session : nil
        }
        if let opening = sessionOpening { return await opening.value }

        let opening = Task { await self.createSession() }
        sessionOpening = opening
        let session = await opening.value
        sessionOpening = nil
        return session
    }

    private func createSession() async -> DeviceSession? {
        logDeviceDiagnostics()

        // Prefer the device we already know is connected and compatible. The auto selector
        // resolves asynchronously, so using it immediately yields noEligibleDevice.
        let selector: any DeviceSelector
        if let identifier = eligibleDeviceIdentifier() {
            Self.logger.info("Using SpecificDeviceSelector for \(String(describing: identifier), privacy: .public)")
            selector = SpecificDeviceSelector(device: identifier)
        } else if let auto = autoSelector, await waitForActiveDevice(auto, timeout: 15) {
            Self.logger.info("Using AutoDeviceSelector, active=\(String(describing: auto.activeDevice), privacy: .public)")
            selector = auto
        } else {
            statusMessage = "Glasses are not ready yet. Make sure they are on and worn, then try again."
            return nil
        }

        do {
            let session = try wearables.createSession(deviceSelector: selector)
            self.session = session

            sessionTokens.append(session.statePublisher.listen { [weak self] state in
                Diag.log("stream", "session → \(state.description)")
                Task { @MainActor in self?.handleSessionState(state, of: session) }
            })

            try session.start()

            // Capabilities throw .sessionIdle unless the session has actually reached
            // .started, which happens asynchronously after start() returns.
            guard await Self.waitForStarted(session, timeout: 20) else {
                statusMessage = "Glasses did not connect (session \(session.state.description))"
                closeSession()
                return nil
            }
            return session
        } catch let error as DeviceSessionError {
            Self.logger.error("Session error: \(error.description, privacy: .public)")
            statusMessage = "Could not connect to the glasses: \(error.description)"
            closeSession()
            return nil
        } catch {
            Self.logger.error("Session error: \(error.localizedDescription, privacy: .public)")
            statusMessage = "Could not connect to the glasses: \(error.localizedDescription)"
            closeSession()
            return nil
        }
    }

    private func handleSessionState(_ state: DeviceSessionState, of changed: DeviceSession) {
        guard changed === session else { return }
        sessionState = state
        switch state {
        case .paused:
            // Taking the glasses off or folding them can pause the session rather than end it.
            // It never pauses during normal capture, so this means the presses have stopped.
            buttonCaptureLost("the glasses paused the session")
            return
        case .started:
            // Resumed from a pause the camera kept open.
            resumeButtonCaptureIfNeeded()
            return
        case .stopped:
            break
        default:
            return
        }

        // The glasses ended it — folded, switched off, out of range. Everything on it is dead.
        Diag.log("stream", "session ended by the glasses")
        stopCamera()
        dropInputs()
        closeSession()
        listeningSince = nil
        if wantsButtonCapture { buttonCaptureState = .waitingForGlasses }
    }

    /// Closes the session once nothing is using it.
    private func closeSessionIfIdle() {
        guard camera == nil, inputs == nil, !isStartingInputs else { return }
        closeSession()
    }

    private func closeSession() {
        sessionTokens.removeAll()
        session?.stop()
        session = nil
        sessionState = .stopped
    }

    /// Identifier of a device that is connected and compatible, if any.
    private func eligibleDeviceIdentifier() -> DeviceIdentifier? {
        devices.first { identifier in
            guard let device = wearables.deviceForIdentifier(identifier) else { return false }
            return device.linkState == .connected && device.compatibility() == .compatible
        }
    }

    private func waitForActiveDevice(_ selector: AutoDeviceSelector, timeout: TimeInterval) async -> Bool {
        if selector.activeDevice != nil { return true }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await identifier in selector.activeDeviceStream() where identifier != nil {
                    return true
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    func logDeviceDiagnostics() {
        Self.logger.info(
            """
            DIAG registration=\(String(describing: self.registrationState), privacy: .public) \
            deviceCount=\(self.devices.count, privacy: .public) \
            activeDevice=\(String(describing: self.activeDevice), privacy: .public) \
            cameraPermission=\(String(describing: self.cameraPermission), privacy: .public)
            """
        )
        for identifier in devices {
            guard let device = wearables.deviceForIdentifier(identifier) else {
                Self.logger.error("DIAG device \(String(describing: identifier), privacy: .public) -> nil")
                continue
            }
            Self.logger.info(
                """
                DIAG device name=\(device.nameOrId(), privacy: .public) \
                link=\(String(describing: device.linkState), privacy: .public) \
                compat=\(device.compatibility().displayString, privacy: .public) \
                type=\(device.deviceType().rawValue, privacy: .public) \
                display=\(device.supportsDisplay(), privacy: .public)
                """
            )
        }
    }

    /// The session reaches .started asynchronously; adding a capability before then fails.
    ///
    /// Polled, not awaited on `stateStream()`: that stream only carries changes made after it is
    /// subscribed, so a session that reached `.started` between the check and the subscription
    /// was never seen, and the wait ran out its full timeout — leaving capture-button listening
    /// stuck for 20 seconds after re-opening an estimate.
    private static func waitForStarted(_ session: DeviceSession, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            switch session.state {
            case .started: return true
            case .stopped: return false
            default: break
            }
            guard Date() < deadline else { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    // MARK: - Photo capture

    /// Asks the glasses for a still off the running stream. The JPEG arrives later, via the
    /// photo listener installed in `startStreaming`.
    func capturePhoto() {
        guard let camera else {
            statusMessage = "Start the stream before taking a photo"
            return
        }
        Diag.log("capture", "requested by the \(CaptureTrigger.liveShutter.rawValue)")
        guard camera.stream.capturePhoto(format: .jpeg) else {
            statusMessage = "The glasses refused the photo request"
            return
        }
        shutterPhotoPending = true
        statusMessage = "Capturing photo…"
    }

    private func handle(photo: PhotoData) {
        guard photo.format == .jpeg else {
            // Only .jpeg is ever requested; HEIC would need transcoding before upload.
            statusMessage = "Unexpected photo format from the glasses"
            resumeCapture(nil)
            return
        }
        // A `captureStill()` caller is waiting for these bytes.
        if pendingCapture != nil {
            statusMessage = nil
            resumeCapture(photo.data)
            return
        }

        // The Live view's shutter: nobody awaits it, and it goes straight to the S3 uploader.
        if shutterPhotoPending {
            shutterPhotoPending = false
            statusMessage = nil
            imageUploader.uploadIfNeeded(jpeg: JPEGOrientation.normalized(photo.data))
            return
        }

        // Nobody asked for this one. The only way that can happen is the glasses producing a
        // photo on their own — which is the open question about the hardware capture button.
        // Announced loudly and on screen: routed silently to the uploader it would be invisible
        // whenever S3 is unconfigured, making a working button look exactly like a dead one.
        Diag.log("stream", "UNSOLICITED photo from the glasses (\(photo.data.count) bytes)")
        statusMessage = "📸 Unsolicited photo from glasses — \(photo.data.count / 1024) KB"
        unsolicitedPhoto = UIImage(data: photo.data)

        imageUploader.uploadIfNeeded(jpeg: photo.data)
    }

    /// Captures a still from anywhere in the app, opening a short-lived camera session when
    /// nothing is streaming. Called for each press of the glasses' capture button.
    ///
    /// The Live view owns the long-lived session and tears it down in `onDisappear`, so from any
    /// other tab `camera` is nil and `capturePhoto()` has nothing to ask. The Android build hit
    /// the same wall and answered it with prepare-then-capture; this is that, as one call.
    ///
    /// Returns the JPEG exactly as the glasses produced it — no decode, no re-encode. Callers that
    /// are going to upload it should run it through `JPEGOrientation.normalized(_:)` first.
    func captureStill(timeout: TimeInterval = 8, trigger: CaptureTrigger) async -> Data? {
        // One at a time: a second request would strand the first continuation.
        guard pendingCapture == nil, captureStatus == .idle else {
            Diag.log("capture", "\(trigger.rawValue) ignored: another photo is in progress")
            return nil
        }
        captureTrigger = trigger
        Diag.log("capture", "requested by the \(trigger.rawValue)")

        if camera != nil, cameraStreamEnded {
            Diag.log("capture", "the camera stream had ended — opening a fresh one")
            stopCamera()
        }

        if camera == nil {
            Diag.log("capture", "no live stream — opening a short-lived session")
            captureStatus = .preparing
            await startStreaming(resolution: AppSettings.videoQuality.resolution)
            guard camera != nil else {
                Diag.log("capture", "session did not open: \(statusMessage ?? "no reason given")")
                captureStatus = .idle
                captureTrigger = nil
                return nil
            }
            ownsTransientSession = true
        } else {
            Diag.log("capture", "reusing the live view's stream")
        }

        guard await waitForStreaming(timeout: timeout) else {
            statusMessage = "The glasses camera did not start in time"
            finishCapture()
            return nil
        }

        captureStatus = .capturing
        let jpeg = await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            pendingCapture = continuation

            // The SDK can accept the request and then never deliver — without this the caller
            // would await forever and the shutter would stay stuck.
            captureTimeout = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled else { return }
                self?.statusMessage = "The glasses did not return a photo"
                self?.resumeCapture(nil)
            }

            if camera?.stream.capturePhoto(format: .jpeg) != true {
                statusMessage = "The glasses refused the photo request"
                resumeCapture(nil)
            }
        }

        Diag.log("capture", jpeg.map { "got \($0.count) bytes of JPEG (\(trigger.rawValue))" } ?? "no photo returned")
        finishCapture()
        return jpeg
    }

    private func resumeCapture(_ data: Data?) {
        guard let continuation = pendingCapture else { return }
        pendingCapture = nil
        captureTimeout?.cancel()
        captureTimeout = nil
        continuation.resume(returning: data)
    }

    /// Closes only what `captureStill()` opened.
    private func finishCapture() {
        captureStatus = .idle
        captureTrigger = nil
        guard ownsTransientSession, !holdTransientCamera else { return }
        ownsTransientSession = false
        stopStreaming()
    }

    /// The stream reaches `.streaming` asynchronously after `start()`; capturing before it does
    /// is refused.
    private func waitForStreaming(timeout: TimeInterval) async -> Bool {
        guard let camera else { return false }
        if camera.stream.state == .streaming { return true }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 150_000_000)
            if camera.stream.state == .streaming { return true }
        }
        return camera.stream.state == .streaming
    }

    /// Stops the camera, and the session too unless capture-button listening still needs it.
    func stopStreaming() {
        if isRecording {
            Task { await stopRecording() }
        }
        stopCamera()
        closeSessionIfIdle()
    }

    private func stopCamera() {
        cameraTokens.removeAll()
        camera?.stop()
        camera = nil
        cameraStreamBegan = false
        cameraStreamEnded = false
        shutterPhotoPending = false
        streamState = .stopped
        framesPerSecond = 0
        renderedPerSecond = 0
    }

    // MARK: - Capture button

    /// Makes a short press of the glasses' capture button take a photo, upload it to S3 and hand
    /// it to `onPhoto`.
    ///
    /// The SDK reports the press only, never a photo — so the photo is taken here, through the
    /// same camera path as the on-screen buttons. One owner at a time: a later call replaces the
    /// earlier handler, and only the current owner can stop it.
    func startButtonCapture(
        owner: AnyObject,
        onListening: @escaping @MainActor () -> Void,
        onPhoto: @escaping @MainActor (Data) async -> Void
    ) {
        buttonCaptureOwner = ObjectIdentifier(owner)
        onButtonListening = onListening
        onButtonPhoto = onPhoto
        wantsButtonCapture = true
        quickLosses = 0
        Diag.log("button", "capture-button listening requested by \(type(of: owner))")

        if inputs != nil {
            Diag.log("button", "already listening — this estimate now receives the photos")
            if buttonCaptureState == .listening { onListening() }
            return
        }
        guard !isStartingInputs else {
            Diag.log("button", "already connecting — this estimate will receive the photos")
            return
        }
        Task { await activateInputs() }
    }

    func stopButtonCapture(owner: AnyObject) {
        guard buttonCaptureOwner == ObjectIdentifier(owner) else { return }
        Diag.log("button", "capture-button listening stopped (\(buttonPhotoCount) photo(s) this time)")
        wantsButtonCapture = false
        buttonCaptureOwner = nil
        onButtonListening = nil
        onButtonPhoto = nil
        queuedPresses = 0
        resumeRetry?.cancel()
        resumeRetry = nil
        listeningSince = nil
        dropInputs()
        buttonCaptureState = .off
        buttonPhotoCount = 0
        closeSessionIfIdle()
    }

    private func activateInputs() async {
        guard !isStartingInputs else { return }
        isStartingInputs = true
        buttonCaptureState = .connecting
        let outcome = await tryActivateInputs()
        isStartingInputs = false

        guard wantsButtonCapture else {
            // Switched off while the glasses were still answering.
            Diag.log("button", "listening was stopped while connecting — undone")
            dropInputs()
            closeSessionIfIdle()
            return
        }
        switch outcome {
        case .activated:
            if inputs?.state == .active { markListening() }
        case .noGlasses:
            Diag.log("button", "no glasses to listen to (\(statusMessage ?? "no reason given")) — will retry when they connect")
            buttonCaptureState = .waitingForGlasses
            closeSessionIfIdle()
        case .failed(let reason):
            Diag.log("button", "button events unavailable: \(reason)")
            buttonCaptureState = .unavailable(reason)
            closeSessionIfIdle()
        }
    }

    private enum InputsOutcome {
        case activated
        case noGlasses
        case failed(String)
    }

    private func tryActivateInputs() async -> InputsOutcome {
        guard registrationState == .registered else {
            return .failed("Connect your glasses to this app in Settings first")
        }
        guard let session = await openSession() else { return .noGlasses }

        do {
            // Only the capture button: every source requested is taken away from the glasses'
            // own handling, and the back gesture stays the wearer's.
            let configuration = InputsConfiguration(sources: [.captureButton], consumeBack: false)
            guard let inputs = try session.addInputs(configuration: configuration) else {
                return .failed("These glasses don't offer button events")
            }
            self.inputs = inputs

            inputsTokens.append(inputs.statePublisher.listen { [weak self] state in
                Task { @MainActor in self?.handleInputsState(state) }
            })
            inputsTokens.append(inputs.errorPublisher.listen { [weak self] error in
                Task { @MainActor in self?.handleInputsError(error) }
            })
            inputsEventsTask = Task { [weak self] in
                for await event in inputs.events {
                    guard case let .capture(pressType, _, _) = event else { continue }
                    self?.handleCapturePress(pressType)
                }
                // Cancelled means we dropped it. Otherwise the glasses ended it — Meta ends it
                // when they are taken off or folded — and nothing else says so.
                guard !Task.isCancelled else { return }
                self?.inputsEventsEnded(inputs)
            }
            Diag.log("button", "asked the glasses for capture-button events")
            return .activated
        } catch let error as DeviceSessionError {
            return .failed("The glasses refused button events: \(error.description)")
        } catch {
            return .failed("The glasses refused button events: \(error.localizedDescription)")
        }
    }

    private func handleInputsState(_ state: InputsState) {
        Diag.log("button", "inputs → \(state.description)")
        guard wantsButtonCapture else { return }
        switch state {
        case .active:
            markListening()
        case .activating:
            buttonCaptureState = .connecting
        case .inactive:
            if buttonCaptureState == .listening {
                buttonCaptureLost("the glasses switched button presses off")
            }
        case .deactivating:
            break
        @unknown default:
            break
        }
    }

    private func handleInputsError(_ error: InputsError) {
        Diag.log("button", "inputs error → \(error.description)")
        guard wantsButtonCapture else { return }
        dropInputs()
        switch error {
        case .deviceDisconnected, .connectionClosed:
            buttonCaptureState = .waitingForGlasses
        case .capabilityUnavailable:
            buttonCaptureState = .unavailable(
                "These glasses can't send button presses yet. Update the glasses in the Meta AI app."
            )
        case .permissionDenied:
            buttonCaptureState = .unavailable("Button presses were refused. Check this app in the Meta AI app.")
        case .activationTimeout, .activationFailed, .communicationError:
            buttonCaptureState = .unavailable("The glasses didn't start sending button presses (\(error.description)).")
        @unknown default:
            buttonCaptureState = .unavailable("Button presses stopped: \(error.description)")
        }
        closeSessionIfIdle()
    }

    private func markListening() {
        guard buttonCaptureState != .listening else { return }
        buttonCaptureState = .listening
        listeningSince = Date()
        Diag.log("button", "listening — a capture press now takes a photo")
        onButtonListening?()
    }

    /// Glasses came back — reconnected, or put back on and opened: listen again, unless the last
    /// attempt failed for a reason a reconnect won't fix.
    private func resumeButtonCaptureIfNeeded() {
        guard wantsButtonCapture, inputs == nil, !isStartingInputs,
              buttonCaptureState == .waitingForGlasses,
              let identifier = eligibleDeviceIdentifier(),
              let device = wearables.deviceForIdentifier(identifier),
              // Off or folded, a session won't start; their return calls this again.
              device.donState != .doffed, device.hingeState != .closed
        else { return }
        resumeRetry?.cancel()
        resumeRetry = nil
        Diag.log("button", "glasses connected, on and open — asking for button presses")
        Task { await activateInputs() }
    }

    /// Worn and open is when the glasses can send presses. Taken off or folded, Meta ends the
    /// press stream without an error (`buttonCaptureLost`); back on, nothing else would ask again.
    private func handleDeviceState(_ state: DeviceState) {
        let wear = switch (state.donState == .doffed, state.hingeState == .closed) {
        case (true, true): "taken off and folded"
        case (true, false): "taken off"
        case (false, true): "folded"
        case (false, false): "on and open"
        }
        if wear != lastWearLog {
            lastWearLog = wear
            Diag.log("button", "glasses \(wear) (worn: \(state.donState), hinge: \(state.hingeState))")
        }
        guard state.donState != .doffed, state.hingeState != .closed else { return }
        resumeButtonCaptureIfNeeded()
    }

    private func inputsEventsEnded(_ ended: Inputs) {
        // A stream we have already replaced says nothing about the current one.
        guard ended === inputs else { return }
        buttonCaptureLost("the glasses stopped sending button presses")
    }

    /// Presses stopped arriving without an error — the glasses were taken off or folded, or
    /// paused the session. Waits for them to be back on and open, then asks again.
    private func buttonCaptureLost(_ reason: String) {
        guard wantsButtonCapture, inputs != nil else { return }
        let ranFor = listeningSince.map { Date().timeIntervalSince($0) } ?? 0
        listeningSince = nil
        dropInputs()
        closeSessionIfIdle()

        quickLosses = ranFor < 10 ? quickLosses + 1 : 0
        guard quickLosses < 3 else {
            Diag.log("button", "capture button lost again (\(reason)) — stopped retrying")
            buttonCaptureState = .unavailable(
                "The glasses keep dropping button presses. Reopen this estimate to try again."
            )
            return
        }
        Diag.log("button", "capture button lost: \(reason) — waiting for the glasses to be on and open")
        buttonCaptureState = .waitingForGlasses

        // Usually their return brings it back (`handleDeviceState`). This covers a stream that
        // ended while the glasses stayed on, which no state change would announce.
        resumeRetry?.cancel()
        resumeRetry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            self?.resumeButtonCaptureIfNeeded()
        }
    }

    private func dropInputs() {
        listeningSince = nil
        inputsEventsTask?.cancel()
        inputsEventsTask = nil
        inputsTokens.removeAll()
        if inputs != nil {
            try? session?.removeInputs()
            inputs = nil
        }
    }

    private func handleCapturePress(_ pressType: CapturePressType) {
        Diag.log("button", "EVENT capture button: \(pressType)")
        // A hold records video on the glasses and a double press is Meta's own gesture; only a
        // single press means "take a photo".
        guard pressType == .shortPress else {
            Diag.log("button", "ignored: only a short press takes a photo")
            return
        }
        guard onButtonPhoto != nil else {
            Diag.log("button", "ignored: no estimate is listening")
            return
        }
        queuedPresses += 1
        if drainingPresses {
            Diag.log("button", "queued behind the photo in progress (\(queuedPresses) waiting)")
        }
        guard !drainingPresses else { return }
        Task { await drainPresses() }
    }

    /// Takes one photo per queued press, in order. A press during a capture waits its turn
    /// rather than being dropped.
    private func drainPresses() async {
        drainingPresses = true
        holdTransientCamera = true
        defer {
            drainingPresses = false
            holdTransientCamera = false
            if ownsTransientSession, captureStatus == .idle {
                ownsTransientSession = false
                stopStreaming()
            }
        }

        while queuedPresses > 0, wantsButtonCapture, let deliver = onButtonPhoto {
            queuedPresses -= 1
            // An on-screen shutter may be mid-capture, and captureStill() takes one at a time.
            guard await waitForCaptureIdle(timeout: 20) else { continue }
            guard let jpeg = await captureStill(trigger: .glassesButton) else {
                Diag.log("button", "press produced no photo: \(statusMessage ?? "no reason given")")
                continue
            }
            // Upright once, so the bucket and the estimate get byte-identical photos.
            let upright = JPEGOrientation.normalized(jpeg)
            Diag.log("button", "photo ready (\(upright.count / 1024) KB) → S3 and the estimate")
            imageUploader.uploadIfNeeded(jpeg: upright)
            // `deliver` was taken before the capture: a photo pressed for one estimate still
            // reaches it if the technician navigates away while it is being taken.
            await deliver(upright)
            if wantsButtonCapture { buttonPhotoCount += 1 }
            Diag.log("button", "press handled (\(buttonPhotoCount) photo(s) so far)")
        }
    }

    private func waitForCaptureIdle(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while captureStatus != .idle || pendingCapture != nil {
            guard Date() < deadline else { return false }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return true
    }

    /// Runs on the SDK's delivery thread. Recording and decoding happen here rather than on
    /// the main actor: hopping every frame through `Task { @MainActor }` gives no ordering
    /// guarantee between tasks, so frames could reach the writer out of order, and it stops
    /// writing entirely once the app is backgrounded.
    private nonisolated func handle(frame: VideoFrame) {
        let sampleBuffer = frame.sampleBuffer

        recorder.appendVideo(sampleBuffer)
        let didRender = enqueueForPreview(sampleBuffer)

        if let rates = frameRateMeter.tick(rendered: didRender) {
            let renderer = previewLayer.sampleBufferRenderer
            Self.logger.info(
                """
                PREVIEW received=\(rates.received, privacy: .public) \
                rendered=\(rates.rendered, privacy: .public) \
                status=\(renderer.status.rawValue, privacy: .public) \
                ready=\(renderer.isReadyForMoreMediaData, privacy: .public) \
                needsFlush=\(renderer.requiresFlushToResumeDecoding, privacy: .public) \
                needsKeyframe=\(self.previewNeedsKeyframe.value, privacy: .public) \
                error=\(renderer.error?.localizedDescription ?? "none", privacy: .public)
                """
            )
            Task { @MainActor [weak self] in
                self?.framesPerSecond = rates.received
                self?.renderedPerSecond = rates.rendered
            }
        }
    }

    /// Enqueues a copy for display, returning whether the frame actually reached the renderer.
    /// The copy exists so setting the "display immediately" attachment cannot disturb the
    /// buffer already handed to the recorder.
    @discardableResult
    private nonisolated func enqueueForPreview(_ sampleBuffer: CMSampleBuffer) -> Bool {
        let renderer = previewLayer.sampleBufferRenderer

        // The renderer fails — and stays failed — when the system takes decoder resources
        // away, e.g. on backgrounding. Only a flush clears it; without this the picture
        // freezes on the last frame indefinitely.
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            Self.logger.error(
                """
                Preview renderer stalled (status=\(renderer.status.rawValue, privacy: .public) \
                needsFlush=\(renderer.requiresFlushToResumeDecoding, privacy: .public)): \
                \(renderer.error?.localizedDescription ?? "none", privacy: .public) — flushing
                """
            )
            renderer.flush()
            previewNeedsKeyframe.set(true)
            notReadyStreak.reset()
        }

        // A decoder cannot start mid-GOP: the first buffer it sees must be a keyframe, or
        // it discards everything until one arrives and the screen stays black.
        if previewNeedsKeyframe.value {
            guard RecordingWriter.isKeyframe(sampleBuffer) else { return false }
            previewNeedsKeyframe.set(false)
            Self.logger.info("Preview resynced at keyframe")
        }

        guard renderer.isReadyForMoreMediaData else {
            // Back-pressure is normal for a frame or two. A sustained streak means the queue
            // is wedged, and silently dropping forever would look identical to a freeze.
            if notReadyStreak.increment() >= Self.notReadyLimit {
                Self.logger.error("Preview not ready for \(Self.notReadyLimit, privacy: .public) frames — flushing")
                renderer.flush()
                previewNeedsKeyframe.set(true)
                notReadyStreak.reset()
            }
            return false
        }
        notReadyStreak.reset()

        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopy(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleBufferOut: &copy
        ) == noErr, let copy else { return false }

        // Stream timestamps are not on the layer's timebase, so ask it to draw on arrival.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(copy, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let raw = CFArrayGetValueAtIndex(attachments, 0)
            let dictionary = unsafeBitCast(raw, to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        renderer.enqueue(copy)
        return true
    }

    // MARK: - Recording

    func startRecording() async {
        guard !isRecording else { return }

        let granted = await MicrophoneCapture.requestPermission()
        if !granted {
            statusMessage = "Microphone denied — recording video only"
        }

        if granted {
            // Started before arming so audio is already flowing when the first keyframe
            // opens the file; buffers arriving before then are simply dropped.
            do {
                try microphone.start { [weak self] buffer in
                    self?.recorder.appendAudio(buffer)
                }
                audioFromGlasses = microphone.isUsingBluetoothInput
            } catch {
                Self.logger.error("Microphone failed: \(error.localizedDescription, privacy: .public)")
                statusMessage = "Microphone unavailable — recording video only"
            }
        }

        recorder.prepareToStart(audioFormat: microphone.captureFormat)
        recordingState = .recording(startedAt: Date())
    }

    func stopRecording() async {
        guard isRecording else { return }

        recorder.prepareToStop()
        microphone.stop()
        recordingState = .idle
        audioFromGlasses = false

        let result = await recorder.stop()
        switch result {
        case .completed(let url):
            do {
                try await PhotoLibrarySaver.save(videoAt: url)
                statusMessage = "Saved to Photos"
            } catch {
                statusMessage = "Recorded, but saving failed: \(error.localizedDescription)"
            }
        case .nothingRecorded:
            statusMessage = "Nothing was recorded"
        case .failed(let reason):
            statusMessage = "Recording failed: \(reason)"
        }
    }

}

/// Small lock-guarded flag shared between the frame-delivery thread and the main actor.
final class AtomicFlag {
    private let lock = NSLock()
    private var storage: Bool

    init(_ value: Bool) {
        storage = value
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ newValue: Bool) {
        lock.lock()
        storage = newValue
        lock.unlock()
    }
}

/// Lock-guarded counter shared with the frame-delivery thread.
final class AtomicCounter {
    private let lock = NSLock()
    private var value = 0

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }

    func reset() {
        lock.lock()
        value = 0
        lock.unlock()
    }
}

/// Measures the delivered frame rate. Called from the frame-delivery thread; returns a value
/// about once a second rather than on every frame, so the UI is not updated 24 times a second.
final class FrameRateMeter {
    private let lock = NSLock()
    private var windowStart = Date()
    private var count = 0
    private var renderedCount = 0

    func tick(rendered didRender: Bool) -> (received: Double, rendered: Double)? {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        if didRender { renderedCount += 1 }
        let elapsed = Date().timeIntervalSince(windowStart)
        guard elapsed >= 1.0 else { return nil }
        let rates = (Double(count) / elapsed, Double(renderedCount) / elapsed)
        count = 0
        renderedCount = 0
        windowStart = Date()
        return rates
    }
}
