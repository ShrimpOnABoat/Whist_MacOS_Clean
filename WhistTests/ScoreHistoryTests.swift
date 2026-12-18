import Foundation
import Testing
@testable import Whist

struct ScoreHistoryTests {
    private let calendar = Calendar.current

    @Test func earlyMorningGamesUseThePreviousPlayingDay() {
        #expect(scorePlayingDay(for: date(2026, 2, 1, 1), calendar: calendar) == date(2026, 1, 31))
        #expect(scorePlayingDay(for: date(2026, 2, 1, 4, 59), calendar: calendar) == date(2026, 1, 31))
        #expect(scorePlayingDay(for: date(2026, 2, 1, 5), calendar: calendar) == date(2026, 2, 1))
        #expect(scorePlayingDay(for: date(2026, 2, 1), calendar: calendar) == date(2026, 2, 1))
    }

    @Test func lateGamesJoinThePreviousMonthAndSession() throws {
        let scores = [
            game(date(2026, 1, 31, 21)),
            game(date(2026, 2, 1, 2)),
            game(date(2026, 2, 1, 5))
        ]

        let periods = scorePeriods(for: 2026, scores: scores, calendar: calendar)
        let january = try #require(periods.first { $0.id == .month(1) })
        let february = try #require(periods.first { $0.id == .month(2) })
        let days = january.playingDays(calendar: calendar)

        #expect(january.points.gg == 4)
        #expect(february.points.gg == 2)
        #expect(days.count == 1)
        #expect(days.first?.date == date(2026, 1, 31))
        #expect(days.first?.scores.map(\.date) == [scores[0].date, scores[1].date])
    }

    @Test func newYearsEveSessionContributesToPreviousAnnualStandings() {
        let scores = [
            game(date(2025, 12, 31, 21)),
            game(date(2026, 1, 1, 2), perfect: true),
            game(date(2026, 1, 1, 5))
        ]
        let previous = computeAnnualScoreSummary(for: 2025, scores: scores)
        let current = computeAnnualScoreSummary(for: 2026, scores: scores)

        #expect(previous.monthlySummaries.map(\.month) == ["Décembre"])
        #expect(previous.total.gg == 4)
        #expect(previous.total.ggTally == 3)
        #expect(current.total.gg == 2)
        #expect(current.total.ggTally == 2)
    }

    @Test func tournamentDaysUseFullDatesAndStaySeparateFromMonths() throws {
        let id = UUID()
        let scores = [
            game(date(2026, 2, 3, 21), tournamentID: id),
            game(date(2026, 2, 4, 1), tournamentID: id),
            game(date(2026, 3, 3, 21), tournamentID: id)
        ]
        let season = ScoreSeason(year: 2026, scores: scores)
        let tournament = try #require(season.tournaments.first)
        let days = tournament.playingDays(calendar: calendar)

        #expect(season.months.isEmpty)
        #expect(season.tournaments.count == 1)
        #expect(days.map(\.date) == [date(2026, 2, 3), date(2026, 3, 3)])
        #expect(days.map { $0.scores.count } == [2, 1])
        #expect(tournament.points.gg == 6)
        #expect(season.annualSummary.total.ggTally == 2)
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func game(_ date: Date, tournamentID: UUID? = nil, perfect: Bool = false) -> GameScore {
        GameScore(date: date, ggScore: 100, ddScore: 80, totoScore: 60,
                  ggPosition: 1, ddPosition: 2, totoPosition: 3,
                  ggConsecutiveWins: perfect ? 12 : nil, tournamentID: tournamentID)
    }
}
