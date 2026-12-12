import BeadsCore
import BeadsPresentation
import Testing

@Suite("ViewSwitchTransition: instant sidebar response while the center pane softens and settles")
struct ViewSwitchTransitionTests {
    @Test("idle displays the committed view and is not softened")
    func idleState() {
        let transition = ViewSwitchTransition()
        #expect(transition.phase == .idle)
        #expect(!transition.isSoftened)
        #expect(transition.displayedView(committed: .frontier) == .frontier)
    }

    @Test("normal switch moves sidebar immediately, commits, settles, and returns to idle")
    func normalFlow() {
        var transition = ViewSwitchTransition()

        let started = transition.begin(to: .inFlight, current: .frontier)
        #expect(started)
        #expect(transition.phase == .softening(target: .inFlight))
        #expect(transition.isSoftened)
        #expect(transition.displayedView(committed: .frontier) == .inFlight)

        let gen = transition.generation
        #expect(transition.isCurrent(generation: gen))

        let committed = transition.markCommitted(generation: gen)
        #expect(committed)
        #expect(transition.phase == .settling(target: .inFlight))
        #expect(transition.isSoftened)
        #expect(transition.displayedView(committed: .inFlight) == .inFlight)

        transition.finish(generation: gen)
        #expect(transition.phase == .idle)
        #expect(!transition.isSoftened)
        #expect(transition.displayedView(committed: .inFlight) == .inFlight)
    }

    @Test("clicking the already-active view is a no-op")
    func sameViewIsNoOp() {
        var transition = ViewSwitchTransition()
        let started = transition.begin(to: .frontier, current: .frontier)
        #expect(!started)
        #expect(transition.phase == .idle)
        #expect(transition.generation == 0)
    }

    @Test("rapid clicks advance generation and ignore stale completions")
    func rapidClicks() {
        var transition = ViewSwitchTransition()

        let firstStarted = transition.begin(to: .inFlight, current: .frontier)
        #expect(firstStarted)
        let firstGen = transition.generation

        let secondStarted = transition.begin(to: .everything, current: .frontier)
        #expect(secondStarted)
        let secondGen = transition.generation
        #expect(secondGen > firstGen)
        #expect(transition.displayedView(committed: .frontier) == .everything)

        // Clicking the same pending target again is a no-op.
        let repeatStarted = transition.begin(to: .everything, current: .frontier)
        #expect(!repeatStarted)
        #expect(transition.generation == secondGen)

        // Stale generation cannot commit or finish the newer switch.
        let staleCommitted = transition.markCommitted(generation: firstGen)
        #expect(!staleCommitted)
        transition.finish(generation: firstGen)
        #expect(transition.phase == .softening(target: .everything))

        let currentCommitted = transition.markCommitted(generation: secondGen)
        #expect(currentCommitted)
        transition.finish(generation: secondGen)
        #expect(transition.phase == .idle)
    }

    @Test("clicking back to the committed view mid-softening cancels cleanly")
    func clickBackToCommittedMidSoftening() {
        var transition = ViewSwitchTransition()

        let started = transition.begin(to: .inFlight, current: .frontier)
        #expect(started)
        let staleGen = transition.generation

        let backStarted = transition.begin(to: .frontier, current: .frontier)
        #expect(!backStarted)
        #expect(transition.phase == .idle)
        #expect(!transition.isSoftened)
        #expect(transition.displayedView(committed: .frontier) == .frontier)

        let staleCommitted = transition.markCommitted(generation: staleGen)
        #expect(!staleCommitted)
        transition.finish(generation: staleGen)
        #expect(transition.phase == .idle)
    }

    @Test("syncExternal keeps our own settling commit and cancels external changes")
    func syncExternalBehavior() {
        var transition = ViewSwitchTransition()
        let started = transition.begin(to: .inFlight, current: .frontier)
        #expect(started)
        let gen = transition.generation
        let committed = transition.markCommitted(generation: gen)
        #expect(committed)

        // Our own commit arriving while settling is expected, not external.
        let cancelledOwn = transition.syncExternal(committed: .inFlight)
        #expect(!cancelledOwn)
        #expect(transition.phase == .settling(target: .inFlight))

        // An external switch to a different view cancels the settling phase.
        let cancelledExternal = transition.syncExternal(committed: .stuck)
        #expect(cancelledExternal)
        #expect(transition.phase == .idle)

        // An external switch while softening cancels it too.
        let startedAgain = transition.begin(to: .pipeline, current: .stuck)
        #expect(startedAgain)
        let cancelledSoftening = transition.syncExternal(committed: .everything)
        #expect(cancelledSoftening)
        #expect(transition.phase == .idle)
    }

    @Test("cancel resets to idle and invalidates the in-flight generation")
    func cancelInvalidatesGeneration() {
        var transition = ViewSwitchTransition()
        let started = transition.begin(to: .inFlight, current: .frontier)
        #expect(started)
        let gen = transition.generation

        transition.cancel()
        #expect(transition.phase == .idle)
        #expect(!transition.isSoftened)
        #expect(!transition.isCurrent(generation: gen))
        let committed = transition.markCommitted(generation: gen)
        #expect(!committed)
    }
}
