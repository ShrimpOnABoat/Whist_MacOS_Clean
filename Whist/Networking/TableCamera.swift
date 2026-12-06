import AVFoundation
import Vision
import WebRTC

/// Crops camera frames before encoding. Face coordinates stay on this Mac.
final class TableCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private enum CaptureError: Error {
        case deviceUnavailable, cannotAddInput, cannotAddOutput, unsupportedPixelFormat, cannotStart
    }

    private let source: RTCVideoSource
    private let capturer: RTCVideoCapturer
    private let sessionQueue = DispatchQueue(label: "Whist.TableCamera.session")
    private let frameQueue = DispatchQueue(label: "Whist.TableCamera.frames")
    private var session: AVCaptureSession? // sessionQueue

    // These are accessed on frameQueue.
    private var activeOutput: AVCaptureVideoDataOutput?
    private var nextDetection: Int64 = 0
    private var target: CGRect?
    private var framing: CGRect?

    init(source: RTCVideoSource) {
        self.source = source
        capturer = RTCVideoCapturer(delegate: source)
        super.init()
        source.adaptOutputFormat(toWidth: 320, height: 320, fps: 15)
    }

    func startCapture(deviceID: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sessionQueue.async {
                do {
                    guard let device = AVCaptureDevice(uniqueID: deviceID), device.isConnected else {
                        throw CaptureError.deviceUnavailable
                    }
                    let session = AVCaptureSession()
                    let output = try self.configure(session, with: device)
                    self.frameQueue.sync {
                        self.activeOutput = output
                        self.nextDetection = 0
                        self.target = nil
                        self.framing = nil
                    }
                    session.startRunning()
                    guard session.isRunning else {
                        self.frameQueue.sync { self.activeOutput = nil }
                        throw CaptureError.cannotStart
                    }
                    self.session = session
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func stopCapture() async {
        await withCheckedContinuation { continuation in
            sessionQueue.async {
                self.frameQueue.sync { self.activeOutput = nil }
                self.session?.stopRunning()
                self.session = nil
                continuation.resume()
            }
        }
    }

    private func configure(_ session: AVCaptureSession, with device: AVCaptureDevice) throws -> AVCaptureVideoDataOutput {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw CaptureError.cannotAddInput }
        session.addInput(input)

        // Let AVFoundation negotiate the device's actual frame rate, including
        // fractional rates. WebRTC separately limits the transmitted video.
        if session.canSetSessionPreset(.vga640x480) {
            session.sessionPreset = .vga640x480
        } else if session.canSetSessionPreset(.medium) {
            session.sessionPreset = .medium
        }

        let output = AVCaptureVideoDataOutput()
        guard session.canAddOutput(output) else { throw CaptureError.cannotAddOutput }
        session.addOutput(output)
        let preferred: [OSType] = [
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_32BGRA
        ]
        guard let pixelFormat = preferred.first(where: { output.availableVideoPixelFormatTypes.contains($0) })
        else { throw CaptureError.unsupportedPixelFormat }
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: frameQueue)
        return output
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard output === activeOutput, let pixelBuffer = sample.imageBuffer else { return }
        let timestamp = sample.presentationTimeStamp
        guard timestamp.isNumeric else { return }
        let timeNs = timestamp.convertScale(1_000_000_000, method: .default).value
        frame(pixelBuffer, timeNs: timeNs)
    }

    private func frame(_ pixelBuffer: CVPixelBuffer, timeNs: Int64) {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        if timeNs >= nextDetection {
            nextDetection = timeNs + 250_000_000
            let request = VNDetectFaceRectanglesRequest()
            let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up)
            try? handler.perform([request])
            let faces = request.results?.map(\.boundingBox) ?? []
            let face = faces.max { score($0) < score($1) }
            target = face.map {
                CGRect(x: $0.minX * Double(width), y: (1 - $0.maxY) * Double(height),
                       width: $0.width * Double(width), height: $0.height * Double(height))
            }
        }

        let shortSide = Double(min(width, height))
        let size = target.map { min(shortSide, max(shortSide * 0.46, max($0.width, $0.height) * 1.7)) } ?? shortSide
        let x = target?.midX ?? Double(width) / 2
        let y = target?.midY ?? Double(height) / 2
        let desired = CGRect(x: x - size / 2, y: y - size / 2, width: size, height: size)
        let previous = framing ?? desired
        let smoothed = CGRect(x: previous.minX + (desired.minX - previous.minX) * 0.15,
                              y: previous.minY + (desired.minY - previous.minY) * 0.15,
                              width: previous.width + (desired.width - previous.width) * 0.15,
                              height: previous.height + (desired.height - previous.height) * 0.15)
        framing = smoothed
        let side = min(Int(smoothed.width), width, height) & ~1
        guard side > 0 else { return }
        let cropX = min(max(0, Int(smoothed.minX)), width - side) & ~1
        let cropY = min(max(0, Int(smoothed.minY)), height - side) & ~1
        let output = Int32(min(side, 320))
        let cropped = RTCCVPixelBuffer(pixelBuffer: pixelBuffer, adaptedWidth: output, adaptedHeight: output,
                                       cropWidth: Int32(side), cropHeight: Int32(side),
                                       cropX: Int32(cropX), cropY: Int32(cropY))
        source.capturer(capturer, didCapture: RTCVideoFrame(buffer: cropped, rotation: ._0, timeStampNs: timeNs))
    }

    private func score(_ face: CGRect) -> Double {
        let distance = hypot(face.midX - 0.5, face.midY - 0.5)
        return face.width * face.height / (0.2 + distance)
    }
}
