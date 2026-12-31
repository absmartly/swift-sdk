import Foundation

enum DeferredEvent: Sendable {
	case exposure(Exposure)
	case goal(Goal)
}

struct PublishBatches {
	private static let targetBytes = 9 * 1024 * 1024
	private static let maxBytes = 10 * 1024 * 1024
	private var event: PublishEvent
	private let encode: (PublishEvent) throws -> Data
	private var envelopeBytes: Int?
	private var start = 0
	private var limit: Int
	private let maxEvents: Int
	private var deferred: ArraySlice<DeferredEvent>
	private var rejected: [DeferredEvent] = []
	private var retrying = false
	private var leading: PublishEvent?
	private var heldExposures: [Exposure] = []
	private var remoteFailure: ABsmartlyError?
	private var remainingAttempts = 32
	private var consecutiveRejections = 0
	private var failure: ABsmartlyError?

	init(
		_ event: PublishEvent, deferred: [DeferredEvent], goalsFirst: Bool?,
		encode: @escaping (PublishEvent) throws -> Data
	) {
		self.event = event
		self.deferred = deferred[...]
		self.encode = encode
		maxEvents = max(1, 9000 / max(1, event.units.count))
		limit = maxEvents
		if total > 0, let first = deferred.first {
			var item = batch(0..<0)
			switch first {
			case .exposure(let exposure): item.exposures = [exposure]
			case .goal(let goal): item.goals = [goal]
			}
			leading = item
		}
		if (goalsFirst ?? !deferred.isEmpty) && !event.goals.isEmpty {
			heldExposures = event.exposures
			self.event.exposures = []
		}
	}

	private var total: Int { event.exposures.count + event.goals.count }

	private func batch(_ range: Range<Int>) -> PublishEvent {
		let split = event.exposures.count
		var batch = event
		batch.exposures = Array(event.exposures[min(split, range.lowerBound)..<min(split, range.upperBound)])
		batch.goals = Array(event.goals[max(0, range.lowerBound - split)..<max(0, range.upperBound - split)])
		return batch
	}

	var pending: (exposures: [Exposure], goals: [Goal], deferred: [DeferredEvent]) {
		let part = batch(start..<total)
		var later: [DeferredEvent] = []
		if retrying {
			later += part.exposures.map(DeferredEvent.exposure)
			later += part.goals.map(DeferredEvent.goal)
		}
		later += deferred
		later += rejected
		return (retrying ? [] : heldExposures + part.exposures, retrying ? [] : part.goals, later)
	}

	private mutating func loadNextGroup() {
		start = 0
		limit = maxEvents
		if !heldExposures.isEmpty {
			event.exposures = heldExposures
			heldExposures = []
			event.goals = []
			return
		}
		event.exposures = []
		event.goals = []
		retrying = true
		while let item = deferred.first {
			switch item {
			case .exposure(let exposure):
				if !event.goals.isEmpty { return }
				event.exposures.append(exposure)
			case .goal(let goal):
				event.goals.append(goal)
			}
			deferred.removeFirst()
		}
	}

	private mutating func nextPart() throws -> (part: PublishEvent, oversized: Bool) {
		if let leading = leading { return (leading, false) }
		if total == 1 && envelopeBytes == nil && deferred.isEmpty && heldExposures.isEmpty {
			return (batch(0..<1), false)
		}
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
			if bytes > Self.targetBytes {
				if end > start { break }
				return (batch(start..<(start + 1)), bytes > Self.maxBytes)
			}
			end += 1
		}
		return (batch(start..<end), false)
	}

	mutating func next() throws(ABsmartlyError) -> (PublishEvent, Data)? {
		do {
			while start < total || !heldExposures.isEmpty || !deferred.isEmpty {
				if start == total { loadNextGroup() }
				if let error = remoteFailure {
					guard remainingAttempts > 0 else { throw error }
					remainingAttempts -= 1
				}
				let (part, oversized) = try nextPart()
				if !oversized {
					let body = try encode(part)
					let single = part.exposures.count + part.goals.count == 1
					if body.count <= (single ? Self.maxBytes : Self.targetBytes) {
						return (part, body)
					}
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

	private mutating func advance(_ count: Int) {
		if leading != nil {
			leading = nil
			deferred.removeFirst()
		} else {
			start += count
		}
	}

	mutating func accept(_ batch: PublishEvent) {
		advance(batch.exposures.count + batch.goals.count)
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
		if let exposure = batch.exposures.first { rejected.append(.exposure(exposure)) }
		if let goal = batch.goals.first { rejected.append(.goal(goal)) }
		advance(1)
		if remote {
			consecutiveRejections += 1
			if consecutiveRejections >= 2 { throw error }
		}
	}
}
