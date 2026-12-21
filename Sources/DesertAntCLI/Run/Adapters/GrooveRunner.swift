import Foundation
import Groove

struct GrooveRunner: ModelRunner {
    let id = "groove"
    let inputKind = RunInputKind.file
    let options = [
        RunOption(name: "tempo", help: "The tempo in BPM, if you know it. Groove halves or doubles the beats it finds to match."),
        RunOption(name: "beats-per-bar", help: "Beats in a bar, from 2 to 16, if you know it. By default, Groove picks 3 or 4."),
        RunOption(name: "energy-rate", help: "Energy values per second in the JSON, from 1 to 50. Default 1."),
    ]

    private let model = Groove(directory: nil, cacheRoot: CacheLocation.cacheRootOverride)

    func isDownloaded() -> Bool { model.isDownloaded() }
    func download(_ progress: @escaping @Sendable (Double) -> Void) async throws {
        try await model.download(progress: progress)
    }

    func validate(_ arguments: RunArguments) throws {
        if let raw = arguments["tempo"] {
            guard let tempo = Double(raw), tempo.isFinite, tempo > 0 else {
                throw RunError("--tempo takes a number of beats per minute, such as 120.")
            }
        }
        if let raw = arguments["beats-per-bar"] {
            guard let meter = Int(raw), (2...16).contains(meter) else {
                throw RunError("--beats-per-bar takes a whole number from 2 to 16.")
            }
        }
        if let raw = arguments["energy-rate"] {
            guard let rate = Double(raw), rate >= 1, rate <= 50 else {
                throw RunError("--energy-rate takes a number from 1 to 50.")
            }
        }
    }

    func run(_ input: String, arguments: RunArguments, out: Output) async throws {
        guard FileManager.default.fileExists(atPath: input) else { throw RunError("no file at \(input).") }
        try validate(arguments)
        let progress = Progress(palette: out.palette, quiet: out.options.quiet)
        progress.update(nil, label: "reading audio")
        let samples = try await Media.decodeMono(input, sampleRate: GrooveReport.sampleRate)
        guard !samples.isEmpty else { throw RunError("\(input) has no audio.") }
        progress.update(nil, label: FirstLoad.label("groove"))
        let started = Date()
        let song = try await model.analyze(
            samples: samples, sampleRate: GrooveReport.sampleRate,
            options: Groove.Options(tempo: arguments.double("tempo"), beatsPerBar: arguments.int("beats-per-bar")))
        let processingSec = Date().timeIntervalSince(started)
        progress.finish()
        FirstLoad.done("groove")

        let report = GrooveReport(song: song)
        if out.isJSON {
            out.emit(report.document(input: input, processingSec: processingSec,
                                     energyRate: arguments.double("energy-rate") ?? 1))
            return
        }
        report.show(out: out)
        out.space()
        out.note("Groove analyzed \(Format.spoken(song.duration)) of music in \(Format.elapsed(processingSec)), "
                 + "\(Format.realtime(material: song.duration, elapsed: processingSec)).")
    }
}

/// What `groove` prints and emits for a `Song`: the summary a person or a chat model reads
/// first, then the full lists for `--json`.
struct GrooveReport {
    /// Groove's own rate, so the SDK doesn't resample again.
    static let sampleRate = 22_050.0

    let song: Song

