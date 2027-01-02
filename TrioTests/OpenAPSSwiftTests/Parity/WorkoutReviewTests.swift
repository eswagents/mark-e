import Foundation
import Testing
@testable import Trio

@Suite("Private workout review") struct WorkoutReviewTests {
    typealias R = WorkoutReview
    let date = Date(timeIntervalSince1970: 1_704_103_200)
    func session(_ id: String, _ offset: Double = 0) -> R.Session {
        R.Session(id: id, start: date + offset, end: date + offset + 1800, name: "Weightlifting")
    }

    @Test func matchAndCorrectWithoutChangingOriginal() {
        let local = [session("a"), session("b", 2000)]
        let ref = [session("x", 900)]
        let original = R.matches(local, ref, overrides: [:])
        #expect(original.allSatisfy { $0.ambiguous })
        let fixed = R.matches(local, ref, overrides: ["a": "x"])
        #expect(fixed.first?.reference?.id == "x")
        #expect(fixed.last?.reference == nil)
        #expect(fixed.first?.local.start == date)
        #expect(R.matches(local, [], overrides: ["a": "x"]).first?.manual == false)
    }

    @Test func boundariesAndDismissal() {
        let local = [session("a")]
        #expect(R.matches(local, [session("x", 1500)], overrides: [:])[0].reference != nil)
        #expect(R.matches(local, [session("x", 1501)], overrides: [:])[0].reference == nil)
        #expect(R.matches(local, [session("x")], overrides: ["a": "-"])[0].reference == nil)
        #expect(R.matches(local, [session("x"), session("y")], overrides: [:])[0].ambiguous)
    }

    @Test func heartRateRulesIgnoreAnswers() {
        func label(_ rates: [Double]) -> String {
            let pulses = rates.enumerated().map { R.Pulse(time: date + Double($0.offset) * 300, bpm: $0.element, hrv: nil) }
            return R.guess(session("a"), pulses: pulses).label
        }
        #expect(label([]) == "Unknown")
        #expect(label([100, 102, 101, 103, 100, 105]) == "Walk")
        #expect(label([150, 148, 151, 152, 148, 145]) == "Cardio")
        #expect(label([100, 130, 100, 130, 100, 130]) == "Lifting")
        #expect(label([100, 150, 100, 150, 100, 150]) == "Mixed")
        #expect(R.Pulse.read("2026-01-01T00:00:00Z,120,4,30,Lifting\nbad").count == 1)
    }

    @Test func windowsRespectCoverageMealsAndSampleFloor() throws {
        let workout = session("a")
        let glucose = (0 ..< 78).map { (date + Double($0) * 300, $0 == 10 ? 65.0 : 110.0) }
        let history = R.History(glucose: glucose, meals: [date - 3600], boluses: [date + 2000])
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let rows = R.outcomes([workout], history: history, calendar: calendar)
        #expect(rows.count == 4)
        let early = try #require(rows.first { $0.period == "0–1 h" })
        #expect(early.meal && early.bolus && !early.clustered)
        #expect(early.minimum == 65)
        #expect(!R.summary(Array(repeating: early, count: 9)).contains("median"))
        #expect(R.summary(Array(repeating: early, count: 10)).contains("10/10"))
        #expect(R.outcomes([workout], history: .init(glucose: [(date, 100)])).isEmpty)
        #expect(R.outcomes([workout, session("b", 3600)], history: history).allSatisfy { $0.clustered })
    }
}
