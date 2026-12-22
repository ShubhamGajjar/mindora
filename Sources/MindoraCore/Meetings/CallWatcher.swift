import Foundation
import Logging

/// Watches for calls (M1.1): looks at who's using the microphone once a second, matches the
/// calendar, logs every call, and announces it with what the rules say to do.
public actor CallWatcher {
    private let microphone: any MicrophoneUsersProvider
    private let calendar: (any CalendarProvider)?
    private let config: ConfigStore
    private let store: Store
    private let events: EventBus
    private let clock: @Sendable () -> Date
    private var detector = CallDetector()
    private var calendarEvents: [CalendarEvent] = []
    private var calendarCheckedAt: Date?
    private var task: Task<Void, Never>?
    private let log = Logger(label: "calls")

    public init(
        microphone: any MicrophoneUsersProvider, calendar: (any CalendarProvider)?, config: ConfigStore, store: Store, events: EventBus,
        clock: @escaping @Sendable () -> Date = Date.init
    ) {
        self.microphone = microphone
        self.calendar = calendar
        self.config = config
        self.store = store
        self.events = events
        self.clock = clock
    }

    public var currentCall: DetectedCall? { detector.call }

    public func start(every interval: Duration = .seconds(1)) {
        guard task == nil else { return }
        task = Task {
            while !Task.isCancelled {
                await self.check()
                try? await Task.sleep(for: interval)
            }
        }
    }

    public func stop() {
        task?.cancel()
        task = nil
    }

    /// One look. Public so tests can step it.
    public func check() async {
        let now = clock()
        let settings = await config.config.meetings.detection
        guard settings.enabled else {
            // Turned off mid-call: end that call, so recording can stop and the log closes it.
            if let call = detector.reset() { await ended(call, at: now) }
            return
        }
        if let calendar, calendarCheckedAt.map({ now.timeIntervalSince($0) >= 60 }) ?? true {
            calendarEvents = await calendar.events(from: now.addingTimeInterval(-3_600), to: now.addingTimeInterval(3_600))
            calendarCheckedAt = now
        }
        // While no input device runs, nobody can be on a call: skip the process list (Q1).
        let users = microphone.anyInputRunning() ? microphone.bundleIDsUsingMicrophone() : []
        for change in detector.update(micUsers: users, events: calendarEvents, now: now) {
            switch change {
            case .started(let call):
                let decision = settings.decide(call)
                let outcome: CallRecord.Outcome = switch decision.action {
                case .record: .notRecorded  // Becomes "recorded" once recording has really started.
                case .ask: .asked
                case .ignore: .ignored
                }
                try? await store.saveCall(CallRecord(call, outcome: outcome))
                log.notice("Call started (\(call.bundleID)); \(decision.reason)", metadata: ["title": "\(call.title)"])
                await events.publish(.callStarted(call, decision.action.rawValue))
            case .ended(let call):
                await ended(call, at: now)
            }
        }
    }

    private func ended(_ call: DetectedCall, at now: Date) async {
        if var record = try? await store.call(id: call.id) {
            record.ended = now
            if record.outcome == .asked { record.outcome = .dismissed }  // Never answered.
            try? await store.saveCall(record)
        }
        log.notice("Call ended (\(call.bundleID))", metadata: ["title": "\(call.title)"])
        await events.publish(.callEnded(call))
    }

    /// Records what you chose for the call, and links its meeting.
    public func answered(_ callID: String, outcome: CallRecord.Outcome, meetingID: String? = nil) async {
        guard var record = try? await store.call(id: callID) else { return }
        record.outcome = outcome
        record.meetingID = meetingID ?? record.meetingID
        try? await store.saveCall(record)
    }
}
