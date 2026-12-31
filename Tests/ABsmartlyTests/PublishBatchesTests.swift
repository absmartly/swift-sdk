import Foundation
import Testing

@testable import ABsmartly

@Suite struct PublishBatchesTests {
	@Test func recoversAfterOutageWithinUTF8Limit() async throws {
		let env = ContextEnv()
		let context = env.context()
		let payload = JSONValue.string(String(repeating: "🌊", count: 925_000))
		for name in ["a", "b", "c"] {
			context.track(name, properties: ["text": payload])
			env.transport.enqueue(status: 401)
			await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		}
		#expect(context.pendingEventCount == 3)
		context.track("d", properties: ["text": payload])
		try await context.publish()
		let sizes = env.transport.publishes.map { $0.body!.count }
		#expect(sizes.allSatisfy { $0 <= 9 * 1024 * 1024 })
		#expect(env.log.publishes.map { $0.goals.map(\.name) } == [["a", "b"], ["c", "d"]])
		#expect(context.pendingEventCount == 0)
	}

	@Test func countsUnitFanoutAndRestoresOnlyUnconfirmedEvents() async throws {
		let env = ContextEnv()
		let context = env.context(units: ["user_id": "1", "session_id": "2"])
		_ = context.treatment(for: "exp_test_ab")
		for index in 0..<4500 { context.track("g\(index)") }
		env.transport.enqueue { _ in
			context.track("later")
			return HTTPResponse(statusCode: 200, body: Data())
		}
		env.transport.enqueue(status: 401)
		await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		#expect(context.pendingEventCount == 2)
		#expect(env.log.publishes.first?.goals.count == 4499)
		#expect(env.log.publishes.first?.exposures.count == 1)
		try await context.publish()
		#expect(env.log.publishes.last?.goals.map(\.name) == ["g4499", "later"])
	}

	@Test func splits413AndKeepsRejectedGoal() async throws {
		let env = ContextEnv()
		let context = env.context()
		context.track("bad")
		context.track("ok")
		for _ in 0..<2 { env.transport.enqueue(status: 413, body: Data("<html/>".utf8)) }
		await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		#expect(env.publishCount == 3)
		#expect(context.pendingEventCount == 1)
		#expect(env.log.publishes.first?.goals.map(\.name) == ["ok"])
		try await context.close()
		#expect(env.log.publishes.last?.goals.map(\.name) == ["bad"])
	}

	@Test func retainsRejectedExposureAfterAcceptingGoal() async throws {
		let env = ContextEnv()
		let context = env.context()
		_ = context.treatment(for: "exp_test_ab")
		context.track("ok")
		env.transport.enqueue(status: 413)
		env.transport.enqueue(status: 413)
		await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		#expect(env.log.publishes.first?.goals.map(\.name) == ["ok"])
		#expect(context.pendingEventCount == 1)
		try await context.publish()
		#expect(env.log.publishes.last?.exposures.count == 1)
		#expect(env.log.publishes.last?.goals.isEmpty == true)
		#expect(context.pendingEventCount == 0)
	}

	@Test func limitsRemoteRejections() async throws {
		let env = ContextEnv()
		let context = env.context()
		for _ in 0..<8 { context.track("same") }
		env.transport.defaultPublishStatus = 413
		await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		#expect(env.publishCount == 5)
		#expect(context.pendingEventCount == 8)
		env.transport.defaultPublishStatus = 200
		try await context.publish()
		#expect(env.log.publishes.flatMap(\.goals).count == 8)
	}

	@Test func allowsLargeSingleGoalAndSkipsOversizedOne() async throws {
		let env = ContextEnv()
		let context = env.context()
		let mib = 1024 * 1024
		context.track("huge", properties: ["text": .string(String(repeating: "x", count: 10 * mib))])
		context.track("large", properties: ["text": .string(String(repeating: "x", count: 9 * mib))])
		await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		#expect(context.pendingEventCount == 1)
		#expect(env.publishCount == 1)
		let size = try #require(env.transport.publishes.first?.body?.count)
		#expect(size > 9 * mib && size <= 10 * mib)
		#expect(env.log.publishes.first?.goals.map(\.name) == ["large"])
	}

