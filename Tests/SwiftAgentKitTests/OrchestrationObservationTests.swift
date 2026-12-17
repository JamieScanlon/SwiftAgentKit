import Foundation
import Testing
import SwiftAgentKit

@Suite struct OrchestrationObservationTests {
    @Test("OrchestrationObservationCoordinator emits monotonic generation", .timeLimit(.minutes(1)))
    func testSnapshotGenerationMonotonic() async throws {
        struct MinimalLLM: LLMProtocol {
            /// Slow to subscribe to, so a change that comes before the subscription is always missed.
            var stateUpdates: AsyncStream<LLMRuntimeState> {
                Thread.sleep(forTimeInterval: 0.05)
                return AsyncStream {
                    $0.yield(currentState)
                    $0.finish()
                }
            }
            func getModelName() -> String { "minimal" }
            func getCapabilities() -> [LLMCapability] { [.completion] }
            func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse {
                .complete(content: "ok")
            }
            func stream(_ messages: [Message], config: LLMRequestConfig) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
                AsyncThrowingStream { $0.finish() }
            }
        }

        let hub = AgenticLoopStateHub()
        let coord = OrchestrationObservationCoordinator(llm: MinimalLLM(), agenticLoopStateHub: hub)

        // A subscriber gets every change made after `snapshotUpdates()` returned, however soon.
        let stream = coord.snapshotUpdates()
        let loopID = AgenticLoopID.orchestratorSession(UUID())
        hub.publish(loopID, .started)
        hub.publish(loopID, .completed)

        // The first snapshot, the model's current state and the two changes.
        var generations: [UInt64] = []
        for await event in stream {
            generations.append(event.generation)
            if generations.count == 4 { break }
        }
        #expect(generations == [1, 2, 3, 4])
    }

    @Test("Snapshots emitted at the same time arrive in order, and the last one is current", .timeLimit(.minutes(1)))
    func testSimultaneousEmissionsStayOrdered() async throws {
        let hub = AgenticLoopStateHub()
        let coord = OrchestrationObservationCoordinator(llm: StatefulLLM(baseLLM: FastLLM()), agenticLoopStateHub: hub)
        let first = coord.snapshotUpdates()
        let loopID = AgenticLoopID.orchestratorSession(UUID())
        // Each new subscriber causes an emission of its own, next to those for the changes.
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<500 {
                group.addTask { hub.publish(loopID, .executingTools) }
                group.addTask { _ = coord.snapshotUpdates() }
            }
        }
        hub.publish(loopID, .completed)

        var previous: UInt64 = 0
        for await event in first {
            #expect(event.generation == previous + 1)
            previous = event.generation
            if event.snapshot.agenticLoopStates[loopID] == .completed { break }
        }
    }

    @Test("currentSnapshot includes latest agentic and request states")
    func testCurrentSnapshotAggregation() async throws {
        struct MinimalLLM: LLMProtocol {
            func getModelName() -> String { "minimal" }
            func getCapabilities() -> [LLMCapability] { [.completion] }
            func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse {
                .complete(content: "ok")
            }
            func stream(_ messages: [Message], config: LLMRequestConfig) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
                AsyncThrowingStream { $0.finish() }
            }
        }

        let llm = StatefulLLM(baseLLM: MinimalLLM())
        let hub = AgenticLoopStateHub()
        let coord = OrchestrationObservationCoordinator(llm: llm, agenticLoopStateHub: hub)
        let loopID = AgenticLoopID.orchestratorSession(UUID())
        hub.publish(loopID, .executingTools)

        let rid = LLMRequestID()
        _ = try await LLMRequestID.$current.withValue(rid) {
            try await llm.send([], config: LLMRequestConfig())
        }

        let snap = coord.currentSnapshot()
        #expect(snap.agenticLoopStates[loopID] == .executingTools)
        #expect(snap.perRequestStates[rid] == .completed)
    }

    @Test("reconcilingStaleInFlightPhases clears stale per-request phases when runtime is idle")
    func testReconcilePerRequestWhenIdle() {
        let rid = LLMRequestID()
        let snap = OrchestrationSnapshot(
            llmRuntime: .idle(.ready),
            perRequestStates: [rid: .generating(.responding)],
            agenticLoopStates: [:]
        ).reconcilingStaleInFlightPhases()
        #expect(snap.perRequestStates[rid] == .completed)
    }

    @Test("reconcilingStaleInFlightPhases preserves tool execution when runtime is idle")
    func testReconcilePreservesToolPhases() {
        let loopID = AgenticLoopID.orchestratorSession(UUID())
        let snap = OrchestrationSnapshot(
            llmRuntime: .idle(.ready),
            perRequestStates: [:],
            agenticLoopStates: [loopID: .executingTools]
        ).reconcilingStaleInFlightPhases()
        #expect(snap.agenticLoopStates[loopID] == .executingTools)
    }

    @Test("reconcilingStaleInFlightPhases maps stale agentic in-progress to completed when runtime is idle")
    func testReconcileAgenticBetweenIterationsWhenIdle() {
        let loopID = AgenticLoopID.orchestratorSession(UUID())
        let snap = OrchestrationSnapshot(
            llmRuntime: .idle(.completed),
            perRequestStates: [:],
            agenticLoopStates: [loopID: .betweenIterations]
        ).reconcilingStaleInFlightPhases()
        #expect(snap.agenticLoopStates[loopID] == .completed)
    }

    @Test("reconcilingStaleInFlightPhases leaves snapshot unchanged while runtime is generating")
    func testReconcileNoOpWhileGenerating() {
        let loopID = AgenticLoopID.orchestratorSession(UUID())
        let raw = OrchestrationSnapshot(
            llmRuntime: .generating(.reasoning),
            perRequestStates: [:],
            agenticLoopStates: [loopID: .betweenIterations]
        )
        let snap = raw.reconcilingStaleInFlightPhases()
        #expect(snap == raw)
    }
}
