import Foundation

struct DeferredEvents: Sendable {
	var exposures: [Exposure] = []
	var goals: [Goal] = []
	var count: Int { exposures.count + goals.count }

	mutating func append(_ events: DeferredEvents) {
		exposures += events.exposures
		goals += events.goals
	}
}

struct PublishBatches {
	private static let targetBytes = 9 * 1024 * 1024
	private static let maxBytes = 10 * 1024 * 1024
	private var event: PublishEvent
	private let preserveAttributeFloatSyntax: Bool
	private var envelopeBytes: Int?
	private var start = 0
	private var limit: Int
	private let maxEvents: Int
	private var deferred: DeferredEvents
	private var rejected = DeferredEvents()
	private var retrying = false
	private var remoteFailure: ABsmartlyError?
	private var remainingAttempts = 32
	private var consecutiveRejections = 0
	private var failure: ABsmartlyError?

	init(_ event: PublishEvent, deferred: DeferredEvents, preserveAttributeFloatSyntax: Bool) {
		self.event = event
		self.deferred = deferred
		self.preserveAttributeFloatSyntax = preserveAttributeFloatSyntax
		maxEvents = max(1, 9000 / max(1, event.units.count))
		limit = maxEvents
	}

	private var total: Int { event.exposures.count + event.goals.count }

	private func batch(_ range: Range<Int>) -> PublishEvent {
		let split = event.exposures.count
		var batch = event
		batch.exposures = Array(event.exposures[min(split, range.lowerBound)..<min(split, range.upperBound)])
		batch.goals = Array(event.goals[max(0, range.lowerBound - split)..<max(0, range.upperBound - split)])
		return batch
	}

	var pending: (fresh: DeferredEvents, deferred: DeferredEvents) {
		let part = batch(start..<total)
		let remaining = DeferredEvents(exposures: part.exposures, goals: part.goals)
		var later = retrying ? remaining : deferred
		later.append(rejected)
		return (retrying ? DeferredEvents() : remaining, later)
	}

	private func encode(_ batch: PublishEvent) throws -> Data {
		try preserveAttributeFloatSyntax
			? SwitchbackAttributeJSON.encode(batch) : JSONEncoder.absmartly().encode(batch)
	}

	private mutating func nextEnd() throws -> Int {
		if total == 1 { return 1 }
		var bytes = try envelopeBytes ?? encode(batch(0..<0)).count
		envelopeBytes = bytes
		guard bytes < Self.maxBytes else { throw ABsmartlyError.decoding("Publish metadata exceeds 10 MiB") }
		let encoder = JSONEncoder.absmartly()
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

	mutating func next() throws(ABsmartlyError) -> (PublishEvent, Data)? {
		do {
			while start < total || deferred.count > 0 {
				if start == total {
					event.exposures = deferred.exposures
					event.goals = deferred.goals
					deferred = DeferredEvents()
					retrying = true
					start = 0
					limit = maxEvents
				}
				if let error = remoteFailure {
					guard remainingAttempts > 0 else { throw error }
					remainingAttempts -= 1
				}
				let end = try nextEnd()
				let part = batch(start..<end)
				let body = try encode(part)
				if body.count <= (end == start + 1 ? Self.maxBytes : Self.targetBytes) {
					return (part, body)
				}
				try reject(part, error: .decoding("Publish payload exceeds 10 MiB"), remote: false)
			}
			if let failure { throw failure }
			return nil
		} catch let error as ABsmartlyError {
			throw error
		} catch {
			throw .decoding(error.safeDescription)
		}
	}

	mutating func accept(_ batch: PublishEvent) {
		start += batch.exposures.count + batch.goals.count
		if consecutiveRejections > 0 { limit = maxEvents }
		consecutiveRejections = 0
	}

	mutating func reject(_ batch: PublishEvent, error: ABsmartlyError, remote: Bool = true) throws(ABsmartlyError) {
		if remote { remoteFailure = error }
		let count = batch.exposures.count + batch.goals.count
		if count > 1 {
			limit = (count + 1) / 2
			return
		}
		failure = error
		rejected.exposures += batch.exposures
		rejected.goals += batch.goals
		start += 1
		if remote {
			consecutiveRejections += 1
			if consecutiveRejections >= 2 { throw error }
		}
	}
}