	@Test func defersRejectedPairsBehindUntriedAndNewGoals() async throws {
		let env = ContextEnv()
		let context = env.context()
		for name in ["bad", "bad", "ok"] { context.track(name) }
		for _ in 0..<12 {
			env.transport.enqueue { request in
				let bad = request.body?.range(of: Data(#""bad""#.utf8)) != nil
				return HTTPResponse(statusCode: bad ? 413 : 200, body: Data())
			}
		}
		await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		context.track("later")
		await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		#expect(env.log.publishes.flatMap(\.goals).map(\.name) == ["ok", "later"])
		#expect(context.pendingEventCount == 2)
	}

	@Test func capsRecoveryEvenWithInterleavedSuccesses() async throws {
		let env = ContextEnv()
		let context = env.context()
		for i in 0..<1000 { context.track(i.isMultiple(of: 2) ? "bad" : "ok") }
		for _ in 0..<34 {
			env.transport.enqueue { request in
				let bad = request.body?.range(of: Data(#""bad""#.utf8)) != nil
				return HTTPResponse(statusCode: bad ? 413 : 200, body: Data())
			}
		}
		await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		let accepted = env.log.publishes.flatMap(\.goals)
		#expect(!accepted.isEmpty)
		#expect(accepted.allSatisfy { $0.name == "ok" })
		#expect(env.publishCount <= 33)
		#expect(context.pendingEventCount + accepted.count == 1000)
	}

	@Test func skipsKnownOversizedBodies() throws {
		let text = String(repeating: "x", count: 10 * 1024 * 1024 - 8192)
		let goal = Goal(name: "huge", achievedAt: 0, properties: ["text": .string(String(repeating: "x", count: 8192))])
		let event = PublishEvent(
			units: [], publishedAt: 0, exposures: [], goals: Array(repeating: goal, count: 100),
			attributes: [.init(name: "shared", value: .string(text), setAt: 0)])
		var encodes = 0
		var batches = PublishBatches(event, deferred: [], goalsFirst: nil) { part in
			encodes += 1
			return try JSONEncoder.absmartly().encode(part)
		}
		#expect(throws: ABsmartlyError.decoding("Publish payload exceeds 10 MiB")) { try batches.next() }
		#expect(encodes == 1)
		#expect(batches.pending.deferred.count == 100)
	}

	@Test func sendsExactLimitAfterOversizedGoal() async throws {
		let env = ContextEnv()
		let context = env.context(attributes: [
			"shared": .string(String(repeating: "x", count: 10 * 1024 * 1024 - 8192))
		])
		func track(_ length: Int) {
			context.track("goal", properties: ["text": .string(String(repeating: "x", count: length))])
		}
		track(0)
		try await context.publish()
		let limit = 10 * 1024 * 1024
		let overhead = try #require(env.transport.publishes.first?.body?.count)
		track(limit - overhead + 1)
		track(limit - overhead)
		await #expect(throws: ABsmartlyError.decoding("Publish payload exceeds 10 MiB")) { try await context.publish() }
		#expect(env.publishCount == 2)
		#expect(env.transport.publishes.last?.body?.count == limit)
		#expect(context.pendingEventCount == 1)
	}

	@Test func includesSharedAttributesInNineMiBTarget() async throws {
		let env = ContextEnv()
		let context = env.context(attributes: ["text": .string(String(repeating: "x", count: 9 * 1024 * 1024))])
		context.track("a")
		context.track("b")
		try await context.publish()
		#expect(env.log.publishes.map { $0.goals.map(\.name) } == [["a"], ["b"]])
	}

	@Test(arguments: [true, false])
	func rotatesRejectedEventsWhenAnOlderGoalBecomesDeliverable(exposures: Bool) async throws {
		let env = ContextEnv(retries: 3)
		let context = env.context()
		for name in ["bad1", "bad2"] {
			if exposures {
				context.setOverride(1, for: name)
				_ = context.treatment(for: name)
			} else {
				context.track(name)
			}
		}
		context.track("recover")
		env.transport.defaultPublishStatus = 413
		for _ in 0..<2 {
			await #expect(throws: ABsmartlyError.self) { try await context.publish() }
			#expect(context.pendingEventCount == 3)
		}
		for _ in 0..<24 {
			env.transport.enqueue { request in
				let bad = request.body?.range(of: Data(#""bad"#.utf8)) != nil
				return HTTPResponse(statusCode: bad ? 413 : 200, body: Data())
			}
		}
		for _ in 0..<2 {
			await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		}
		#expect(env.log.publishes.flatMap(\.goals).map(\.name) == ["recover"])
		#expect(context.pendingEventCount == 2)
	}

	@Test func retriesOnlyTransientResponsesWithinABatch() async throws {
		let env = ContextEnv(retries: 3)
		let context = env.context()
		context.track("a")
		context.track("b")
		env.transport.enqueue(status: 413)
		for _ in 0..<3 { env.transport.enqueue(status: 503) }
		await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		let sizes = env.transport.publishes.map { $0.body!.count }
		try #require(sizes.count == 4)
		#expect(sizes[0] > sizes[1])
		#expect(Set(sizes.dropFirst()).count == 1)
		#expect(context.pendingEventCount == 2)
	}

	@Test func retriesRecoveredGoalDespiteNewRejectionsOnEveryPublish() async throws {
		let env = ContextEnv()
		let context = env.context()
		context.track("recover")
		env.transport.enqueue(status: 413)
		await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		for _ in 0..<32 {
			env.transport.enqueue { request in
				let bad = request.body?.range(of: Data(#""bad""#.utf8)) != nil
				return HTTPResponse(statusCode: bad ? 413 : 200, body: Data())
			}
		}
		for _ in 0..<3 {
			for name in ["fresh", "bad", "bad"] { context.track(name) }
			await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		}
		#expect(env.log.publishes.flatMap(\.goals).map(\.name) == ["recover", "fresh", "fresh", "fresh"])
		#expect(context.pendingEventCount == 6)
	}

	@Test(arguments: [1, 2])
	func deliversGoalsWhileRejectedExposuresKeepArriving(count: Int) async throws {
		let env = ContextEnv()
		let context = env.context()
		for _ in 0..<64 {
			env.transport.enqueue { request in
				let bad = request.body?.range(of: Data(#""bad"#.utf8)) != nil
				return HTTPResponse(statusCode: bad ? 413 : 200, body: Data())
			}
		}
		for round in 0..<6 {
			for i in 0..<count {
				let name = "bad-\(round)-\(i)"
				context.setOverride(1, for: name)
				_ = context.treatment(for: name)
			}
			context.track("goal-\(round)")
			await #expect(throws: ABsmartlyError.self) { try await context.publish() }
			if !round.isMultiple(of: 2) {
				let accepted = env.log.publishes.flatMap(\.goals).map(\.name)
				#expect(accepted == (0...round).map { "goal-\($0)" })
				#expect(context.pendingEventCount == count * (round + 1))
			}
		}
	}

	@Test func retainsExposuresWhileRejectedGoalsKeepArriving() async throws {
		let env = ContextEnv()
		let context = env.context()
		for _ in 0..<64 {
			env.transport.enqueue { request in
				let bad = request.body?.range(of: Data(#""bad"#.utf8)) != nil
				return HTTPResponse(statusCode: bad ? 413 : 200, body: Data())
			}
		}
		for round in 0..<7 {
			let name = "visible-\(round)"
			context.setOverride(1, for: name)
			_ = context.treatment(for: name)
			context.track("bad1")
			context.track("bad2")
			await #expect(throws: ABsmartlyError.self) { try await context.publish() }
			let accepted = env.log.publishes.flatMap(\.exposures).map(\.name)
			#expect(context.pendingEventCount + accepted.count == 3 * (round + 1))
			if round.isMultiple(of: 2) {
				#expect(accepted == (0...round).map { "visible-\($0)" })
			}
		}
	}

	@Test func returnsPriorityToGoalsWhenTheRejectedEventTypeChanges() async throws {
		let env = ContextEnv()
		let context = env.context()
		for _ in 0..<24 {
			env.transport.enqueue { request in
				let bad = request.body?.range(of: Data(#""bad"#.utf8)) != nil
				return HTTPResponse(statusCode: bad ? 413 : 200, body: Data())
			}
		}
		context.track("bad")
		await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		context.setOverride(1, for: "visible")
		_ = context.treatment(for: "visible")
		context.track("bad")
		await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		context.track("ok")
		for round in 0..<2 {
			for i in 0..<2 {
				let name = "bad-\(round)-\(i)"
				context.setOverride(1, for: name)
				_ = context.treatment(for: name)
			}
			await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		}
		#expect(env.log.publishes.flatMap(\.goals).map(\.name) == ["ok"])
		#expect(env.log.publishes.flatMap(\.exposures).map(\.name) == ["visible"])
		#expect(context.pendingEventCount == 6)
	}

	@Test func sendsHeldExposuresAfterTheLastRetryRecovers() async throws {
		let env = ContextEnv()
		let context = env.context()
		context.track("retry")
		env.transport.enqueue(status: 413)
		await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		context.setOverride(1, for: "visible")
		_ = context.treatment(for: "visible")
		context.track("fresh")
		try await context.publish()
		#expect(context.pendingEventCount == 0)
		#expect(env.log.publishes.flatMap(\.goals).map(\.name) == ["retry", "fresh"])
		#expect(env.log.publishes.flatMap(\.exposures).map(\.name) == ["visible"])
	}

	@Test func overlappingPublishesDoNotResetTheWaitingExposuresTurn() async throws {
		let env = ContextEnv()
		let context = env.context()
		context.track("bad")
		env.transport.enqueue(status: 413)
		await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		context.setOverride(1, for: "visible")
		_ = context.treatment(for: "visible")
		for round in 0..<2 {
			context.track("bad")
			env.transport.enqueue { _ in
				context.track("concurrent")
				try await context.publish()
				return HTTPResponse(statusCode: 413, body: Data())
			}
			env.transport.enqueue(status: 200)
			for _ in 0..<(round == 0 ? 1 : 8) {
				env.transport.enqueue { request in
					let bad = request.body?.range(of: Data(#""bad"#.utf8)) != nil
					return HTTPResponse(statusCode: bad ? 413 : 200, body: Data())
				}
			}
			await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		}
		#expect(env.log.publishes.flatMap(\.exposures).map(\.name) == ["visible"])
		#expect(env.log.publishes.flatMap(\.goals).map(\.name) == ["concurrent", "concurrent"])
		#expect(context.pendingEventCount == 3)
	}

	@Test func interruptionDoesNotUseUpTheWaitingGoalsTurn() async throws {
		let env = ContextEnv()
		let context = env.context()
		context.track("bad")
		env.transport.enqueue(status: 413)
		await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		context.setOverride(1, for: "bad-exposure")
		_ = context.treatment(for: "bad-exposure")
		context.track("visible")
		env.transport.enqueue(status: 401)
		await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		for _ in 0..<6 {
			env.transport.enqueue { request in
				let bad = request.body?.range(of: Data(#""bad"#.utf8)) != nil
				return HTTPResponse(statusCode: bad ? 413 : 200, body: Data())
			}
		}
		await #expect(throws: ABsmartlyError.self) { try await context.publish() }
		#expect(env.log.publishes.flatMap(\.goals).map(\.name) == ["visible"])
		#expect(context.pendingEventCount == 2)
	}

	private static func eventNames(_ body: Data) throws -> [String] {
		let object = try JSONSerialization.jsonObject(with: body) as? [String: Any]
		return ["exposures", "goals"].flatMap { key in
			(object?[key] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
		}
	}

	@Test(arguments: [63, 64])
	func prioritizesWaitingEventsAfterBatchOnlyRejections(initial: Int) async throws {
		let env = ContextEnv()
		let context = env.context()
		let replenish = initial == 63 ? 27 : 26
		var tracked: [String] = []
		var delivered: [String] = []
		for round in 0..<6 {
			for i in 0..<(round == 0 ? initial : replenish) {
				let name = "e-\(round)-\(i)"
				context.setOverride(1, for: name)
				_ = context.treatment(for: name)
				tracked.append(name)
			}
			let newGoals = [1, 0, 0, 64, 27, 27][round]
			for i in 0..<newGoals {
				let name = "g-\(round)-\(i)"
				context.track(name)
				tracked.append(name)
			}
			if round == 1 && initial == 64 {
				env.transport.enqueue(status: 401)
				await #expect(throws: ABsmartlyError.self) { try await context.publish() }
			}
			let start = env.publishCount
			for _ in 0..<(round == 1 ? 34 : 33) {
				env.transport.enqueue { request in
					let names = try Self.eventNames(request.body ?? Data())
					return HTTPResponse(statusCode: names.count == 1 ? 200 : 413, body: Data())
				}
			}
			await #expect(throws: ABsmartlyError.self) { try await context.publish() }
			let requests = try env.transport.publishes.dropFirst(start).map { try Self.eventNames($0.body ?? Data()) }
			let accepted = requests.filter { $0.count == 1 }.flatMap { $0 }
			#expect(requests.drop(while: { $0.count == 1 }).count == 33)
			if round == 0 {
				#expect(requests.first == tracked)
				#expect(accepted == Array(tracked.prefix(replenish)))
			} else if round == 1 {
				#expect(accepted.first == "g-0-0")
			} else if round == 4 {
				#expect(accepted.first == "g-3-0")
			} else if round == 5 {
				#expect(accepted.first?.hasPrefix("e-") == true)
			}
			delivered += accepted
			#expect(Set(delivered).count == delivered.count)
			#expect(context.pendingEventCount == tracked.count - delivered.count)
		}
		let beforeDrain = env.publishCount
		try await context.publish()
		let drained = try env.transport.publishes.dropFirst(beforeDrain).flatMap {
			try Self.eventNames($0.body ?? Data())
		}
		#expect((delivered + drained).sorted() == tracked.sorted())
		#expect(context.pendingEventCount == 0)
	}
}
