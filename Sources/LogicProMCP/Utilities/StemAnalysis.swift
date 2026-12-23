import Accelerate
import AVFoundation
import Foundation
import MCP

/// Compares exported tracks band by band to show which ones crowd the same frequencies.
/// Works on files only; it never touches Logic.
enum StemAnalysis {
    static let bands: [(low: Double, high: Double)] = [
        (20, 60), (60, 120), (120, 250), (250, 500), (500, 2000), (2000, 6000), (6000, 16000),
    ]
    /// Tracks this close to the loudest one in a band compete with it.
    static let clashMargin = 6.0
    /// Below this a band is too quiet to matter.
    static let floor = -40.0

    struct Request {
        let folder: String
        let startBar, endBar, tempo, beatsPerBar, leadIn: Double

        var startSeconds: Double { ((startBar - 1) * beatsPerBar + leadIn) * 60 / tempo }
        var seconds: Double { (endBar - startBar) * beatsPerBar * 60 / tempo }

        static func parse(_ params: [String: Value]) -> Validation<Request> {
            guard let raw = params["folder"]?.stringValue, !raw.isEmpty else { return .failure("folder is required") }
            var values: [Double] = []
            let fields: [(String, Double?, ClosedRange<Double>)] = [
                ("start_bar", nil, 1...10_000), ("end_bar", nil, 1...10_000), ("tempo", nil, 5...990),
                ("beats_per_bar", 4, 1...32), ("lead_in_beats", 0, 0...1000),
            ]
            for (key, fallback, range) in fields {
                switch InputValidation.double(params, keys: [key], default: fallback, range: range, label: key) {
                case .success(let value): values.append(value)
                case .failure(let message): return .failure(message)
                }
            }
            let request = Request(
                folder: (raw as NSString).expandingTildeInPath,
                startBar: values[0], endBar: values[1], tempo: values[2], beatsPerBar: values[3], leadIn: values[4]
            )
            guard request.endBar > request.startBar else { return .failure("end_bar must be after start_bar") }
            guard request.seconds <= 600 else { return .failure("Choose a section of 10 minutes or less") }
            return .success(request)
        }
    }

    struct Stem {
        let name: String
        /// RMS level per band in dBFS.
        let levels: [Double]
        let peak: Double
        /// Left minus right, in dB.
        let balance: Double
    }

