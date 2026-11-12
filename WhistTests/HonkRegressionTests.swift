import Foundation
import Testing
@testable import Whist

@MainActor
struct HonkRegressionTests {
    @Test(arguments: 4...12)
    func submittedBidStopsBeingSlowWhileOtherPlayersDecide(round: Int) throws {
        let manager = makeManager(localID: .dd, round: round)
        defer { manager.cancelSlowpokeTimer() }
        manager.checkAndAdvanceStateIfNeeded()
        let timer = try #require(manager.slowpokeTimer)
        manager.amSlowPoke = true

        manager.updateGameStateWithBet(from: .dd, with: 0)
        manager.checkAndAdvanceStateIfNeeded()

        #expect(manager.gameState.currentPhase == .bidding)
        #expect(manager.showOptions)
        #expect(manager.gameState.localPlayer?.state == .waiting)
        #expect(timer.isCancelled)
        #expect(manager.slowpokeTimer == nil)
        #expect(!manager.amSlowPoke)
        #expect(!manager.allPlayersBet())
    }

    @Test func cancellingASubmittedBidRestartsItsDecisionTimer() {
        let manager = makeManager(localID: .dd)
        defer { manager.cancelSlowpokeTimer() }
        manager.updateGameStateWithBet(from: .dd, with: 0)
        #expect(manager.slowpokeTimer == nil)

        manager.updateGameStateWithBet(from: .dd, with: -1)
        manager.checkAndAdvanceStateIfNeeded()

        #expect(manager.gameState.localPlayer?.state == .bidding)
        #expect(manager.slowpokeTimer != nil)
        #expect(!manager.amSlowPoke)
    }

    @Test func onlyTheRemainingBidderIsMarkedSlowAndHighlighted() async throws {
        let managers = PlayerId.allCases.map { makeManager(localID: $0) }
        defer { managers.forEach { $0.cancelSlowpokeTimer() } }
        for manager in managers {
            manager.checkAndAdvanceStateIfNeeded()
            let timer = try #require(manager.slowpokeTimer)
            timer.schedule(deadline: .now() + 0.02)
            manager.updateGameStateWithBet(from: .dd, with: 0)
            manager.updateGameStateWithBet(from: .gg, with: 0)
        }
        try await Task.sleep(for: .milliseconds(150))

        for manager in managers {
            let isRemainingBidder = manager.gameState.localPlayer?.id == .toto
            #expect(manager.amSlowPoke == isRemainingBidder)
            if !isRemainingBidder {
                manager.showSlowPokeButton(for: .toto)
                #expect(manager.isSlowPoke.values.contains(true))
            } else {
                #expect(!manager.isSlowPoke.values.contains(true))
            }
            manager.honk()
            #expect((manager.honkEventID != nil) == isRemainingBidder)
        }
    }

    @Test func duplicateStatusDoesNotHideTheHonkButton() {
        let manager = makeManager(localID: .dd)
        manager.updatePlayerWithState(from: .gg, with: .bidding)
        manager.showSlowPokeButton(for: .gg)

        manager.updatePlayerWithState(from: .gg, with: .bidding)

        #expect(manager.isSlowPoke[.gg] == true)
        manager.updatePlayerWithState(from: .gg, with: .waiting)
        #expect(manager.isSlowPoke[.gg] == false)
    }

    @Test func eachHonkCanRestartAnAnimationThatIsAlreadyPlaying() throws {
        let manager = makeManager(localID: .dd)
        manager.amSlowPoke = true
        manager.honk()
        let firstHonk = try #require(manager.honkEventID)

        manager.honk()

        #expect(manager.honkEventID != nil)
        #expect(manager.honkEventID != firstHonk)
        manager.amSlowPoke = false
        let lastHonk = manager.honkEventID
        manager.honk()
        #expect(manager.honkEventID == lastHonk)
    }

    @Test func reducedMotionKeepsTheMessageWithoutWobblingOrRippling() {
        for elapsed in stride(from: 0.0, through: 1.5, by: 0.1) {
            let frame = HonkAnimationFrame(elapsed: elapsed, reduceMotion: true)
            #expect(frame.isVisible)
            #expect(frame.opacity == 1)
            #expect(frame.rotation == 0)
            #expect(frame.badgeRotation == 0)
            #expect(frame.badgeScale == 1)
            #expect(frame.captionOffset == 0)
            #expect(frame.wave(0).opacity == 0)
            #expect(frame.wave(1).opacity == 0)
        }
    }

    @Test(arguments: [false, true])
    func honkPresentationIsGoneAfterTwoSeconds(reduceMotion: Bool) {
        for elapsed in [2.0, 2.5, Double.infinity] {
            let frame = HonkAnimationFrame(elapsed: elapsed, reduceMotion: reduceMotion)
            #expect(!frame.isVisible)
            #expect(frame.opacity == 0)
            #expect(frame.rotation == 0)
            #expect(frame.wave(0).opacity == 0)
            #expect(frame.wave(1).opacity == 0)
        }
    }

    private func makeManager(localID: PlayerId, round: Int = 4) -> GameManager {
        let manager = GameManager(connectionManager: .shared, signalingManager: .shared, preferences: Preferences())
        manager.gameState.round = round
        manager.gameState.currentPhase = .bidding
        manager.gameState.trumpSuit = .spades
        manager.gameState.playOrder = [.dd, .gg, .toto]
        for (index, player) in manager.gameState.players.enumerated() {
            player.tablePosition = player.id == localID ? .local : .left
            player.place = index + 1
            player.announcedTricks = Array(repeating: 0, count: round - 1)
            player.madeTricks = Array(repeating: 0, count: round - 1)
        }
        return manager
    }
}
