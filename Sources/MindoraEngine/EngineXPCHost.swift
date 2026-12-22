import Dispatch
import Foundation
import MindoraCore
import XPC

/// The helper process's main loop: accepts sessions from Mindora.app and
/// answers engine requests. `Apps/macOS/EngineService/main.swift` calls `run()`.
public enum EngineXPCHost {
    public static func run() -> Never {
        let router = EngineRouter(policy: .current, onTerminate: {
            // Give the `.terminating` reply time to leave before the process goes.
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) {
                exit(0)
            }
        })
        // An XPC service listens under its own bundle identifier.
        let serviceName = Bundle.main.bundleIdentifier ?? "MindoraEngineService"
        let listener: XPCListener
        do {
            listener = try XPCListener(service: serviceName) { request in
                request.accept { (message: XPCReceivedMessage) -> (any Encodable)? in
                    answer(message, using: router)
                    return nil  // `answer` replies from a Task, so slow work never blocks XPC's queue.
                }
            }
        } catch {
            fatalError("MindoraEngine can't listen as \(serviceName): \(error)")
        }
        withExtendedLifetime(listener) {
            dispatchMain()
        }
    }

    private static func answer(_ message: XPCReceivedMessage, using router: EngineRouter) {
        let reply = ReplyHandle(message)
        let request: EngineRequest
        do {
            request = try message.decode(as: EngineRequest.self)
        } catch {
            reply.send(.failure(EngineFailure(.badRequest, "undecodable request: \(error)")))
            return
        }
        Task {
            reply.send(await router.handle(request))
        }
    }
}

/// Carries an XPC message to the task that answers it. `XPCReceivedMessage`
/// isn't marked Sendable, but replying from another thread is how XPC's
/// deferred replies are meant to work.
private struct ReplyHandle: @unchecked Sendable {
    private let message: XPCReceivedMessage

    init(_ message: XPCReceivedMessage) {
        self.message = message
    }

    func send(_ reply: EngineReply) {
        message.reply(reply)
    }
}
