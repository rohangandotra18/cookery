import AVFoundation

/// Picks the rear camera to open.
///
/// Named for the depth pipeline it was written for; that pipeline is gone and
/// this is the one part of it still worth having — `AVCaptureDevice.default(for:)`
/// alone returns the plain wide-angle lens on phones that have better.
enum ScanCameraDevice {
  static func bestBackCamera() -> AVCaptureDevice? {
    let types: [AVCaptureDevice.DeviceType] = [
      .builtInLiDARDepthCamera,
      .builtInDualWideCamera,
      .builtInDualCamera,
      .builtInWideAngleCamera,
    ]
    for type in types {
      if let device = AVCaptureDevice.default(type, for: .video, position: .back) {
        return device
      }
    }
    return AVCaptureDevice.default(for: .video)
  }
}
