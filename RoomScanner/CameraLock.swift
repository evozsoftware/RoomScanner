import ARKit
import AVFoundation

/// Locks the camera's white balance while scanning, so every photo has the same color balance and
/// the texture shows fewer color steps between photos. Exposure stays automatic (the texture
/// builder evens out brightness with per-photo gains).
enum CameraLock {
    /// Locks white balance: at `gains` when given (resuming a scan), otherwise at the current automatic
    /// value. Returns the locked gains, or nil when the camera doesn't allow locking.
    @discardableResult
    static func lockWhiteBalance(at gains: AVCaptureDevice.WhiteBalanceGains? = nil) -> AVCaptureDevice.WhiteBalanceGains? {
        guard let device = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera,
              device.isWhiteBalanceModeSupported(.locked)
        else { return nil }
        do {
            try device.lockForConfiguration()
        } catch {
            return nil
        }
        defer { device.unlockForConfiguration() }
        if let gains {
            let maxGain = device.maxWhiteBalanceGain
            var clamped = gains
            clamped.redGain = min(max(gains.redGain, 1), maxGain)
            clamped.greenGain = min(max(gains.greenGain, 1), maxGain)
            clamped.blueGain = min(max(gains.blueGain, 1), maxGain)
            device.setWhiteBalanceModeLocked(with: clamped, completionHandler: nil)
            return clamped
        }
        device.whiteBalanceMode = .locked
        return device.deviceWhiteBalanceGains
    }

    /// Returns to automatic white balance (camera preview, Start over).
    static func unlock() {
        guard let device = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera,
              device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance)
        else { return }
        do {
            try device.lockForConfiguration()
            device.whiteBalanceMode = .continuousAutoWhiteBalance
            device.unlockForConfiguration()
        } catch {}
    }
}
