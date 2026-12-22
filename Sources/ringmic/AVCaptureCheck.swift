import AVFoundation
import Foundation

/// `ringmic avcapture --seconds 8 --save out.m4a`: record the Chiplet Ring microphone the way QuickTime does
/// (AVCaptureSession + AVCaptureAudioFileOutput), to verify what real apps receive.
final class CaptureRecorder: NSObject, AVCaptureFileOutputRecordingDelegate {
    let done = DispatchSemaphore(value: 0)
    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL, from connections: [AVCaptureConnection], error: Error?) {
        if let e = error { log("录音结束（\(e.localizedDescription)）") }
        done.signal()
    }
}

func cmdAVCapture() throws {
    let uid = opt("device") ?? AudioDevice.chipletMicUID
    let devs = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
    print("AVFoundation 看到的麦克风：" + devs.map { "\($0.localizedName) [\($0.uniqueID)]" }.joined(separator: "，"))
    guard let dev = AVCaptureDevice(uniqueID: uid) else { throw CLIError("AVFoundation 找不到 \(uid)") }
    let session = AVCaptureSession()
    session.addInput(try AVCaptureDeviceInput(device: dev))
    let out = AVCaptureAudioFileOutput()
    session.addOutput(out)
    let url = URL(fileURLWithPath: opt("save") ?? capturesRoot().appendingPathComponent("avcapture.m4a").path)
    try? FileManager.default.removeItem(at: url)
    session.startRunning()
    let rec = CaptureRecorder()
    out.startRecording(to: url, outputFileType: .m4a, recordingDelegate: rec)
    log("开始用 AVCaptureSession 录 \(dev.localizedName) → \(url.path)")
    Thread.sleep(forTimeInterval: num("seconds", 8))
    out.stopRecording(); _ = rec.done.wait(timeout: .now() + 5); session.stopRunning()
    print("已保存 \(url.path)")
}
