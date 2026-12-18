import Foundation

/// A night's games belong to the day on which the session began.
/// Exact midnight is retained for historical records that contain a date without a time.
let scoreDayCutoffHour = 5

func scorePlayingDay(for date: Date, calendar: Calendar = .current) -> Date {
    let day = calendar.startOfDay(for: date)
    if date > day, calendar.component(.hour, from: date) < scoreDayCutoffHour {
        return calendar.date(byAdding: .day, value: -1, to: day) ?? day
    }
    return day
}

typealias PlayerScorePoints = (gg: Int, dd: Int, toto: Int)

struct ScorePeriod: Identifiable {
    enum ID: Hashable {
        case month(Int)
        case tournament(UUID)
    }

    let id: ID
    let name: String
    let scores: [GameScore]
    let points: PlayerScorePoints
    let tallies: PlayerScorePoints

    init(id: ID, name: String, scores: [GameScore]) {
        self.id = id
        self.name = name
        self.scores = scores.sorted { $0.date < $1.date }
        self.points = scores.reduce(into: (gg: 0, dd: 0, toto: 0)) { total, score in
            let points = calculateGamePoints(for: score)
            total.gg += points.gg
            total.dd += points.dd
            total.toto += points.toto
        }
        self.tallies = calculateTallies(for: points)
    }

    var isTournament: Bool {
        if case .tournament = id { return true }
        return false
    }

    var summary: MonthlySummary {
        MonthlySummary(month: name,
                       ggPoints: points.gg, ddPoints: points.dd, totoPoints: points.toto,
                       ggTally: tallies.gg, ddTally: tallies.dd, totoTally: tallies.toto)
    }

    func playingDays(calendar: Calendar = .current) -> [ScoreDay] {
        let grouped = Dictionary(grouping: scores) { score in
            scorePlayingDay(for: score.date, calendar: calendar)
        }
        return grouped.map { date, games in
            ScoreDay(date: date, scores: games.sorted { $0.date < $1.date })
        }
        .sorted { $0.date < $1.date }
    }
}

struct ScoreDay: Identifiable {
    var id: Date { date }
    let date: Date
    let scores: [GameScore]
}

func scorePeriods(for year: Int, scores: [GameScore], calendar: Calendar = .current) -> [ScorePeriod] {
    let monthNames = ["Janvier", "Février", "Mars", "Avril", "Mai", "Juin",
                      "Juillet", "Août", "Septembre", "Octobre", "Novembre", "Décembre"]
    let yearScores = scores.filter {
        calendar.component(.year, from: scorePlayingDay(for: $0.date, calendar: calendar)) == year
    }
    let grouped = Dictionary(grouping: yearScores) { score -> ScorePeriod.ID in
        if let tournamentID = score.tournamentID {
            return .tournament(tournamentID)
        }
        let day = scorePlayingDay(for: score.date, calendar: calendar)
        return .month(calendar.component(.month, from: day))
    }

    let months: [ScorePeriod] = (1...12).compactMap { month in
        guard let games = grouped[.month(month)] else { return nil }
        return ScorePeriod(id: .month(month), name: monthNames[month - 1], scores: games)
    }
    let tournaments: [ScorePeriod] = grouped.compactMap { id, games in
        guard case .tournament = id else { return nil }
        let name = games.sorted { $0.date < $1.date }.compactMap(\.tournamentName).first ?? "Tournoi"
        return ScorePeriod(id: id, name: name, scores: games)
    }
    .sorted {
        let left = $0.scores[0].date
        let right = $1.scores[0].date
        if left != right { return left < right }
        return $0.name < $1.name
    }

    return months + tournaments
}

struct MonthlySummary: Identifiable {
    let id = UUID()
    let month: String
    let ggPoints: Int
    let ddPoints: Int
    let totoPoints: Int
    let ggTally: Int
    let ddTally: Int
    let totoTally: Int
}

struct AnnualScoreSummary {
    static let empty = AnnualScoreSummary(
        monthlySummaries: [],
        perfectGameBonuses: (gg: 0, dd: 0, toto: 0)
    )

    let monthlySummaries: [MonthlySummary]
    let perfectGameBonuses: (gg: Int, dd: Int, toto: Int)

    var total: (gg: Int, dd: Int, toto: Int, ggTally: Int, ddTally: Int, totoTally: Int) {
        var total = (gg: 0, dd: 0, toto: 0, ggTally: 0, ddTally: 0, totoTally: 0)
        for summary in monthlySummaries {
            total.gg += summary.ggPoints
            total.dd += summary.ddPoints
            total.toto += summary.totoPoints
            total.ggTally += summary.ggTally
            total.ddTally += summary.ddTally
            total.totoTally += summary.totoTally
        }
        total.ggTally += perfectGameBonuses.gg
        total.ddTally += perfectGameBonuses.dd
        total.totoTally += perfectGameBonuses.toto
        return total
    }

    var hasPerfectGameBonuses: Bool {
        perfectGameBonuses.gg > 0 || perfectGameBonuses.dd > 0 || perfectGameBonuses.toto > 0
    }

    // Rank annual standings using classification points, then game points.
    var rankedPlayers: [PlayerId] {
        let totals = total
        let candidates: [(id: PlayerId, tally: Int, points: Int)] = [
            (.gg, totals.ggTally, totals.gg),
            (.dd, totals.ddTally, totals.dd),
            (.toto, totals.totoTally, totals.toto)
        ]

        return candidates
            .sorted {
                if $0.tally != $1.tally { return $0.tally > $1.tally }
                if $0.points != $1.points { return $0.points > $1.points }
                return String(describing: $0.id) < String(describing: $1.id)
            }
            .map { $0.id }
    }

    var champion: PlayerId? {
        monthlySummaries.isEmpty ? nil : rankedPlayers.first
    }
}

private let completedGameRoundCount = 12
private let perfectGameAnnualBonus = 1

/// Computes annual bonus points for perfect games. Missing streaks are not bonus-eligible.
func computePerfectGameCounts(for year: Int, scores: [GameScore]) -> PlayerScorePoints {
    let calendar = Calendar.current
    var counts = (gg: 0, dd: 0, toto: 0)

    for score in scores {
        guard calendar.component(.year, from: scorePlayingDay(for: score.date, calendar: calendar)) == year else { continue }

        if isPerfectGame(consecutiveWins: score.ggConsecutiveWins) {
            counts.gg += perfectGameAnnualBonus
        }
        if isPerfectGame(consecutiveWins: score.ddConsecutiveWins) {
            counts.dd += perfectGameAnnualBonus
        }
        if isPerfectGame(consecutiveWins: score.totoConsecutiveWins) {
            counts.toto += perfectGameAnnualBonus
        }
    }
    return counts
}

func isPerfectGame(consecutiveWins: Int?) -> Bool {
    consecutiveWins == completedGameRoundCount
}

func computeAnnualScoreSummary(for year: Int, scores: [GameScore]) -> AnnualScoreSummary {
    AnnualScoreSummary(
        monthlySummaries: computeMonthlySummaries(for: year, scores: scores),
        perfectGameBonuses: computePerfectGameCounts(for: year, scores: scores)
    )
}

func computeMonthlySummaries(for year: Int) async -> [MonthlySummary] {
    let scores = await ScoresManager.shared.loadScoresSafely(for: year)
    return computeMonthlySummaries(for: year, scores: scores)
}

func computeMonthlySummaries(for year: Int, scores: [GameScore]) -> [MonthlySummary] {
    scorePeriods(for: year, scores: scores).map(\.summary)
}

struct ScoreSeason {
    let year: Int
    let periods: [ScorePeriod]
    let annualSummary: AnnualScoreSummary
    let longestStreak: Int
    let longestStreakPlayers: [PlayerId]

    var months: [ScorePeriod] { periods.filter { !$0.isTournament } }
    var tournaments: [ScorePeriod] { periods.filter(\.isTournament) }

    init(year: Int, scores: [GameScore]) {
        self.year = year
        let periods = scorePeriods(for: year, scores: scores)
        self.periods = periods
        let yearScores = periods.flatMap(\.scores)
        self.annualSummary = AnnualScoreSummary(
            monthlySummaries: periods.map(\.summary),
            perfectGameBonuses: computePerfectGameCounts(for: year, scores: yearScores)
        )

        let streaks: [(PlayerId, Int)] = [
            (.gg, yearScores.compactMap(\.ggConsecutiveWins).max() ?? 0),
            (.dd, yearScores.compactMap(\.ddConsecutiveWins).max() ?? 0),
            (.toto, yearScores.compactMap(\.totoConsecutiveWins).max() ?? 0)
        ]
        let longest = streaks.map(\.1).max() ?? 0
        self.longestStreak = longest
        self.longestStreakPlayers = longest > 0 ? streaks.filter { $0.1 == longest }.map(\.0) : []
    }
}

/// Calculate the game points for a single GameScore according to tie-breaking rules.
func calculateGamePoints(for game: GameScore) -> (gg: Int, dd: Int, toto: Int) {
    // If position information is available, use it.
    if let ggPos = game.ggPosition, let ddPos = game.ddPosition, let totoPos = game.totoPosition {
        // Imported games may have shared ranks. Equal ranks earn equal points.
        let pointsForPosition = { (position: Int) in
            position == 1 ? 2 : (position == 2 ? 1 : 0)
        }
        return (gg: pointsForPosition(ggPos), dd: pointsForPosition(ddPos), toto: pointsForPosition(totoPos))
    } else {
        // Positions not available, so use score values.
        let scores: [(String, Int)] = [("gg", game.ggScore), ("dd", game.ddScore), ("toto", game.totoScore)]
        let sorted = scores.sorted { $0.1 > $1.1 } // descending order (highest first)
        
        // Case 1: All three scores are tied.
        if sorted[0].1 == sorted[1].1 && sorted[1].1 == sorted[2].1 {
            return (gg: 2, dd: 2, toto: 2)
        }
        // Case 2: Tie for first (top two are equal).
        else if sorted[0].1 == sorted[1].1 {
            var points = (gg: 0, dd: 0, toto: 0)
            // Award 2 points to any player whose score equals the top score; the remaining player gets 0.
            for entry in scores {
                if entry.1 == sorted[0].1 {
                    switch entry.0 {
                    case "gg": points.gg = 2
                    case "dd": points.dd = 2
                    case "toto": points.toto = 2
                    default: break
                    }
                }
            }
            return points
        }
        // Case 3: Tie for second (i.e. first is clear, but second and third are equal).
        else if sorted[1].1 == sorted[2].1 {
            var points = (gg: 0, dd: 0, toto: 0)
            // Clear winner gets 2 points.
            switch sorted[0].0 {
            case "gg": points.gg = 2
            case "dd": points.dd = 2
            case "toto": points.toto = 2
            default: break
            }
            // Both tied players get 1 point each.
            for entry in sorted[1...2] {
                switch entry.0 {
                case "gg": points.gg = 1
                case "dd": points.dd = 1
                case "toto": points.toto = 1
                default: break
                }
            }
            return points
        }
        // Case 4: No ties.
        else {
            var points = (gg: 0, dd: 0, toto: 0)
            switch sorted[0].0 {
            case "gg": points.gg = 2
            case "dd": points.dd = 2
            case "toto": points.toto = 2
            default: break
            }
            switch sorted[1].0 {
            case "gg": points.gg = 1
            case "dd": points.dd = 1
            case "toto": points.toto = 1
            default: break
            }
            // Third automatically gets 0.
            return points
        }
    }
}

/// Given the total points for a month, calculate the tally for each player.
/// The highest gets 2 points and the second highest gets 1 point.
func calculateTallies(for points: (gg: Int, dd: Int, toto: Int)) -> (gg: Int, dd: Int, toto: Int) {
    let values = [points.gg, points.dd, points.toto]
    let sorted = values.sorted(by: >)
    let tallyFor = { (score: Int) -> Int in
        if score == sorted[0] {
            return 2
        } else if score == sorted[1] {
            return 1
        } else {
            return 0
        }
    }
    return (gg: tallyFor(points.gg),
            dd: tallyFor(points.dd),
            toto: tallyFor(points.toto))
}