    static func run(_ request: Request) -> Validation<String> {
        let folder = URL(fileURLWithPath: request.folder)
        guard let entries = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            return .failure("Cannot read the folder \(request.folder)")
        }
        let files = entries.filter { ["wav", "aif", "aiff", "caf"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else { return .failure("No WAV, AIFF or CAF files in \(request.folder)") }
        guard files.count <= 128 else { return .failure("More than 128 audio files in \(request.folder)") }
        var stems: [Stem] = []
        var skipped: [String] = []
        for file in files {
            let name = file.deletingPathExtension().lastPathComponent
            guard let audio = try? read(file, from: request.startSeconds, seconds: request.seconds) else {
                skipped.append(name)
                continue
            }
            if let stem = measure(name: name, left: audio.left, right: audio.right, rate: audio.rate) { stems.append(stem) }
        }
        return .success(report(stems, request: request, skipped: skipped))
    }

    /// Samples of the section, padded with silence where the file is shorter.
    private static func read(
        _ url: URL, from start: Double, seconds: Double
    ) throws -> (left: [Float], right: [Float], rate: Double) {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let rate = format.sampleRate
        let wanted = Int(seconds * rate)
        let first = AVAudioFramePosition(start * rate)
        var left = [Float](repeating: 0, count: wanted)
        guard first < file.length else { return (left, left, rate) }
        let count = AVAudioFrameCount(min(Int64(wanted), file.length - first))
        guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else {
            throw CocoaError(.fileReadUnknown)
        }
        file.framePosition = first
        try file.read(into: buffer, frameCount: count)
        guard let data = buffer.floatChannelData else { throw CocoaError(.fileReadUnknown) }
        var right = left
        let last = format.channelCount > 1 ? 1 : 0
        for index in 0..<Int(buffer.frameLength) {
            left[index] = data[0][index]
            right[index] = data[last][index]
        }
        return (left, right, rate)
    }

    /// Nil for a track that is silent in the section.
    static func measure(name: String, left: [Float], right: [Float], rate: Double) -> Stem? {
        let peak = Double(max(vDSP.maximumMagnitude(left), vDSP.maximumMagnitude(right)))
        guard peak > 0.0003, left.count == right.count else { return nil }
        let powerLeft = Double(vDSP.meanSquare(left)), powerRight = Double(vDSP.meanSquare(right))
        let spectra = zip(bandPower(left, rate: rate), bandPower(right, rate: rate)).map { ($0 + $1) / 2 }
        return Stem(
            name: name, levels: spectra.map(decibels), peak: 2 * decibels(peak),
            balance: decibels(powerLeft) - decibels(powerRight)
        )
    }

    private static func decibels(_ power: Double) -> Double { 10 * log10(power + 1e-12) }

    /// Mean square per band, averaged over half-overlapping Hann windows.
    static func bandPower(_ samples: [Float], rate: Double) -> [Double] {
        let size = 16_384, half = size / 2
        var totals = [Double](repeating: 0, count: bands.count)
        guard let fft = vDSP.FFT(log2n: 14, radix: .radix2, ofType: DSPSplitComplex.self) else { return totals }
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
        let padded = samples.count < size ? samples + [Float](repeating: 0, count: size - samples.count) : samples
        var power = [Double](repeating: 0, count: half)
        var frames = 0
        var realIn = [Float](repeating: 0, count: half), imagIn = realIn, realOut = realIn, imagOut = realIn
        for start in stride(from: 0, through: padded.count - size, by: half) {
            for index in 0..<half {
                realIn[index] = padded[start + 2 * index] * window[2 * index]
                imagIn[index] = padded[start + 2 * index + 1] * window[2 * index + 1]
            }
            realIn.withUnsafeMutableBufferPointer { ri in
                imagIn.withUnsafeMutableBufferPointer { ii in
                    realOut.withUnsafeMutableBufferPointer { ro in
                        imagOut.withUnsafeMutableBufferPointer { io in
                            let input = DSPSplitComplex(realp: ri.baseAddress!, imagp: ii.baseAddress!)
                            var output = DSPSplitComplex(realp: ro.baseAddress!, imagp: io.baseAddress!)
                            fft.forward(input: input, output: &output)
                        }
                    }
                }
            }
            for bin in 1..<half { power[bin] += Double(realOut[bin] * realOut[bin] + imagOut[bin] * imagOut[bin]) }
            frames += 1
        }
        // vDSP's real FFT is scaled by 2; one-sided bins hold half the power; Hann's mean square is 3/8.
        let scale = 2 / (4 * Double(size) * Double(size) * 0.375 * Double(frames))
        for (band, edge) in bands.enumerated() {
            for bin in 1..<half {
                let frequency = Double(bin) * rate / Double(size)
                if frequency >= edge.low, frequency < edge.high { totals[band] += power[bin] * scale }
            }
        }
        return totals
    }

    /// Per band, the tracks within `clashMargin` of the loudest, loudest first.
    static func clashes(_ stems: [Stem]) -> [(band: Int, stems: [Stem])] {
        bands.indices.compactMap { band in
            let ranked = stems.sorted { $0.levels[band] > $1.levels[band] }
            guard let top = ranked.first?.levels[band], top > floor else { return nil }
            let close = ranked.filter { top - $0.levels[band] <= clashMargin }
            return close.count > 1 ? (band, close) : nil
        }
    }

    private static func label(_ band: Int) -> String {
        "\(Int(bands[band].low))-\(Int(bands[band].high)) Hz"
    }

    private static func report(_ stems: [Stem], request: Request, skipped: [String]) -> String {
        let format = { (value: Double) in String(format: "%.1f", value) }
        var lines = ["Bars \(format(request.startBar)) to \(format(request.endBar)), RMS dBFS per band "
            + "(\(bands.indices.map(label).joined(separator: " | "))), before the master channel"]
        lines += stems.map { stem in
            "\(stem.name): \(stem.levels.map { $0 < -90 ? "-" : format($0) }.joined(separator: " | "))"
                + " ; peak \(format(stem.peak)), L-R \(format(stem.balance))"
        }
        if stems.isEmpty { lines.append("Every track is silent there.") }
        let found = clashes(stems)
        lines.append(found.isEmpty ? "No clashes." : "Clashes (within \(Int(clashMargin)) dB of the loudest):")
        lines += found.map { clash in
            "\(label(clash.band)): "
                + clash.stems.map { "\($0.name) \(format($0.levels[clash.band]))" }.joined(separator: ", ")
        }
        lines.append("Averages over the section: tracks that take turns can still be listed as a clash.")
        if !skipped.isEmpty { lines.append("Could not read: \(skipped.joined(separator: ", "))") }
        return lines.joined(separator: "\n")
    }
}
