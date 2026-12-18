import EchoBeanCore
import Testing

@Suite("Workbench Detection & Deployment Guide Tests")
struct WorkbenchDeploymentGuideTests {
    @Test("Snapshot computes missing dependencies accurately")
    func snapshotMissingDependencies() {
        let missingAll = WorkbenchEnvironmentSnapshot(
            version: "1.6.0",
            runtimeMode: "bundled",
            asrReady: false,
            ffmpegReady: false,
            ytDlpReady: false
        )
        #expect(missingAll.missingRequiredComponents == ["ffmpeg", "sensevoice_model"])
        #expect(missingAll.missingComponents == ["ffmpeg", "sensevoice_model", "yt_dlp"])

        let missingOptionalOnly = WorkbenchEnvironmentSnapshot(
            version: "1.6.0",
            runtimeMode: "bundled",
            asrReady: true,
            ffmpegReady: true,
            ytDlpReady: false
        )
        #expect(missingOptionalOnly.missingRequiredComponents.isEmpty)
        #expect(missingOptionalOnly.missingComponents == ["yt_dlp"])
    }

    @Test("Availability state reflects LAN discovery, pairing, and workbench readiness")
    func evaluateAvailabilityStates() {
        let healthy = WorkbenchEnvironmentSnapshot(
            version: "1.6.0",
            runtimeMode: "bundled",
            asrReady: true,
            ffmpegReady: true,
            ytDlpReady: true
        )
        #expect(
            WorkbenchDeploymentSpec.evaluateAvailability(
                isConnected: true,
                discoveredServiceNames: [],
                needsPairingServiceName: nil,
                environment: healthy
            ) == .connectedHealthy
        )

        let needsModel = WorkbenchEnvironmentSnapshot(
            version: "1.6.0",
            runtimeMode: "source",
            asrReady: false,
            ffmpegReady: true,
            ytDlpReady: true
        )
        #expect(
            WorkbenchDeploymentSpec.evaluateAvailability(
                isConnected: true,
                discoveredServiceNames: [],
                needsPairingServiceName: nil,
                environment: needsModel
            ) == .connectedNeedsSetup(missingComponents: ["sensevoice_model"])
        )

        #expect(
            WorkbenchDeploymentSpec.evaluateAvailability(
                isConnected: false,
                discoveredServiceNames: ["StudioMac"],
                needsPairingServiceName: nil,
                environment: nil
            ) == .needsPairing(serviceName: "StudioMac")
        )

        #expect(
            WorkbenchDeploymentSpec.evaluateAvailability(
                isConnected: false,
                discoveredServiceNames: [],
                needsPairingServiceName: nil,
                environment: nil
            ) == .notDetectedOnLAN
        )
    }
}
