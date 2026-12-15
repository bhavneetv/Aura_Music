import Flutter
import UIKit
import CoreHaptics
import AVFoundation

/// Native iOS bridge for Music Haptics:
/// 1. Low-latency Core Haptics (CHHapticEngine) transient kicks and shaped continuous bass swells.
/// 2. Hardware-accelerated AVAssetReader decoding to mono 16-bit PCM for background DSP analysis.
public class MusicHapticsPlugin: NSObject, FlutterPlugin {
    private var engine: CHHapticEngine?
    private var engineReady = false
    private var activeContinuousPlayer: CHHapticAdvancedPatternPlayer?
    private let decodeQueue = DispatchQueue(label: "com.example.music_app.haptic_decode", qos: .userInitiated)

    public static func register(with registrar: FlutterPluginRegistrar) {
        let instance = MusicHapticsPlugin()
        let channel = FlutterMethodChannel(
            name: "com.example.music_app/music_haptics",
            binaryMessenger: registrar.messenger()
        )
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "getCapabilities":
            let supportsHaptics = CHHapticEngine.capabilitiesForHardware().supportsHaptics
            result([
                "hasVibrator": supportsHaptics,
                "hasAmplitudeControl": supportsHaptics,
                "supportsComposition": supportsHaptics,
                "supportsCoreHaptics": supportsHaptics
            ])

        case "prepare":
            result(ensureEngineStarted())

        case "playTransient":
            let args = call.arguments as? [String: Any]
            let intensity = (args?["intensity"] as? Double ?? 0.5).clamped(to: 0.0...1.0)
            let sharpness = (args?["sharpness"] as? Double ?? 0.25).clamped(to: 0.0...1.0)
            result(playTransient(intensity: Float(intensity), sharpness: Float(sharpness)))

        case "playContinuous":
            let args = call.arguments as? [String: Any]
            let intensity = (args?["intensity"] as? Double ?? 0.25).clamped(to: 0.0...1.0)
            let durationMs = max(20, min(1500, args?["durationMs"] as? Int ?? 140))
            let sharpness = (args?["sharpness"] as? Double ?? 0.16).clamped(to: 0.0...1.0)
            result(playContinuous(intensity: Float(intensity), durationMs: durationMs, sharpness: Float(sharpness)))

        case "stop":
            stopActiveHaptics()
            result(nil)

        case "decodeToMonoPcm":
            guard let args = call.arguments as? [String: Any],
                  let inputPath = args["inputPath"] as? String,
                  let outputPath = args["outputPath"] as? String else {
                result(FlutterError(code: "INVALID_ARGS", message: "inputPath and outputPath are required", details: nil))
                return
            }
            let targetSampleRate = args["targetSampleRate"] as? Int ?? 22050
            decodeQueue.async {
                do {
                    let meta = try self.decodeAudioToMonoPcm(
                        inputPath: inputPath,
                        outputPath: outputPath,
                        targetSampleRate: targetSampleRate
                    )
                    DispatchQueue.main.async {
                        result(meta)
                    }
                } catch {
                    DispatchQueue.main.async {
                        result(FlutterError(code: "DECODE_ERROR", message: error.localizedDescription, details: nil))
                    }
                }
            }

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - Core Haptics Engine

    @discardableResult
    private func ensureEngineStarted() -> Bool {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else {
            return false
        }

        if engine == nil {
            do {
                let hapticEngine = try CHHapticEngine()
                // Essential: keep audio session dedicated to music playback without ducking/muting.
                hapticEngine.playsHapticsOnly = true
                hapticEngine.isAutoShutdownEnabled = true

                hapticEngine.stoppedHandler = { [weak self] _ in
                    self?.engineReady = false
                }
                hapticEngine.resetHandler = { [weak self] in
                    guard let self = self else { return }
                    do {
                        try self.engine?.start()
                        self.engineReady = true
                    } catch {
                        self.engineReady = false
                    }
                }
                engine = hapticEngine
            } catch {
                return false
            }
        }

        if !engineReady {
            do {
                try engine?.start()
                engineReady = true
            } catch {
                engineReady = false
                return false
            }
        }

        return true
    }

    private func playTransient(intensity: Float, sharpness: Float) -> Bool {
        guard ensureEngineStarted(), let engine = engine else { return false }

        // Refined musical ceiling: tactile and tight, never harsh.
        let shapedIntensity = (0.14 + intensity * 0.70).clamped(to: 0.12...0.86)
        let shapedSharpness = (0.12 + sharpness * 0.28).clamped(to: 0.10...0.45)

        let event = CHHapticEvent(
            eventType: .hapticTransient,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: shapedIntensity),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: shapedSharpness)
            ],
            relativeTime: 0
        )

        do {
            let pattern = try CHHapticPattern(events: [event], parameters: [])
            let player = try engine.makePlayer(with: pattern)
            try player.start(atTime: CHHapticTimeImmediate)
            return true
        } catch {
            engineReady = false
            return false
        }
    }

    private func playContinuous(intensity: Float, durationMs: Int, sharpness: Float) -> Bool {
        guard ensureEngineStarted(), let engine = engine else { return false }

        // Cancel any previous continuous swell cleanly before starting a new one.
        if let active = activeContinuousPlayer {
            try? active.stop(atTime: CHHapticTimeImmediate)
            activeContinuousPlayer = nil
        }

        let durationSec = TimeInterval(durationMs) / 1000.0
        let peakIntensity = (0.08 + intensity * 0.34).clamped(to: 0.08...0.45)
        let shapedSharpness = (0.08 + sharpness * 0.18).clamped(to: 0.05...0.28)

        let event = CHHapticEvent(
            eventType: .hapticContinuous,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: peakIntensity),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: shapedSharpness)
            ],
            relativeTime: 0,
            duration: durationSec
        )

        // Smooth fade-in and fade-out envelope so bass swells feel fluid.
        let fadeTime = min(0.035, durationSec * 0.3)
        let curve = CHHapticParameterCurve(
            parameterID: .hapticIntensityControl,
            controlPoints: [
                CHHapticParameterCurve.ControlPoint(relativeTime: 0.0, value: 0.25),
                CHHapticParameterCurve.ControlPoint(relativeTime: fadeTime, value: 1.0),
                CHHapticParameterCurve.ControlPoint(relativeTime: max(fadeTime, durationSec - fadeTime), value: 0.85),
                CHHapticParameterCurve.ControlPoint(relativeTime: durationSec, value: 0.0)
            ],
            relativeTime: 0
        )

        do {
            let pattern = try CHHapticPattern(events: [event], parameterCurves: [curve])
            let player = try engine.makeAdvancedPlayer(with: pattern)
            activeContinuousPlayer = player
            try player.start(atTime: CHHapticTimeImmediate)
            return true
        } catch {
            engineReady = false
            return false
        }
    }

    private func stopActiveHaptics() {
        if let active = activeContinuousPlayer {
            try? active.stop(atTime: CHHapticTimeImmediate)
            activeContinuousPlayer = nil
        }
    }

    // MARK: - AVAssetReader Mono PCM Decoder

    private func decodeAudioToMonoPcm(
        inputPath: String,
        outputPath: String,
        targetSampleRate: Int
    ) throws -> [String: Any] {
        let inputURL = URL(fileURLWithPath: inputPath)
        let outputURL = URL(fileURLWithPath: outputPath)

        let asset = AVURLAsset(url: inputURL)
        let audioTracks = asset.tracks(withMediaType: .audio)
        guard !audioTracks.isEmpty else {
            throw NSError(
                domain: "MusicHaptics",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "No audio track found in \(inputPath)"]
            )
        }

        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(targetSampleRate),
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]

        let readerOutput = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: outputSettings)
        readerOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerOutput) else {
            throw NSError(
                domain: "MusicHaptics",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Cannot attach AVAssetReaderAudioMixOutput"]
            )
        }
        reader.add(readerOutput)

        let parentDir = outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: outputPath) {
            try FileManager.default.removeItem(at: outputURL)
        }
        FileManager.default.createFile(atPath: outputPath, contents: nil)
        let fileHandle = try FileHandle(forWritingTo: outputURL)
        defer { try? fileHandle.close() }

        guard reader.startReading() else {
            throw reader.error ?? NSError(
                domain: "MusicHaptics",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "AVAssetReader failed to start"]
            )
        }

        var totalBytesWritten: Int64 = 0
        while reader.status == .reading {
            guard let sampleBuffer = readerOutput.copyNextSampleBuffer() else {
                break
            }
            if let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) {
                let length = CMBlockBufferGetDataLength(blockBuffer)
                if length > 0 {
                    var data = Data(count: length)
                    data.withUnsafeMutableBytes { ptr in
                        if let baseAddress = ptr.baseAddress {
                            CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: baseAddress)
                        }
                    }
                    fileHandle.write(data)
                    totalBytesWritten += Int64(length)
                }
            }
            CMSampleBufferInvalidate(sampleBuffer)
        }

        if reader.status == .failed {
            throw reader.error ?? NSError(
                domain: "MusicHaptics",
                code: -4,
                userInfo: [NSLocalizedDescriptionKey: "AVAssetReader failed during decoding"]
            )
        }

        let sampleCount = totalBytesWritten / 2
        let durationMs = Int((Double(sampleCount) * 1000.0) / Double(targetSampleRate))
        return [
            "sampleRate": targetSampleRate,
            "sampleCount": sampleCount,
            "durationMs": durationMs
        ]
    }
}

private extension Comparable {
    func clamped(to limits: ClosedRange<Self>) -> Self {
        return min(max(self, limits.lowerBound), limits.upperBound)
    }
}
