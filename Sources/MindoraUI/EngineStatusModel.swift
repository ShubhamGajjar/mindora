import MindoraCore
import Observation

/// The engine status the menu bar shows.
@Observable
public final class EngineStatusModel {
    public enum Status: Equatable {
        case unknown
        case checking
        case running(EngineSnapshot)
        case failed(String)
    }

    public private(set) var status: Status = .unknown
    private let client: EngineClient
    private var inFlight = false

    public init(client: EngineClient) {
        self.client = client
    }

    /// Asks the helper for its identity and one round trip. launchd starts the
    /// helper if it isn't running.
    /// Only the first check shows "checking"; later ones replace the answer only when it changes,
    /// so the menu isn't redrawn for nothing (D1 review).
    public func refresh() async {
        guard !inFlight else { return }
        inFlight = true
        defer { inFlight = false }
        if status == .unknown { status = .checking }
        let next: Status
        do {
            next = .running(try await client.snapshot())
        } catch {
            next = .failed(String(describing: error))
        }
        if next != status {
            // The engine stopping is a problem you hear about, when sounds are on (B1 review).
            if case .failed = next, case .running = status { Earcons.shared.play(.error) }
            status = next
        }
    }

    /// How long to wait between background checks: a minute on power, five on battery, fifteen
    /// while saving power. Opening the menu checks at once whatever this says (D1 review: each
    /// check wakes the engine helper).
    public static func interval(for tier: MotionTier) -> Duration {
        switch tier {
        // Callers pass `MotionTierModel.powerTier`, which is never `.reduced`; on its own it reads as power.
        case .full, .reduced: .seconds(60)
        case .balanced: .seconds(300)
        case .efficient: .seconds(900)
        }
    }
}