    struct Document: Encodable {
        let input: String
        let durationSec: Double
        let processingSec: Double
        /// Beats per minute.
        let tempo: Double
        let beatsPerBar: Int
        let timeSignature: String
        let barCount: Int
        let beatCount: Int
        let sections: [SectionEntry]
        let drums: Drums
        let energy: EnergyEntry
        /// The time of each bar's first beat.
        let bars: [Double]
        let beats: [BeatEntry]
        let hits: [HitEntry]
    }
    struct SectionEntry: Encodable, Equatable {
        let start: Double
        let end: Double
        /// A letter per group: sections with the same letter sound like the same part of the song.
        let label: String
        let group: Int
        let energy: Double
        let change: Double
    }
    struct Drums: Encodable, Equatable {
        let kick: Drum
        let snare: Drum
        let hihat: Drum
    }
    struct Drum: Encodable, Equatable {
        let count: Int
        /// Hits per bar, over the bars from the first downbeat.
        let perBar: Double
        /// The beats of the bar this drum lands on in at least half the bars, such as [2, 4].
        let onBeats: [Int]
    }
    struct EnergyEntry: Encodable {
        let mean: Double
        let peakSec: Double
        /// Values per second in each curve.
        let rate: Double
        let overall: [Double]
        let low: [Double]
        let mid: [Double]
        let high: [Double]
    }
    struct BeatEntry: Encodable {
        let time: Double
        let bar: Int
        let beat: Int
        let strength: Double
    }
    struct HitEntry: Encodable {
        let time: Double
        let kind: String
        let strength: Double
    }

    var downbeats: [Double] { song.beats.filter { $0.isDownbeat && $0.bar >= 1 }.map(\.time) }

    var timeSignature: String { "\(song.beatsPerBar)/4" }

    /// The tempo as a person reads it: 120, or 92.5 when the half matters.
    var tempoText: String {
        let rounded = (song.tempo * 10).rounded() / 10
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.1f", rounded)
    }

    var sections: [SectionEntry] {
        song.sections.map {
            SectionEntry(start: round3($0.start), end: round3($0.end), label: Self.label($0.group),
                         group: $0.group, energy: round3($0.energy), change: round3($0.strength))
        }
    }

    static func label(_ group: Int) -> String {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        return group >= 0 && group < letters.count ? String(letters[group]) : "G\(group + 1)"
    }

    var drums: Drums {
        Drums(kick: drum(.kick), snare: drum(.snare), hihat: drum(.hihat))
    }

    func drum(_ kind: Hit.Kind) -> Drum {
        let hits = song.hits.filter { $0.kind == kind }
        let bars = max(downbeats.count, 1)
        let counted = song.beats.filter { $0.bar >= 1 }
        // Each hit counts toward the beat it falls on, within a sixth of a beat.
        var landed: [Int: Set<Int>] = [:]
        for hit in hits {
            guard let i = nearestBeat(to: hit.time) else { continue }
            let beat = song.beats[i]
            guard beat.bar >= 1, abs(hit.time - beat.time) <= gap(at: i) / 6 else { continue }
            landed[beat.beat, default: []].insert(beat.bar)
        }
        let barCount = Set(counted.map(\.bar)).count
        let onBeats = barCount == 0 ? [] : landed.filter { Double($0.value.count) >= Double(barCount) / 2 }.keys.sorted()
        return Drum(count: hits.count, perBar: round3(Double(hits.count) / Double(bars)), onBeats: onBeats)
    }

