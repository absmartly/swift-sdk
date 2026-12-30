import Foundation
import PromiseKit

final class PublishBatches {
	private static let targetBytes = 9 * 1024 * 1024
	private static let maxBytes = 10 * 1024 * 1024
	private let event: PublishEvent
	private var envelopeBytes: Int?
	private var start = 0
	private var limit: Int
	private let maxEvents: Int
	private var rejectedExposures: [Exposure] = []
	private var rejectedGoals: [GoalAchievement] = []
	private var consecutiveRejections = 0
	private var failure: Error?

	init(_ event: PublishEvent) {
		self.event = event
		maxEvents = max(1, 9000 / max(1, event.units.count))
		limit = maxEvents
	}

	private var total: Int { event.exposures.count + event.goals.count }

	private func batch(_ range: Range<Int>) -> PublishEvent {
		let split = event.exposures.count
		let batch = PublishEvent(event.hashed, event.units, event.publishedAt, [], [], event.attributes)
		batch.exposures = Array(event.exposures[min(split, range.lowerBound)..<min(split, range.upperBound)])
		batch.goals = Array(event.goals[max(0, range.lowerBound - split)..<max(0, range.upperBound - split)])
		return batch
	}

	var pending: PublishEvent {
		let remaining = batch(start..<total)
		remaining.exposures.insert(contentsOf: rejectedExposures, at: 0)
		remaining.goals.insert(contentsOf: rejectedGoals, at: 0)
		return remaining
	}

	private func nextEnd() throws -> Int {
		if total == 1 { return 1 }
		var bytes = try envelopeBytes ?? JSONEncoder().encode(batch(0..<0)).count
		envelopeBytes = bytes
		guard bytes < Self.maxBytes else { throw ABSmartlyError("Publish metadata exceeds 10 MiB") }
		let encoder = JSONEncoder()
		var end = start
		while end < total && end - start < limit {
			if end < event.exposures.count {
				bytes += end == start ? #","exposures":[]"#.utf8.count : 1
				bytes += try encoder.encode(event.exposures[end]).count
			} else {
				bytes += end == start || end == event.exposures.count ? #","goals":[]"#.utf8.count : 1
				bytes += try encoder.encode(event.goals[end - event.exposures.count]).count
			}
			if bytes > Self.targetBytes && end > start { break }
			end += 1
		}
		return end
	}

	private func next() throws -> (PublishEvent, Data)? {
		while start < total {
			let end = try nextEnd()
			let part = batch(start..<end)
			let body = try JSONEncoder().encode(part)
			if body.count <= (end == start + 1 ? Self.maxBytes : Self.targetBytes) {
				return (part, body)
			}
			try reject(part, error: ABSmartlyError("Publish payload exceeds 10 MiB"), remote: false)
		}
		if let failure = failure { throw failure }
		return nil
	}

	func publish(using client: DefaultClient, accepted: @escaping (PublishEvent) -> Void) -> Promise<Void> {
		return Promise<Void> { seal in
			func advance() {
				do {
					guard let (part, body) = try self.next() else {
						seal.fulfill(())
						return
					}
					client.publish(body: body).done(on: DispatchQueue.global()) {
						self.accept(part)
						accepted(part)
						advance()
					}.catch(on: DispatchQueue.global(), policy: .allErrors) { error in
						guard (error as? ABSmartlyHTTPError)?.statusCode == 413 else {
							seal.reject(error)
							return
						}
						do {
							try self.reject(part, error: error)
							advance()
						} catch {
							seal.reject(error)
						}
					}
				} catch {
					seal.reject(error)
				}
			}
			advance()
		}
	}

	private func accept(_ batch: PublishEvent) {
		start += batch.exposures.count + batch.goals.count
		if consecutiveRejections > 0 { limit = maxEvents }
		consecutiveRejections = 0
	}

	private func reject(_ batch: PublishEvent, error: Error, remote: Bool = true) throws {
		let count = batch.exposures.count + batch.goals.count
		if count > 1 {
			limit = (count + 1) / 2
			return
		}
		failure = error
		rejectedExposures += batch.exposures
		rejectedGoals += batch.goals
		start += 1
		if remote {
			consecutiveRejections += 1
			if consecutiveRejections >= 2 { throw error }
		}
	}
}
