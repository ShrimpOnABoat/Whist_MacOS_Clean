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
    private var capture: (output: AVCaptureVideoDataOutput, device: AVCaptureDevice)?
    private var framing = CameraFraming()
    private var cropper = CameraFrameCropper()

    init(source: RTCVideoSource) {
        self.source = source
        capturer = RTCVideoCapturer(delegate: source)
        super.init()
        let side = CameraFrameCropper.outputSide
        source.adaptOutputFormat(toWidth: side, height: side, fps: 15)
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
                        self.capture = (output, device)
                        self.framing = CameraFraming()
                    }
                    session.startRunning()
                    guard session.isRunning else {
                        self.frameQueue.sync { self.capture = nil }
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
                self.frameQueue.sync { self.capture = nil }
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
        guard let capture, output === capture.output, let pixelBuffer = sample.imageBuffer else { return }
        let timestamp = sample.presentationTimeStamp
        guard timestamp.isNumeric else { return }
        let timeNs = timestamp.convertScale(1_000_000_000, method: .default).value
        let size = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        let crop = framing.crop(in: size, at: timeNs, centerStageActive: capture.device.isCenterStageActive) {
            let request = VNDetectFaceRectanglesRequest()
            let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up)
            try? handler.perform([request])
            return request.results?.map(\.boundingBox) ?? []
        }
        guard let framed = cropper.render(pixelBuffer, crop: crop) else { return }
        source.capturer(capturer, didCapture: RTCVideoFrame(buffer: framed, rotation: ._0, timeStampNs: timeNs))
    }
}

private struct CameraFraming {
    private var frameSize = CGSize.zero
    private var lastFrameTime = Int64.min
    private var nextDetection = Int64.min
    private var trackedFace: (box: CGRect, time: Int64)?
    private var previousCrop: CGRect?

    mutating func crop(in size: CGSize, at time: Int64, centerStageActive: Bool,
                       detectFaces: () -> [CGRect]) -> CGRect {
        if size != frameSize || time < lastFrameTime {
            self = CameraFraming()
            frameSize = size
        }
        lastFrameTime = time

        let shortSide = min(size.width, size.height)
        let wideCrop = CGRect(x: (size.width - shortSide) / 2, y: (size.height - shortSide) / 2,
                              width: shortSide, height: shortSide)
        if centerStageActive {
            // The camera already pans and zooms this feed.
            trackedFace = nil
            nextDetection = time
            previousCrop = wideCrop
            return wideCrop
        }

        if time >= nextDetection {
            nextDetection = time + 250_000_000
            updateFace(detectFaces(), at: time)
        }

        var desired = wideCrop
        if let face = trackedFace?.box {
            let faceSide = max(face.width * size.width, face.height * size.height)
            // Leave room around the face inside the circular portrait and cap the zoom at about 1.4×.
            let side = min(shortSide, max(shortSide * 0.72, faceSide * 2.25))
            // Vision boxes use a bottom-left origin. Pixel-buffer crops use top-left.
            let x = min(max(face.midX * size.width - side / 2, 0), size.width - side)
            let y = min(max((1 - face.midY) * size.height - side / 2, 0), size.height - side)
            desired = CGRect(x: x, y: y, width: side, height: side)
        }

        let previous = previousCrop ?? wideCrop
        let smoothing = 0.15
        let side = previous.width + (desired.width - previous.width) * smoothing
        let crop = CGRect(x: previous.minX + (desired.minX - previous.minX) * smoothing,
                          y: previous.minY + (desired.minY - previous.minY) * smoothing,
                          width: side, height: side)
        previousCrop = crop
        return crop
    }

    private mutating func updateFace(_ faces: [CGRect], at time: Int64) {
        if let trackedFace, time - trackedFace.time >= 750_000_000 {
            self.trackedFace = nil
        }
        let previous = trackedFace?.box
        let candidates = previous.map { face in
            let searchArea = face.insetBy(dx: -0.05, dy: -0.05)
            return faces.filter { searchArea.intersects($0) }
        } ?? faces
        let center = previous.map { CGPoint(x: $0.midX, y: $0.midY) } ?? CGPoint(x: 0.5, y: 0.5)
        if let face = candidates.max(by: { score($0, near: center) < score($1, near: center) }) {
            trackedFace = (face, time)
        }
    }

    private func score(_ face: CGRect, near center: CGPoint) -> CGFloat {
        let distance = hypot(face.midX - center.x, face.midY - center.y)
        return face.width * face.height / (0.2 + distance)
    }
}

private struct CameraFrameCropper {
    static let outputSide: Int32 = 320

    private var pool: CVPixelBufferPool?
    private var poolFormat: OSType?
    private var scratch: [UInt8] = []

    mutating func render(_ input: CVPixelBuffer, crop: CGRect) -> RTCCVPixelBuffer? {
        let outputSide = Self.outputSide
        let side = Int32(crop.width.rounded()) & ~1
        guard side > 0 else { return nil }
        // NV12 needs an even crop origin and size for chroma alignment.
        let x = min(Int32(crop.minX.rounded()), Int32(CVPixelBufferGetWidth(input)) - side) & ~1
        let y = min(Int32(crop.minY.rounded()), Int32(CVPixelBufferGetHeight(input)) - side) & ~1
        let format = CVPixelBufferGetPixelFormatType(input)
        if pool == nil || poolFormat != format {
            let attributes: [String: Any] = [
                kCVPixelBufferWidthKey as String: outputSide,
                kCVPixelBufferHeightKey as String: outputSide,
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            pool = nil
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess else {
                return nil
            }
            poolFormat = format
        }
        var output: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess,
              let output else { return nil }

        // Give the preview and encoder the same already-cropped pixels, even when WebRTC adapts resolution.
        let cropped = RTCCVPixelBuffer(pixelBuffer: input, adaptedWidth: outputSide, adaptedHeight: outputSide,
                                       cropWidth: side, cropHeight: side, cropX: x, cropY: y)
        let scratchSize = Int(cropped.bufferSizeForCroppingAndScaling(toWidth: outputSide, height: outputSide))
        if scratch.count < scratchSize {
            scratch = [UInt8](repeating: 0, count: scratchSize)
        }
        let success = scratch.withUnsafeMutableBufferPointer { bytes in
            cropped.cropAndScale(to: output, withTempBuffer: bytes.baseAddress)
        }
        guard success else { return nil }
        return RTCCVPixelBuffer(pixelBuffer: output)
    }
}
