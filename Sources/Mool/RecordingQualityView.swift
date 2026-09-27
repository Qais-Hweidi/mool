import AVFoundation
import SwiftUI

struct RecordingQualityView: View {
    @ObservedObject var settings: Settings
    @ObservedObject var controller: RecordingController
    @MoolViewState private var supportedCameraProfiles: Set<CameraProfile> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Screen").font(.caption).foregroundStyle(.secondary)
            HStack {
                Picker("Screen resolution", selection: $settings.screenResolution) {
                    ForEach(ScreenResolution.allCases) { resolution in
                        Text(resolution.label).tag(resolution)
                    }
                }
                .labelsHidden()
                .help("Maximum output resolution. Keeps the source’s aspect ratio and never enlarges it.")
                Picker("Screen FPS", selection: $settings.screenFrameRate) {
                    ForEach(RecordingFrameRate.allCases) { rate in Text(rate.label).tag(rate) }
                }
                .labelsHidden()
                .frame(width: 100)
            }
            Text("Camera only").font(.caption).foregroundStyle(.secondary)
            HStack {
                Picker("Camera resolution", selection: $settings.cameraResolution) {
                    ForEach(CameraResolution.allCases) { resolution in
                        let supported = supportedCameraProfiles.contains { $0.resolution == resolution }
                        Text(supported ? resolution.label : "\(resolution.label) (unavailable)")
                            .tag(resolution).disabled(!supported)
                    }
                }
                .labelsHidden()
                Picker("Camera FPS", selection: $settings.cameraFrameRate) {
                    ForEach(RecordingFrameRate.allCases) { rate in
                        let supported = supportedCameraProfiles.contains(CameraProfile(resolution: settings.cameraResolution, frameRate: rate))
                        Text(rate.label).tag(rate).disabled(!supported)
                    }
                }
                .labelsHidden()
                .frame(width: 100)
            }
            .help("Only resolution and FPS combinations supported by the camera are available.")
        }
        .disabled(controller.isBusy)
        .onAppear { refreshCapabilities() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in refreshCapabilities() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in refreshCapabilities() }
        .onChange(of: settings.cameraResolution) { _, resolution in
            if !supportedCameraProfiles.contains(settings.cameraProfile),
               let rate = RecordingFrameRate.allCases.first(where: {
                   supportedCameraProfiles.contains(CameraProfile(resolution: resolution, frameRate: $0))
               }) {
                settings.cameraFrameRate = rate
            }
            refreshPreview()
        }
        .onChange(of: settings.cameraFrameRate) { refreshPreview() }
    }

    private func refreshCapabilities() { supportedCameraProfiles = CameraEngine.supportedProfiles() }

    private func refreshPreview() {
        guard !controller.isBusy, settings.mode == .cameraOnly else { return }
        Task { await controller.refreshBubble() }
    }
}
