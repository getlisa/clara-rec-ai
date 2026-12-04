#if MOCK_GLASSES
import AVFoundation
import MWDATCore
import MWDATMockDevice
import Observation
import SwiftUI

/// Simulated Ray-Ban Meta glasses, built only into the ClaraAssistantMock app.
///
/// Meta's MockDeviceKit stands in for the whole SDK stack — registration, permissions, the device,
/// its camera and its buttons — so every other part of the app runs unchanged and cannot tell the
/// difference.
///
/// Each photo is a frame from the phone's back camera, which stands in for the glasses camera —
/// so pointing the phone at real equipment shows what the agent can read off a photo.
@MainActor
@Observable
final class MockGlassesRig {
    static let shared = MockGlassesRig()

    private(set) var status = "Not started"
    private(set) var isReady = false
    private(set) var isWorn = true
    private(set) var isFolded = false

    private var glasses: (any MWDATMockDevice.MockGlasses)?

    private init() {}

    /// Called once at launch, after `Wearables.configure()`.
    func start() {
        let kit = MockDeviceKit.shared
        // Registered and permitted from the start: there is no Meta AI app in the loop to grant them.
        kit.enable(config: MockDeviceKitConfig(initiallyRegistered: true, initialPermissionsGranted: true))

        do {
            let glasses = try kit.pairGlasses(model: .rayBanMeta)
            // A session only starts on glasses that are on, worn and open.
            glasses.powerOn()
            glasses.don()
            glasses.unfold()
            self.glasses = glasses
        } catch {
            status = "Could not pair mock glasses: \(error.description)"
            Diag.log("mock", status)
            return
        }

        isReady = true
        status = "Mock glasses on"
        Diag.log("mock", "paired simulated Ray-Ban Meta glasses")

        Task { await connectPhoneCamera() }
    }

    /// Exactly what a short press of the capture button on real glasses sends: an input event, not
    /// a photo. The app hears it and takes the photo itself, as it must with real glasses.
    func pressCaptureButton() {
        guard let glasses else { return }
        Diag.log("mock", "PRESS simulated on the glasses capture button → sending the input event")
        glasses.services.input.capture(pressType: .shortPress)
    }

    /// Taking real glasses off ends their button presses without an error; these let that be
    /// tried without them.
    func setWorn(_ worn: Bool) {
        guard let glasses else { return }
        Diag.log("mock", worn ? "PUT ON simulated" : "TAKE OFF simulated")
        if worn { glasses.don() } else { glasses.doff() }
        isWorn = worn
    }

    func setFolded(_ folded: Bool) {
        guard let glasses else { return }
        // As with real glasses, folding takes them off, and unfolding doesn't put them back on.
        Diag.log("mock", folded ? "FOLD simulated (this also takes them off)" : "UNFOLD simulated")
        if folded { glasses.fold() } else { glasses.unfold() }
        isFolded = folded
        if folded { isWorn = false }
    }

    /// The mock glasses camera is the phone's back camera. Without a feed the mock's stream fails
    /// at once, so no capture can happen at all.
    private func connectPhoneCamera() async {
        #if targetEnvironment(simulator)
        isReady = false
        status = "The simulator has no camera to stand in for the glasses — run Clara Mock on an iPhone"
        Diag.log("mock", status)
        #else
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            isReady = false
            status = "Allow camera access for Clara Mock in iOS Settings — the mock glasses need it"
            Diag.log("mock", "phone camera refused")
            return
        }
        glasses?.services.camera.setCameraFeed(cameraFacing: .back)
        Diag.log("mock", "glasses camera fed from the phone's back camera")
        #endif
    }
}

/// A stand-in for the glasses' capture button, in the open estimate's top bar: the only screen
/// where a press does anything, and clear of the chat's Send and the estimate's "Mark as
/// completed" at the bottom.
struct MockCaptureButton: View {
    @State private var mock = MockGlassesRig.shared
    @State private var controller = GlassesController.shared
    @State private var showStatus = false

    var body: some View {
        Button {
            // Not ready means the phone camera isn't feeding the mock: say why rather than
            // pressing a button that can't take a photo.
            if mock.isReady { mock.pressCaptureButton() } else { showStatus = true }
        } label: {
            if isCapturing {
                ProgressView()
            } else {
                Image(systemName: mock.isReady ? "eyeglasses" : "exclamationmark.triangle.fill")
            }
        }
        .buttonStyle(.borderedProminent)
        .tint(mock.isReady ? .purple : .orange)
        // Dimmed until the estimate is listening; a press before then is logged and ignored.
        .opacity(controller.buttonCaptureState == .listening || !mock.isReady ? 1 : 0.5)
        .accessibilityLabel("Press the capture button on the mock glasses")
        // Long-press: what a technician does with real glasses between photos.
        .contextMenu {
            Button(
                mock.isWorn ? "Take the glasses off" : "Put the glasses on",
                systemImage: mock.isWorn ? "person.crop.circle.badge.xmark" : "person.crop.circle.badge.checkmark"
            ) { mock.setWorn(!mock.isWorn) }
            Button(
                mock.isFolded ? "Unfold the glasses" : "Fold the glasses",
                systemImage: "eyeglasses"
            ) { mock.setFolded(!mock.isFolded) }
        }
        .alert("Mock glasses", isPresented: $showStatus) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(mock.status)
        }
    }

    /// Only this button's own captures, not the Live view shutter's.
    private var isCapturing: Bool {
        controller.captureTrigger == .glassesButton && controller.captureStatus != .idle
    }
}
#endif
