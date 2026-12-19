import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// Logic 13.0 (7801), fr, Mixer hidden, another track selected: the rename's own exclusive
/// selection refuses `selection_not_exclusive` before any write, while `track.select` reaches the
/// target over MCU. The plain index route retries once after `track.select`, and only then.
@Suite("tracks.rename retries once after track.select on a pre-write selection refusal")
struct RenameSelectionRetryTests {
    static let refusal = #"{"state":"C","success":false,"error":"selection_not_exclusive","write_attempted":false}"#

    @Test("A pre-write selection refusal is retried once after a verified track.select")
    func retriesOnceAfterVerifiedSelect() async {
        let router = ChannelRouter()
        let mcu = MockChannel(id: .mcu, successEnvelope: #"{"state":"A","success":true,"verified":true}"#)
        let ax = MockChannel(id: .accessibility, failWith: Self.refusal)
        await router.register(mcu)
        await router.register(ax)
        let result = await TrackDispatcher.handle(
            command: "rename", params: ["index": .int(2), "name": .string("Piano")],
            router: router, cache: StateCache())
        #expect(result.isError == true)
        #expect(await mcu.executedOps.map(\.0) == ["track.select"])
        #expect(await ax.executedOps.map(\.0) == ["track.rename", "track.rename"])
        let text = sharedToolText(result)
        #expect(text.contains("\"retried_after_select\":true"))
        #expect(text.contains("\"selection_write_attempted\":true"))
    }

    @Test("An unverified track.select is reported and the rename is not retried")
    func unverifiedSelectIsNotRetried() async {
        let router = ChannelRouter()
        let ax = MockChannel(id: .accessibility, failWith: Self.refusal)
        await router.register(ax)
        let result = await TrackDispatcher.handle(
            command: "rename", params: ["index": .int(2), "name": .string("Piano")],
            router: router, cache: StateCache())
        #expect(result.isError == true)
        #expect(await ax.executedOps.map(\.0) == ["track.rename", "track.select"])
        let text = sharedToolText(result)
        #expect(text.contains("\"retried_after_select\":false"))
        #expect(text.contains("\"selection_write_attempted\":true"))
    }

    @Test("Any other rename failure is not retried")
    func otherFailureIsNotRetried() async {
        let router = ChannelRouter()
        let ax = MockChannel(id: .accessibility,
            failWith: #"{"state":"C","success":false,"error":"selection_not_exclusive","write_attempted":true}"#)
        await router.register(ax)
        _ = await TrackDispatcher.handle(
            command: "rename", params: ["index": .int(2), "name": .string("Piano")],
            router: router, cache: StateCache())
        #expect(await ax.executedOps.map(\.0) == ["track.rename"])
    }

    @Test("A successful rename routes nothing else")
    func successIsUnchanged() async {
        let router = ChannelRouter()
        let ax = MockChannel(id: .accessibility)
        await router.register(ax)
        _ = await TrackDispatcher.handle(
            command: "rename", params: ["index": .int(2), "name": .string("Piano")],
            router: router, cache: StateCache())
        #expect(await ax.executedOps.map(\.0) == ["track.rename"])
    }

    @Test("Only a JSON refusal naming selection_not_exclusive with write_attempted false qualifies")
    func classifier() {
        #expect(TrackDispatcher.isPreWriteSelectionRefusal(Self.refusal))
        #expect(!TrackDispatcher.isPreWriteSelectionRefusal("selection_not_exclusive"))
        #expect(!TrackDispatcher.isPreWriteSelectionRefusal(#"{"error":"element_not_found","write_attempted":false}"#))
    }
}
