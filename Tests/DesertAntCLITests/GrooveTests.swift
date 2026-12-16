import Foundation
import Groove
import XCTest
@testable import DesertAntCLI

final class GrooveTests: XCTestCase {
    /// A song in 4/4 at `bpm`: the kick on 1 and 3, the snare on 2 and 4, a hi-hat on every
    /// beat, two sections that come back as A B A, and energy that rises through the song.
    private func song(bpm: Double = 120, bars: Int = 8, meter: Int = 4) -> Song {
        let gap = 60 / bpm
        let first = 0.5
        var beats: [Beat] = []
        var hits: [Hit] = []
        // One pickup beat before the first downbeat.
        beats.append(Beat(time: first - gap, bar: 0, beat: meter, strength: 0.9))
        for i in 0..<(bars * meter) {
            let time = first + Double(i) * gap
            let beat = i % meter + 1
            beats.append(Beat(time: time, bar: i / meter + 1, beat: beat, strength: 0.99))
            hits.append(Hit(time: time + 0.01, kind: .hihat, strength: 0.8))
            if meter == 4 {
                hits.append(Hit(time: time, kind: beat % 2 == 1 ? .kick : .snare, strength: 0.95))
            }
        }
        let duration = first + Double(bars * meter) * gap
        let third = duration / 3
        let sections = [
            Section(start: 0, end: third, index: 0, group: 0, strength: 1, energy: 0.3),
            Section(start: third, end: 2 * third, index: 1, group: 1, strength: 0.8, energy: 0.7),
            Section(start: 2 * third, end: duration, index: 2, group: 0, strength: 0.6, energy: 0.35),
        ]
        let frames = Int(duration * 50)
        let curve = (0..<frames).map { Float($0) / Float(max(frames - 1, 1)) }
        let energy = Energy(fps: 50, overall: curve, low: curve, mid: curve, high: curve)
        return Song(duration: duration, tempo: bpm, beatsPerBar: meter, beats: beats, hits: hits,
                    sections: sections, energy: energy)
    }

    func testGrooveIsARegisteredFileRunnerAndATool() {
        let runner = Runners.runner(for: "groove")
        XCTAssertEqual(runner?.inputKind, .file)
        XCTAssertNil(Runners.excluded["groove"])
        XCTAssertEqual(runner?.options.map(\.name), ["tempo", "beats-per-bar", "energy-rate"])
        let tool = SpecialistToolRegistry.definitions(only: ["groove"]).first
        XCTAssertEqual(tool?.name, "desertant_groove")
        XCTAssertEqual(SpecialistToolRegistry.resolveSpecialistID(from: "desertant_groove"), "groove")
    }

    func testOptionsOutsideTheirRangeAreRefused() throws {
        let runner = try XCTUnwrap(Runners.runner(for: "groove"))
        XCTAssertNoThrow(try runner.validate(RunArguments(["tempo=92.5", "beats-per-bar=3", "energy-rate=10"])))
        XCTAssertThrowsError(try runner.validate(RunArguments(["tempo=0"])))
        XCTAssertThrowsError(try runner.validate(RunArguments(["tempo=fast"])))
        XCTAssertThrowsError(try runner.validate(RunArguments(["beats-per-bar=1"])))
        XCTAssertThrowsError(try runner.validate(RunArguments(["beats-per-bar=17"])))
        XCTAssertThrowsError(try runner.validate(RunArguments(["energy-rate=51"])))
    }

    func testReportGivesTempoMeterAndBars() {
        let report = GrooveReport(song: song())
        XCTAssertEqual(report.tempoText, "120")
        XCTAssertEqual(GrooveReport(song: song(bpm: 92.46)).tempoText, "92.5")
        XCTAssertEqual(report.timeSignature, "4/4")
        XCTAssertEqual(report.downbeats.count, 8, "the pickup beat starts no bar")
        XCTAssertEqual(report.downbeats.first ?? 0, 0.5, accuracy: 1e-9)
        XCTAssertEqual(report.downbeats[1] - report.downbeats[0], 2, accuracy: 1e-9)
    }

