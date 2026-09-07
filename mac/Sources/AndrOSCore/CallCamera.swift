import Foundation
import AVFoundation
import CoreVideo

/// Mac'in kendi kamerasindan kare yakalar (gorusme icin).
///
/// Telefonu webcam yapan `VirtualCamera`'dan AYRI: bu Mac'in GERCEK
/// kamerasini aciyor ve kareleri gorusmede karsi tarafa gondermek icin
/// veriyor. `AVCaptureSession` -> `CVPixelBuffer`.
///
/// Kodlayici NV12 (biplanar 420) bekliyor; kameradan gelen kareyi o
/// bicime zorluyoruz, yoksa VideoToolbox bazi kameralarda sessizce
/// bos cikti veriyor.
public final class CallCamera: NSObject {

    /// Her yakalanan kare. Ana is parcaciginda DEGIL.
    public var onFrame: ((CVPixelBuffer) -> Void)?

    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "dev.naer.andros.callcamera")
    private var configured = false

    public func start() {
        // Izin: video gorusmede kamera sart. Reddedilirse sessizce
        // kalmiyoruz, karsi taraf yalniz siyah gorurdu.
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: begin()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
                if ok { self?.begin() }
                else { Log.write("görüntülü arama: kamera izni yok") }
            }
        default:
            Log.write("görüntülü arama: kamera izni reddedilmiş")
        }
    }

    private func begin() {
        queue.async { [weak self] in
            guard let self else { return }
            if !self.configured { self.configure() }
            if !self.session.isRunning { self.session.startRunning() }
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    private func configure() {
        session.beginConfiguration()
        session.sessionPreset = .vga640x480     // gorusme icin yeterli

        // On kamera tercih: gorusmede kullanicinin kendisi bakiyor.
        let device = AVCaptureDevice.default(.builtInWideAngleCamera,
                                             for: .video, position: .front)
            ?? AVCaptureDevice.default(for: .video)
        guard let device, let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            Log.write("görüntülü arama: kamera açılamadı")
            session.commitConfiguration()
            return
        }
        session.addInput(input)

        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String:
                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(output) { session.addOutput(output) }
        session.commitConfiguration()
        configured = true
    }
}

extension CallCamera: AVCaptureVideoDataOutputSampleBufferDelegate {
    public func captureOutput(_ output: AVCaptureOutput,
                              didOutput sampleBuffer: CMSampleBuffer,
                              from connection: AVCaptureConnection) {
        guard let px = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame?(px)
    }
}
