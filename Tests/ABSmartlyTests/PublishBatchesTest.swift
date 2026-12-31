import Foundation
import PromiseKit
import XCTest

@testable import ABSmartly

final class PublishBatchesTest: XCTestCase {
	private let http = HTTPClientMock()
	private var rejectBad = false
	private var statuses: [Int] = []
	private var onPut: (() -> Void)?

	private func makeClient() throws -> DefaultClient {
		http.putUrlQueryHeadersBodyClosure = { [unowned self] _, _, _, body in
			self.onPut?()
			if self.rejectBad && body?.range(of: Data(#""bad"#.utf8)) != nil {
				self.statuses.append(413)
			}
			return .value(
				DefaultHTTPResponse(
					status: self.statuses.isEmpty ? 200 : self.statuses.removeFirst(), statusMessage: "response",
					contentType: "text/html", content: Data("<html/>".utf8)))
		}
		return try DefaultClient(
			config: ClientConfig(
				apiKey: "test", application: "app", endpoint: "https://localhost", environment: "test"),
			httpClient: http)
	}

	private func makeContext() throws -> Context {
		let config = ContextConfig()
		config.publishDelay = -1
		config.setUnits(units: ["user_id": "1", "session_id": "2"])
		let client = try makeClient()
		return Context(
			config: config, clock: FixedClock(1_620_000_000_000), scheduler: SchedulerMock(),
			handler: DefaultContextPublisher(client: client), provider: ContextDataProviderMock(), logger: nil,
			parser: DefaultVariableParser(), matcher: AudienceMatcher(),
			promise: .value(try ContextData.decode(from: Data(#"{"experiments":[]}"#.utf8))))
	}

	private func settle(_ promise: Promise<Void>) throws {
		let done = expectation(description: "publish settled")
		promise.pipe { _ in done.fulfill() }
		wait(for: [done], timeout: 10)
		if let error = promise.error { throw error }
	}

	private var bodies: [Data] {
		http.putUrlQueryHeadersBodyReceivedInvocations.compactMap { $0.body }
	}

	private func names() throws -> [[String]] {
		try bodies.map { body in
			let data = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
			let goals = try XCTUnwrap(data["goals"] as? [[String: Any]])
			return goals.compactMap { $0["name"] as? String }
		}
	}

	func testRecoversAfterOutageWithinUTF8Limit() throws {
		let context = try makeContext()
		let payload = JSON(String(repeating: "🌊", count: 925_000))
		statuses = [401, 401, 401]
		for name in ["a", "b", "c"] {
			context.track(name, properties: ["text": payload])
			XCTAssertThrowsError(try settle(context.publish()))
		}
		XCTAssertEqual(context.getPendingCount(), 3)
		context.track("d", properties: ["text": payload])
		try settle(context.publish())
		XCTAssertTrue(bodies.allSatisfy { $0.count <= 9 * 1024 * 1024 })
		XCTAssertEqual(Array(try names().dropFirst(3)), [["a", "b"], ["c", "d"]])
		XCTAssertEqual(context.getPendingCount(), 0)
	}

	func testUnitFanoutAndTrackingDuringPartialFailure() throws {
		let context = try makeContext()
		for index in 0..<4501 { context.track("g\(index)") }
		statuses = [200, 401]
		onPut = { [weak self] in
			self?.onPut = nil
			context.track("later")
		}
		XCTAssertThrowsError(try settle(context.publish()))
		XCTAssertEqual(context.getPendingCount(), 2)
		try settle(context.publish())
		let groups = try names()
		XCTAssertEqual(groups.first?.count, 4500)
		XCTAssertEqual(groups.last, ["g4500", "later"])
	}

	func test413KeepsOnlyRejectedGoal() throws {
		let context = try makeContext()
		context.track("bad")
		context.track("ok")
		statuses = [413, 413]
		XCTAssertThrowsError(try settle(context.publish()))
		XCTAssertEqual(context.getPendingCount(), 1)
		try settle(context.close())
		XCTAssertEqual(try names(), [["bad", "ok"], ["bad"], ["ok"], ["bad"]])
	}

	func testBoundsConsecutiveRejections() throws {
		let context = try makeContext()
		for _ in 0..<8 { context.track("same") }
		statuses = Array(repeating: 413, count: 10)
		XCTAssertThrowsError(try settle(context.publish()))
		XCTAssertEqual(try names().map { $0.count }, [8, 4, 2, 1, 1])
		XCTAssertEqual(context.getPendingCount(), 8)
		statuses = []
		try settle(context.publish())
		XCTAssertEqual(try names().dropFirst(5).flatMap { $0 }.count, 8)
	}

	func testLargeSingleGoalPastAnOversizedOne() throws {
		let context = try makeContext()
		let mib = 1024 * 1024
		context.track("huge", properties: ["text": JSON(String(repeating: "x", count: 10 * mib))])
		context.track("large", properties: ["text": JSON(String(repeating: "x", count: 9 * mib))])
		XCTAssertThrowsError(try settle(context.publish()))
		XCTAssertEqual(context.getPendingCount(), 1)
		XCTAssertEqual(try names(), [["large"]])
		let size = try XCTUnwrap(bodies.first?.count)
		XCTAssertTrue(size > 9 * mib && size <= 10 * mib)
	}

	func testRetainsRejectedExposureAfterAcceptingGoal() throws {
		let context = try makeContext()
		context.setOverride(experimentName: "example", variant: 1)
		_ = context.getTreatment("example")
		context.track("ok")
		statuses = [413, 413]
		XCTAssertThrowsError(try settle(context.publish()))
		XCTAssertEqual(context.getPendingCount(), 1)
		XCTAssertEqual(bodies.count, 3)
		XCTAssertNotNil(bodies.last?.range(of: Data(#""ok""#.utf8)))
		try settle(context.publish())
		XCTAssertNotNil(bodies.last?.range(of: Data(#""example""#.utf8)))
		XCTAssertNil(bodies.last?.range(of: Data(#""ok""#.utf8)))
		XCTAssertEqual(context.getPendingCount(), 0)
	}

	func testDefersRejectedPairsBehindUntriedAndNewGoals() throws {
		let context = try makeContext()
		rejectBad = true
		for name in ["bad", "bad", "ok"] { context.track(name) }
		XCTAssertThrowsError(try settle(context.publish()))
		context.track("later")
		XCTAssertThrowsError(try settle(context.publish()))
		XCTAssertEqual(try names().filter { !$0.contains("bad") }, [["ok", "later"]])
		XCTAssertEqual(context.getPendingCount(), 2)
	}

	func testCapsRecoveryEvenWithInterleavedSuccesses() throws {
		let context = try makeContext()
		rejectBad = true
		for index in 0..<1000 { context.track(index.isMultiple(of: 2) ? "bad" : "ok") }
		XCTAssertThrowsError(try settle(context.publish()))
		let accepted = try names().filter { !$0.contains("bad") }.flatMap { $0 }
		XCTAssertFalse(accepted.isEmpty)
		XCTAssertLessThanOrEqual(bodies.count, 33)
		XCTAssertEqual(Int(context.getPendingCount()) + accepted.count, 1000)
	}

	func testSkipsKnownOversizedBodies() throws {
		let text = String(repeating: "x", count: 10 * 1024 * 1024 - 8192)
		let goal = GoalAchievement("huge", achievedAt: 0, properties: ["text": JSON(String(repeating: "x", count: 8192))])
		let event = PublishEvent(
			true, [], 0, [], Array(repeating: goal, count: 100), [Attribute("shared", value: JSON(text), setAt: 0)])
		var encodes = 0
		let batches = PublishBatches(event, deferred: [], goalsFirst: nil) { part in
			encodes += 1
			return try JSONEncoder().encode(part)
		}
		let client = try makeClient()
		XCTAssertThrowsError(try settle(batches.publish(using: client) { _ in XCTFail("Unexpected success") })) {
			XCTAssertEqual(($0 as? ABSmartlyError)?.errorMessage, "Publish payload exceeds 10 MiB")
		}
		XCTAssertEqual(encodes, 1)
		XCTAssertTrue(bodies.isEmpty)
		XCTAssertEqual(batches.pending.deferred.count, 100)
	}

	func testSendsExactLimitAfterOversizedGoal() throws {
		let context = try makeContext()
		let limit = 10 * 1024 * 1024
		context.setAttribute(name: "shared", value: JSON(String(repeating: "x", count: limit - 8192)))
		func track(_ length: Int) {
			context.track("goal", properties: ["text": JSON(String(repeating: "x", count: length))])
		}
		track(0)
		try settle(context.publish())
		let overhead = try XCTUnwrap(bodies.first?.count)
		track(limit - overhead + 1)
		track(limit - overhead)
		XCTAssertThrowsError(try settle(context.publish())) {
			XCTAssertEqual(($0 as? ABSmartlyError)?.errorMessage, "Publish payload exceeds 10 MiB")
		}
		XCTAssertEqual(bodies.map(\.count), [overhead, limit])
		XCTAssertEqual(context.getPendingCount(), 1)
	}

	func testIncludesSharedAttributesInNineMiBTarget() throws {
		let context = try makeContext()
		context.setAttribute(name: "text", value: JSON(String(repeating: "x", count: 9 * 1024 * 1024)))
		context.track("a")
		context.track("b")
		try settle(context.publish())
		XCTAssertEqual(try names(), [["a"], ["b"]])
	}

	func testRotatesRejectedEventsWhenAnOlderGoalBecomesDeliverable() throws {
		for exposures in [true, false] {
			let context = try makeContext()
			for name in ["bad1", "bad2"] {
				if exposures {
					context.setOverride(experimentName: name, variant: 1)
					_ = context.getTreatment(name)
				} else {
					context.track(name)
				}
			}
			context.track("recover")
			rejectBad = false
			statuses = Array(repeating: 413, count: 32)
			for _ in 0..<2 {
				XCTAssertThrowsError(try settle(context.publish()))
				XCTAssertEqual(context.getPendingCount(), 3)
			}
			let start = bodies.count
			statuses = []
			rejectBad = true
			for _ in 0..<2 {
				XCTAssertThrowsError(try settle(context.publish()))
			}
			let accepted = bodies.dropFirst(start).filter { $0.range(of: Data(#""bad"#.utf8)) == nil }
			XCTAssertEqual(accepted.count, 1)
			XCTAssertNotNil(accepted.first?.range(of: Data(#""recover""#.utf8)))
			XCTAssertEqual(context.getPendingCount(), 2)
		}
	}

	func testRetriesRecoveredGoalDespiteNewRejectionsOnEveryPublish() throws {
		let context = try makeContext()
		context.track("recover")
		statuses = [413]
		XCTAssertThrowsError(try settle(context.publish()))
		rejectBad = true
		for _ in 0..<3 {
			for name in ["fresh", "bad", "bad"] { context.track(name) }
			XCTAssertThrowsError(try settle(context.publish()))
		}
		let accepted = try names().dropFirst().filter { !$0.contains("bad") }.flatMap { $0 }
		XCTAssertEqual(accepted, ["recover", "fresh", "fresh", "fresh"])
		XCTAssertEqual(context.getPendingCount(), 6)
	}

	func testDeliversGoalsWhileRejectedExposuresKeepArriving() throws {
		rejectBad = true
		for count in [1, 2] {
			let context = try makeContext()
			let start = bodies.count
			for round in 0..<6 {
				for i in 0..<count {
					let name = "bad-\(round)-\(i)"
					context.setOverride(experimentName: name, variant: 1)
					_ = context.getTreatment(name)
				}
				context.track("goal-\(round)")
				XCTAssertThrowsError(try settle(context.publish()))
				if !round.isMultiple(of: 2) {
					let accepted = try bodies.dropFirst(start).flatMap { body -> [String] in
						guard body.range(of: Data(#""bad"#.utf8)) == nil else { return [] }
						let data = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
						let goals = try XCTUnwrap(data["goals"] as? [[String: Any]])
						return goals.compactMap { $0["name"] as? String }
					}
					XCTAssertEqual(accepted, (0...round).map { "goal-\($0)" })
					XCTAssertEqual(Int(context.getPendingCount()), count * (round + 1))
				}
			}
		}
	}

	func testRetainsExposuresWhileRejectedGoalsKeepArriving() throws {
		let context = try makeContext()
		rejectBad = true
		for round in 0..<7 {
			let name = "visible-\(round)"
			context.setOverride(experimentName: name, variant: 1)
			_ = context.getTreatment(name)
			context.track("bad1")
			context.track("bad2")
			XCTAssertThrowsError(try settle(context.publish()))
			let accepted = try bodies.flatMap { body -> [String] in
				guard body.range(of: Data(#""bad"#.utf8)) == nil else { return [] }
				let data = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
				let exposures = try XCTUnwrap(data["exposures"] as? [[String: Any]])
				return exposures.compactMap { $0["name"] as? String }
			}
			XCTAssertEqual(Int(context.getPendingCount()) + accepted.count, 3 * (round + 1))
			if round.isMultiple(of: 2) {
				XCTAssertEqual(accepted, (0...round).map { "visible-\($0)" })
			}
		}
	}

	func testReturnsPriorityToGoalsWhenTheRejectedEventTypeChanges() throws {
		let context = try makeContext()
		rejectBad = true
		for round in 0..<2 {
			let name = "visible-\(round)"
			context.setOverride(experimentName: name, variant: 1)
			_ = context.getTreatment(name)
			context.track("bad1")
			context.track("bad2")
			XCTAssertThrowsError(try settle(context.publish()))
		}
		for round in 0..<4 {
			for i in 0..<2 {
				let name = "bad-\(round)-\(i)"
				context.setOverride(experimentName: name, variant: 1)
				_ = context.getTreatment(name)
			}
			context.track("goal-\(round)")
			XCTAssertThrowsError(try settle(context.publish()))
		}
		let accepted = try bodies.flatMap { body -> [String] in
			guard body.range(of: Data(#""bad"#.utf8)) == nil else { return [] }
			let data = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
			let goals = data["goals"] as? [[String: Any]] ?? []
			return goals.compactMap { $0["name"] as? String }
		}
		XCTAssertEqual(accepted, ["goal-0", "goal-1", "goal-2", "goal-3"])
		XCTAssertEqual(context.getPendingCount(), 12)
	}

	func testSendsHeldExposuresAfterTheLastRetryRecovers() throws {
		let context = try makeContext()
		context.track("retry")
		statuses = [413]
		XCTAssertThrowsError(try settle(context.publish()))
		context.setOverride(experimentName: "visible", variant: 1)
		_ = context.getTreatment("visible")
		context.track("fresh")
		try settle(context.publish())
		XCTAssertEqual(context.getPendingCount(), 0)
		let accepted = bodies.dropFirst()
		for value in ["retry", "fresh", "visible"] {
			XCTAssertEqual(accepted.filter { $0.range(of: Data(value.utf8)) != nil }.count, 1)
		}
	}

	func testOverlappingPublishesDoNotResetTheWaitingExposuresTurn() throws {
		let context = try makeContext()
		rejectBad = true
		context.track("bad")
		XCTAssertThrowsError(try settle(context.publish()))
		context.setOverride(experimentName: "visible", variant: 1)
		_ = context.getTreatment("visible")
		for _ in 0..<2 {
			context.track("bad")
			var nested: Promise<Void>?
			onPut = { [weak self] in
				self?.onPut = nil
				context.track("concurrent")
				nested = context.publish()
			}
			XCTAssertThrowsError(try settle(context.publish()))
			try settle(XCTUnwrap(nested))
		}
		let accepted = bodies.filter { $0.range(of: Data(#""bad"#.utf8)) == nil }
		XCTAssertEqual(accepted.filter { $0.range(of: Data("visible".utf8)) != nil }.count, 1)
		XCTAssertEqual(accepted.filter { $0.range(of: Data("concurrent".utf8)) != nil }.count, 2)
		XCTAssertEqual(context.getPendingCount(), 3)
	}

	func testInterruptionDoesNotUseUpTheWaitingGoalsTurn() throws {
		let context = try makeContext()
		context.track("bad")
		statuses = [413]
		XCTAssertThrowsError(try settle(context.publish()))
		context.setOverride(experimentName: "bad-exposure", variant: 1)
		_ = context.getTreatment("bad-exposure")
		context.track("visible")
		statuses = [401]
		XCTAssertThrowsError(try settle(context.publish()))
		rejectBad = true
		XCTAssertThrowsError(try settle(context.publish()))
		let accepted = bodies.filter { $0.range(of: Data(#""bad"#.utf8)) == nil }
		XCTAssertEqual(accepted.count, 1)
		XCTAssertNotNil(accepted.first?.range(of: Data("visible".utf8)))
		XCTAssertEqual(context.getPendingCount(), 2)
	}

	private static func eventNames(_ body: Data) throws -> [String] {
		let object = try JSONSerialization.jsonObject(with: body) as? [String: Any]
		return ["exposures", "goals"].flatMap { key in
			(object?[key] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
		}
	}

	func testPrioritizesWaitingEventsAfterBatchOnlyRejections() throws {
		for initial in [63, 64] {
			try checkBatchOnlyRejections(initial: initial)
		}
	}

	private func checkBatchOnlyRejections(initial: Int) throws {
		let context = try makeContext()
		onPut = { [unowned self] in
			guard let body = self.bodies.last, let names = try? Self.eventNames(body) else {
				return XCTFail("Missing publish body")
			}
			self.statuses.append(names.count == 1 ? 200 : 413)
		}
		let replenish = initial == 63 ? 27 : 26
		var tracked: [String] = []
		var delivered: [String] = []
		for round in 0..<6 {
			for i in 0..<(round == 0 ? initial : replenish) {
				let name = "e-\(round)-\(i)"
				context.setOverride(experimentName: name, variant: 1)
				_ = context.getTreatment(name)
				tracked.append(name)
			}
			let newGoals = [1, 0, 0, 64, 27, 27][round]
			for i in 0..<newGoals {
				let name = "g-\(round)-\(i)"
				context.track(name)
				tracked.append(name)
			}
			if round == 1 && initial == 64 {
				let respond = onPut
				onPut = nil
				statuses = [401]
				XCTAssertThrowsError(try settle(context.publish()))
				onPut = respond
			}
			let start = bodies.count
			XCTAssertThrowsError(try settle(context.publish()))
			let requests = try bodies.dropFirst(start).map(Self.eventNames)
			let accepted = requests.filter { $0.count == 1 }.flatMap { $0 }
			XCTAssertEqual(requests.drop(while: { $0.count == 1 }).count, 33)
			if round == 0 {
				XCTAssertEqual(requests.first, tracked)
				XCTAssertEqual(accepted, Array(tracked.prefix(replenish)))
			} else if round == 1 {
				XCTAssertEqual(accepted.first, "g-0-0")
			} else if round == 4 {
				XCTAssertEqual(accepted.first, "g-3-0")
			} else if round == 5 {
				XCTAssertEqual(accepted.first?.hasPrefix("e-"), true)
			}
			delivered += accepted
			XCTAssertEqual(Set(delivered).count, delivered.count)
			XCTAssertEqual(Int(context.getPendingCount()), tracked.count - delivered.count)
		}
		onPut = nil
		let beforeDrain = bodies.count
		try settle(context.publish())
		let drained = try bodies.dropFirst(beforeDrain).flatMap(Self.eventNames)
		XCTAssertEqual((delivered + drained).sorted(), tracked.sorted())
		XCTAssertEqual(context.getPendingCount(), 0)
	}
}