    func testDrumsSayWhichBeatsEachDrumHits() {
        let drums = GrooveReport(song: song()).drums
        XCTAssertEqual(drums.kick, GrooveReport.Drum(count: 16, perBar: 2, onBeats: [1, 3]))
        XCTAssertEqual(drums.snare, GrooveReport.Drum(count: 16, perBar: 2, onBeats: [2, 4]))
        XCTAssertEqual(drums.hihat.onBeats, [1, 2, 3, 4])
        XCTAssertEqual(GrooveReport.beatList([2, 4]), "beats 2 and 4")
        XCTAssertEqual(GrooveReport.beatList([1]), "beat 1")
        XCTAssertEqual(GrooveReport.beatList([1, 2, 3]), "beats 1, 2, and 3")
    }

    func testSectionsShareALetterWhenTheySoundAlike() {
        let sections = GrooveReport(song: song()).sections
        XCTAssertEqual(sections.map(\.label), ["A", "B", "A"])
        XCTAssertEqual(sections[1].energy, 0.7)
        XCTAssertEqual(GrooveReport.label(26), "G27")
    }

    func testEnergyIsSampledAtTheRateAsked() {
        let report = GrooveReport(song: song())
        let duration = report.song.duration
        XCTAssertEqual(report.energy(rate: 1).overall.count, Int(duration.rounded(.up)))
        XCTAssertEqual(report.energy(rate: 4).overall.count, Int((duration * 4).rounded(.up)))
        XCTAssertEqual(report.energy(rate: 1000).rate, 50, "no finer than Groove measures")
        XCTAssertEqual(report.energy(rate: 1).peakSec, duration, accuracy: 0.05)
        XCTAssertEqual(GrooveReport.sparkline([0, 0.5, 1], width: 10), "\u{2581}\u{2585}\u{2588}")
    }

    func testHumanLinesLeadWithTempoAndListEverySection() {
        let lines = GrooveReport(song: song()).lines(palette: Palette(enabled: false))
        XCTAssertEqual(lines.first, "120 BPM  4/4  8 bars, 33 beats, first downbeat at 0.50s")
        XCTAssertEqual(lines.filter { $0.contains(" to ") }.count, 3)
        XCTAssertTrue(lines.contains { $0.hasPrefix("snare") && $0.hasSuffix("mostly on beats 2 and 4") })
        let empty = Song(duration: 3, tempo: 0, beatsPerBar: 4, beats: [], hits: [], sections: [],
                         energy: Energy(fps: 50, overall: [], low: [], mid: [], high: []))
        XCTAssertEqual(GrooveReport(song: empty).lines(palette: Palette(enabled: false)), ["no beat to follow"])
    }

    func testToolPayloadOfALongSongFitsTheBudgetAndKeepsTheSummary() throws {
        // Seven minutes at 128 BPM: about 900 beats and 2,700 hits.
        let long = GrooveReport(song: song(bpm: 128, bars: 224))
        let document = long.document(input: "song.mp3", processingSec: 1, energyRate: 1)
        let payload = SpecialistToolRegistry.encodeCaptured([AnyEncodable(document)], maxChars: 16_000)
        XCTAssertLessThanOrEqual(payload.count, 16_000)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
        XCTAssertEqual(object["tempo"] as? Double, 128)
        XCTAssertEqual((object["sections"] as? [Any])?.count, 3)
        XCTAssertNotNil(object["drums"])
        XCTAssertEqual(object["beats_truncated_total"] as? Int, 897)
        XCTAssertEqual(object["energy_curves_omitted"] as? [String], ["overall", "low", "mid", "high"])
        XCTAssertEqual(SpecialistToolRegistry.summarize(specialistID: "groove", json: payload), "128 BPM · 4/4 · 3 sections")
    }
}