    private func nearestBeat(to time: Double) -> Int? {
        guard !song.beats.isEmpty else { return nil }
        var lo = 0, hi = song.beats.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if song.beats[mid].time < time { lo = mid + 1 } else { hi = mid }
        }
        if lo > 0, abs(song.beats[lo - 1].time - time) < abs(song.beats[lo].time - time) { return lo - 1 }
        return lo
    }

    private func gap(at i: Int) -> Double {
        let beats = song.beats
        if i + 1 < beats.count { return beats[i + 1].time - beats[i].time }
        if i > 0 { return beats[i].time - beats[i - 1].time }
        return 60 / max(song.tempo, 1)
    }

    /// Each energy band sampled `rate` times a second, from Groove's 50 a second.
    func energy(rate: Double) -> EnergyEntry {
        let rate = min(max(rate, 1), song.energy.fps > 0 ? song.energy.fps : 50)
        let count = max(Int((song.duration * rate).rounded(.up)), 1)
        func curve(_ band: Energy.Band) -> [Double] {
            (0..<count).map { round3(song.energy.value(at: Double($0) / rate, band: band)) }
        }
        let overall = song.energy.overall
        let mean = overall.isEmpty ? 0 : overall.reduce(0) { $0 + Double($1) } / Double(overall.count)
        let peak = overall.indices.max { overall[$0] < overall[$1] } ?? 0
        return EnergyEntry(mean: round3(mean), peakSec: round3(Double(peak) / max(song.energy.fps, 1)), rate: rate,
                           overall: curve(.overall), low: curve(.low), mid: curve(.mid), high: curve(.high))
    }

    func document(input: String, processingSec: Double, energyRate: Double) -> Document {
        Document(
            input: input, durationSec: round3(song.duration), processingSec: round3(processingSec),
            tempo: (song.tempo * 100).rounded() / 100, beatsPerBar: song.beatsPerBar, timeSignature: timeSignature,
            barCount: downbeats.count, beatCount: song.beats.count, sections: sections, drums: drums,
            energy: energy(rate: energyRate), bars: downbeats.map(round3),
            beats: song.beats.map { BeatEntry(time: round3($0.time), bar: $0.bar, beat: $0.beat, strength: round3($0.strength)) },
            hits: song.hits.map { HitEntry(time: round3($0.time), kind: $0.kind.rawValue, strength: round3($0.strength)) })
    }

    /// The lines a person reads: tempo and meter, the sections, the drums, and the energy.
    func lines(palette p: Palette, width: Int = 48) -> [String] {
        var lines: [String] = []
        let first = downbeats.first.map { ", first downbeat at \(String(format: "%.2fs", $0))" } ?? ""
        lines.append("\(p.bold("\(tempoText) BPM"))  \(timeSignature)  \(p.dim("\(downbeats.count) bars, \(song.beats.count) beats\(first)"))")
        guard !song.beats.isEmpty else { return [p.dim("no beat to follow")] }

        if !song.sections.isEmpty {
            lines.append("")
            let stampWidth = Format.stamp(song.duration).count
            for s in sections {
                let span = "\(Format.stamp(s.start).leftPadded(to: stampWidth)) to \(Format.stamp(s.end).leftPadded(to: stampWidth))"
                lines.append("\(p.time(span))  \(s.label)  \(p.dim("energy \(String(format: "%.2f", s.energy))"))")
            }
        }

        lines.append("")
        let d = drums
        let kinds = [("kick", d.kick), ("snare", d.snare), ("hi-hat", d.hihat)]
        let countWidth = kinds.map { String($0.1.count).count }.max() ?? 1
        for (name, drum) in kinds {
            let on = drum.onBeats.isEmpty ? "" : ", mostly on \(Self.beatList(drum.onBeats))"
            lines.append("\(name.padding(toLength: 6, withPad: " ", startingAt: 0))  "
                         + "\(String(drum.count).leftPadded(to: countWidth)) hits  "
                         + p.dim("\(String(format: "%.1f", drum.perBar)) a bar\(on)"))
        }

        lines.append("")
        lines.append("energy  \(Self.sparkline(song.energy.overall, width: width))")
        return lines
    }

    func show(out: Output) {
        for line in lines(palette: out.palette, width: min(max(Terminal.columns - 10, 24), 64)) { out.line(line) }
    }

    static func beatList(_ beats: [Int]) -> String {
        let names = beats.map(String.init)
        switch names.count {
        case 1: return "beat \(names[0])"
        case 2: return "beats \(names[0]) and \(names[1])"
        default: return "beats \(names.dropLast().joined(separator: ", ")), and \(names.last!)"
        }
    }

    /// The curve as block characters, one per stretch of the song, the mean of the stretch.
    static func sparkline(_ values: [Float], width: Int) -> String {
        let blocks = Array("\u{2581}\u{2582}\u{2583}\u{2584}\u{2585}\u{2586}\u{2587}\u{2588}")
        guard !values.isEmpty, width > 0 else { return "" }
        let cells = min(width, values.count)
        return String((0..<cells).map { cell in
            let a = cell * values.count / cells, b = max((cell + 1) * values.count / cells, a + 1)
            let v = values[a..<b].reduce(0) { $0 + Double($1) } / Double(b - a)
            return blocks[min(max(Int((v * Double(blocks.count - 1)).rounded()), 0), blocks.count - 1)]
        })
    }
}

private func round3(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }
