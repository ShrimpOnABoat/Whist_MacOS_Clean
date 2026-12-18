//
//  ScoresView.swift
//  Whist
//

import SwiftUI

private enum ScoreSelection: Hashable {
    case annual
    case period(ScorePeriod.ID)
}

private struct ScoreLoadRequest: Equatable {
    let year: Int
    let attempt: Int
}

struct ScoresView: View {
    @State private var selectedYear = currentScoreYear
    @State private var selection: ScoreSelection? = .annual
    @State private var season: ScoreSeason?
    @State private var failedYear: Int?
    @State private var loadAttempt = 0

    private var activeSeason: ScoreSeason? {
        season?.year == selectedYear ? season : nil
    }

    private var loadRequest: ScoreLoadRequest {
        ScoreLoadRequest(year: selectedYear, attempt: loadAttempt)
    }

    var body: some View {
        let request = loadRequest

        NavigationSplitView {
            List(selection: $selection) {
                Label("Résumé annuel", systemImage: "chart.bar.xaxis")
                    .tag(ScoreSelection.annual)

                if let season = activeSeason {
                    if !season.tournaments.isEmpty {
                        Section("Tournois spéciaux") {
                            ForEach(season.tournaments.reversed()) { period in
                                Label(period.name, systemImage: "trophy")
                                    .help(period.name)
                                    .tag(ScoreSelection.period(period.id))
                            }
                        }
                    }

                    if !season.months.isEmpty {
                        Section("Mois") {
                            ForEach(season.months.reversed()) { period in
                                Label(period.name, systemImage: "calendar")
                                    .tag(ScoreSelection.period(period.id))
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 185, ideal: 215, max: 340)
        } detail: {
            detail
                .frame(minWidth: 490, maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Picker("Année", selection: $selectedYear) {
                    ForEach((firstScoreYear...currentScoreYear).reversed(), id: \.self) { year in
                        Text(String(year)).tag(year)
                    }
                }
                .pickerStyle(.menu)
                .frame(width: 120)
            }
        }
        .frame(minWidth: 740, minHeight: 520)
        .onChange(of: selectedYear) { _ in
            selection = .annual
        }
        .task(id: request) {
            await loadSeason(request)
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let season = activeSeason {
            if case let .period(id)? = selection, let period = season.periods.first(where: { $0.id == id }) {
                PeriodScoresView(period: period, season: season)
                    .id(selection)
            } else {
                AnnualScoresView(season: season) { periodID in
                    selection = .period(periodID)
                }
                .id(season.year)
            }
        } else if failedYear == selectedYear {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.icloud")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("Impossible de charger les scores.")
                Button("Réessayer") { loadAttempt += 1 }
            }
        } else {
            ProgressView("Chargement des scores…")
        }
    }

    @MainActor
    private func loadSeason(_ request: ScoreLoadRequest) async {
        guard !Task.isCancelled, request == loadRequest else { return }
        season = nil
        failedYear = nil
        do {
            let scores = try await ScoresManager.shared.loadScores(for: request.year)
            guard !Task.isCancelled, request == loadRequest else { return }
            season = ScoreSeason(year: request.year, scores: scores)
        } catch {
            guard !Task.isCancelled, request == loadRequest else { return }
            failedYear = request.year
        }
    }
}

// MARK: - Player score bars

private let scorePlayers: [PlayerId] = [.gg, .dd, .toto]

private struct PlayerScoreBars: View {
    @EnvironmentObject private var gameManager: GameManager
    let points: PlayerScorePoints
    let metric: String

    private var values: [Int] { [points.gg, points.dd, points.toto] }

    var body: some View {
        let maximum = max(values.max() ?? 0, 1)

        HStack(alignment: .bottom, spacing: 18) {
            ForEach(scorePlayers.indices, id: \.self) { index in
                let player = scorePlayers[index]
                let value = values[index]
                let accent = GameVisualStyle.playerAccent(for: player)
                let height = 126 * CGFloat(value) / CGFloat(maximum)

                VStack(spacing: 7) {
                    avatar(for: player)
                    Text(player.displayName)
                        .font(.headline)
                    Text(String(value))
                        .font(.system(size: 27, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(
                            LinearGradient(colors: [accent.opacity(0.68), accent],
                                           startPoint: .top, endPoint: .bottom)
                        )
                        .frame(height: height)
                        .frame(maxWidth: 112)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(player.displayName), \(value) \(metric)")
            }
        }
        .frame(maxWidth: 460)
        .frame(maxWidth: .infinity)
        .padding(.bottom, 4)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(height: 1)
        }
    }

    private func avatar(for id: PlayerId) -> some View {
        let player = gameManager.gameState.getPlayer(by: id)

        return ZStack {
            player.imageBackgroundColor ?? GameVisualStyle.playerAccent(for: id)
            (player.image ?? Image(id.rawValue))
                .resizable()
                .scaledToFit()
        }
        .frame(width: 76, height: 76)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(.white.opacity(0.7), lineWidth: 2))
        .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
        .accessibilityHidden(true)
    }
}

// MARK: - Annual summary

private struct AnnualScoresView: View {
    let season: ScoreSeason
    let selectPeriod: (ScorePeriod.ID) -> Void

    private var title: String {
        season.year < currentScoreYear ? "Palmarès \(season.year)" : "Classement \(season.year)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text(title)
                    .font(.largeTitle.weight(.bold))

                if season.periods.isEmpty {
                    Text("Aucune partie pour cette année.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 60)
                } else {
                    let total = season.annualSummary.total
                    PlayerScoreBars(points: (total.ggTally, total.ddTally, total.totoTally),
                                    metric: "points de classement")

                    VStack(alignment: .leading, spacing: 9) {
                        Text("Résultats par période")
                            .font(.headline)
                        annualTable
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 780)
            .frame(maxWidth: .infinity)
        }
    }

    private var annualTable: some View {
        let summary = season.annualSummary
        let total = summary.total

        return VStack(spacing: 0) {
            HStack(alignment: .bottom, spacing: 10) {
                Text("Période")
                    .frame(maxWidth: .infinity, alignment: .leading)
                columnHeader("Pts de partie")
                Divider().frame(height: 32)
                columnHeader("Pts de classement")
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(10)

            if !season.tournaments.isEmpty {
                sectionHeader("Tournois spéciaux")
                ForEach(season.tournaments.reversed()) { period in
                    periodRow(period)
                }
            }

            if !season.months.isEmpty {
                sectionHeader("Mois")
                ForEach(season.months) { period in
                    periodRow(period)
                }
            }

            if summary.hasPerfectGameBonuses {
                Divider()
                summaryRow(points: nil, tallies: summary.perfectGameBonuses, bonus: true) {
                    Text("Bonus parties parfaites")
                        .foregroundStyle(.secondary)
                }
            }

            Divider()
            summaryRow(points: (total.gg, total.dd, total.toto),
                       tallies: (total.ggTally, total.ddTally, total.totoTally)) {
                Text("Total")
            }
            .fontWeight(.semibold)
            .background(Color.primary.opacity(0.04))
        }
        .font(.callout)
        .monospacedDigit()
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor)))
    }

    private func columnHeader(_ title: String) -> some View {
        VStack(spacing: 5) {
            Text(title)
            HStack(spacing: 0) {
                ForEach(scorePlayers, id: \.self) { player in
                    Text(player.displayName)
                        .frame(width: 44)
                }
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
        }
        .background(Color.primary.opacity(0.04))
    }

    private func periodRow(_ period: ScorePeriod) -> some View {
        Button {
            selectPeriod(period.id)
        } label: {
            summaryRow(points: period.points, tallies: period.tallies) {
                Text(period.name)
                    .foregroundStyle(Color.accentColor)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Afficher les résultats détaillés")
    }

    private func summaryRow<Label: View>(
        points: PlayerScorePoints?,
        tallies: PlayerScorePoints,
        bonus: Bool = false,
        @ViewBuilder label: () -> Label
    ) -> some View {
        HStack(spacing: 10) {
            label()
                .frame(maxWidth: .infinity, alignment: .leading)
            numericColumns(points)
            Divider().frame(height: 19)
            numericColumns(tallies, bonus: bonus)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    private func numericColumns(_ points: PlayerScorePoints?, bonus: Bool = false) -> some View {
        let values = [points?.gg, points?.dd, points?.toto]

        return HStack(spacing: 0) {
            ForEach(values.indices, id: \.self) { index in
                let value = values[index]
                Text(value.map { bonus && $0 > 0 ? "+\($0)" : String($0) } ?? "—")
                    .foregroundStyle(bonus && (value ?? 0) > 0 ? Color.green : Color.primary)
                    .frame(width: 44)
            }
        }
    }
}

// MARK: - Detailed period scores

private struct PeriodScoresView: View {
    let period: ScorePeriod
    let season: ScoreSeason
    @State private var newestFirst = false

    private var days: [ScoreDay] { period.playingDays() }

    private var subtitle: String {
        if period.isTournament, let first = days.first?.date, let last = days.last?.date {
            let formatter = DateIntervalFormatter()
            formatter.locale = Locale(identifier: "fr_CA")
            formatter.dateStyle = .medium
            formatter.timeStyle = .none
            return "\(formatter.string(from: first, to: last)) · \(period.scores.count) parties"
        }
        return "\(season.year) · \(period.scores.count) parties"
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16, pinnedViews: [.sectionHeaders]) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(period.name)
                        .font(.largeTitle.weight(.bold))
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                PlayerScoreBars(points: period.points, metric: "points de partie")

                Section {
                    ForEach(newestFirst ? Array(days.reversed()) : days) { day in
                        daySection(day)
                    }

                    VStack(spacing: 5) {
                        Text("Pts de partie")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        pointsRow([period.points.gg, period.points.dd, period.points.toto])
                            .fontWeight(.semibold)
                    }
                    .padding(10)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))

                    HStack(spacing: 16) {
                        Label("1er · 2 pts", systemImage: "square.fill")
                            .foregroundStyle(GameVisualStyle.primaryAccent)
                        Text("2e · 1 pt")
                        Text("3e · 0 pt")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                } header: {
                    tableHeader
                }

                if season.longestStreak > 0 {
                    Divider()
                    Label {
                        Text("Plus longue série · \(season.longestStreak) · \(season.longestStreakPlayers.map(\.displayName).joined(separator: ", "))")
                    } icon: {
                        Image(systemName: "flame")
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(24)
            .frame(maxWidth: 780)
            .frame(maxWidth: .infinity)
        }
    }

    private var tableHeader: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Parties jouées")
                    .font(.headline)
                Spacer()
                Button {
                    newestFirst.toggle()
                } label: {
                    Label(newestFirst ? "Plus récentes" : "Chronologique",
                          systemImage: newestFirst ? "arrow.down" : "arrow.up")
                }
                .controlSize(.small)
                .accessibilityLabel("Ordre des parties")
                .accessibilityValue(newestFirst ? "Plus récentes d’abord" : "Chronologique")
            }

            HStack(spacing: 10) {
                ForEach(scorePlayers, id: \.self) { player in
                    Text(player.displayName)
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            Divider()
        }
        .padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func daySection(_ day: ScoreDay) -> some View {
        let games = newestFirst ? Array(day.scores.reversed()) : day.scores

        return VStack(alignment: .leading, spacing: 0) {
            Text(day.date.formatted(.dateTime.weekday(.wide).day().month(.wide).locale(Locale(identifier: "fr_CA"))))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.primary.opacity(0.05))

            ForEach(games) { game in
                let points = calculateGamePoints(for: game)

                pointsRow([game.ggScore, game.ddScore, game.totoScore],
                          ranks: [points.gg, points.dd, points.toto])
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))
    }

    private func pointsRow(_ values: [Int], ranks: [Int]? = nil) -> some View {
        HStack(spacing: 10) {
            ForEach(values.indices, id: \.self) { index in
                let rank = ranks?[index]
                Text(String(values[index]))
                    .font(.body.monospacedDigit().weight(rank == 2 ? .bold : .regular))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background {
                        if rank == 2 {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(GameVisualStyle.primaryAccent.opacity(0.18))
                        } else if rank == 1 {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.primary.opacity(0.04))
                        }
                    }
                    .accessibilityLabel("\(scorePlayers[index].displayName), \(values[index])")
                    .accessibilityValue(rank.map { "\($0) points de partie" } ?? "")
            }
        }
    }
}

private let firstScoreYear = 2017
private var currentScoreYear: Int {
    Calendar.current.component(.year, from: scorePlayingDay(for: Date()))
}
