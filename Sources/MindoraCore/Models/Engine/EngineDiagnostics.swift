import Foundation

/// End-to-end check of the link between the app and the engine helper.
/// `Mindora --self-test` runs it (the M0.1 exit test); `mindora doctor` will too (M0.2).
public struct EngineDiagnostics: Sendable {
    public enum Step: String, Sendable, CaseIterable {
        case reachable = "engine reachable"
        case separateProcess = "separate process"
        case roundTrip = "round trip"
        case restart = "restart recovery"
    }

    public struct Check: Sendable, Equatable {
        public var step: Step
        public var passed: Bool
        public var detail: String
    }

    public struct Report: Sendable, Equatable {
        public var checks: [Check]

        public var passed: Bool {
            !checks.isEmpty && checks.allSatisfy(\.passed)
        }

        /// One line per check, for terminals and logs.
        public var text: String {
            var lines = ["Mindora engine self-test"]
            for check in checks {
                let name = check.step.rawValue.padding(toLength: 18, withPad: " ", startingAt: 0)
                lines.append("  \(check.passed ? "✓" : "✗") \(name)\(check.detail)")
            }
            lines.append("\(passed ? "PASS" : "FAIL") \(checks.filter(\.passed).count)/\(checks.count)")
            return lines.joined(separator: "\n")
        }
    }

    public var client: EngineClient
    public var pingCount: Int
    /// The engine should run in another process: true for the XPC helper, false in-process.
    public var expectSeparateProcess: Bool
    /// Also stop the engine and check that the next call brings it back. Needs a debug build.
    public var checkRestart: Bool
    /// How long to wait for a stopped engine to come back.
    public var restartTimeout: Duration

    public init(
        client: EngineClient,
        pingCount: Int = 20,
        expectSeparateProcess: Bool = true,
        checkRestart: Bool = false,
        restartTimeout: Duration = .seconds(5)
    ) {
        self.client = client
        self.pingCount = pingCount
        self.expectSeparateProcess = expectSeparateProcess
        self.checkRestart = checkRestart
        self.restartTimeout = restartTimeout
    }

    public func run() async -> Report {
        let first: EngineInfo
        do {
            first = try await client.info()
        } catch {
            return Report(checks: [Check(step: .reachable, passed: false, detail: String(describing: error))])
        }
        var checks = [
            Check(
                step: .reachable,
                passed: true,
                detail: "engine \(first.engineVersion) · protocol \(first.protocolVersion) · pid \(first.pid)"
            ),
        ]
        if expectSeparateProcess {
            let appPID = ProcessInfo.processInfo.processIdentifier
            checks.append(Check(
                step: .separateProcess,
                passed: first.pid != appPID,
                detail: "app pid \(appPID), engine pid \(first.pid)"
            ))
        }
        checks.append(await roundTrips())
        if checkRestart {
            checks.append(await restart(from: first))
        }
        return Report(checks: checks)
    }

    private func roundTrips() async -> Check {
        guard pingCount > 0 else {
            return Check(step: .roundTrip, passed: true, detail: "skipped")
        }
        var times: [Duration] = []
        do {
            for _ in 0..<pingCount {
                times.append(try await client.ping().roundTrip)
            }
        } catch {
            return Check(step: .roundTrip, passed: false, detail: "\(times.count)/\(pingCount) pings, then: \(error)")
        }
        times.sort()
        let median = times[times.count / 2].millisecondsText
        let worst = times[times.count - 1].millisecondsText
        return Check(
            step: .roundTrip,
            passed: true,
            detail: "\(pingCount)/\(pingCount) pings · median \(median) · max \(worst)"
        )
    }

    private func restart(from first: EngineInfo) async -> Check {
        do {
            try await client.terminate()
        } catch {
            return Check(step: .restart, passed: false, detail: "terminate failed: \(error)")
        }
        // The helper takes a moment to exit, and until then it still answers as itself.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: restartTimeout)
        var lastError: (any Error)?
        while clock.now < deadline {
            do {
                let info = try await client.info()
                if info.instanceID != first.instanceID {
                    return Check(
                        step: .restart,
                        passed: true,
                        detail: "engine relaunched · pid \(first.pid) → \(info.pid)"
                    )
                }
            } catch {
                lastError = error
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let reason = lastError.map { "engine didn't come back: \($0)" } ?? "engine still running after terminate"
        return Check(step: .restart, passed: false, detail: reason)
    }
}
