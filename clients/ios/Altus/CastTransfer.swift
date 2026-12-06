import BackgroundTasks
import os
import UIKit

/// Keeps the phone available for the receiver's requests for one pass through a queue.
@MainActor
final class CastTransfer {
    private static let identifier = (Bundle.main.bundleIdentifier ?? "app.altus.cloud.fellowgeek") + ".cast.queue"
    private static weak var current: CastTransfer?
    private static let submissions = DispatchQueue(label: "Altus.CastTransfer")
    private static let log = os.Logger(subsystem: Bundle.main.bundleIdentifier ?? "Altus", category: "CastTransfer")
    private var task: BGTask?
    private var submission: UUID?
    private var delivered: [Int: IndexSet] = [:]
    private(set) var completed: Int64 = 0
    let total: Int64
    private let speaker: String
    var expired: (() -> Void)?

    init(total: Int64, speaker: String) {
        self.total = total
        self.speaker = speaker
    }

    static func register() {
        guard #available(iOS 26, *) else { return }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask, let current else {
                    task.setTaskCompleted(success: false)
                    return
                }
                current.task = task
                log.info("Background Cast transfer started.")
                task.progress.totalUnitCount = current.total
                task.progress.completedUnitCount = current.completed
                task.expirationHandler = { [weak current, weak task] in
                    Task { @MainActor in
                        guard let current, let task, current.task === task else { return }
                        current.end()
                        current.expired?()
                    }
                }
            }
        }
    }

    func begin() {
        guard #available(iOS 26, *), Self.current !== self, completed < total,
              UIApplication.shared.applicationState != .background else { return }
        Self.current?.end()
        Self.current = self
        let attempt = UUID()
        submission = attempt
        let identifier = Self.identifier
        let subtitle = "Sending audio to " + speaker
        // If the system declines background time, the receiver can still stream in the foreground.
        let rejected: @Sendable (Error) -> Void = { [weak self] error in
            Task { @MainActor in
                guard let self, Self.current === self, self.submission == attempt else { return }
                Self.log.notice("Background transfer unavailable: \(String(describing: error))")
                Self.current = nil
                self.submission = nil
            }
        }
        Self.submissions.async {
            let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: "Casting music", subtitle: subtitle)
            request.strategy = .fail
            if #available(iOS 27, *) {
                BGTaskScheduler.shared.submitTaskRequest(request) { error in
                    if let error { rejected(error) }
                }
            } else {
                do { try BGTaskScheduler.shared.submit(request) }
                catch { rejected(error) }
            }
        }
    }

    func sent(_ bytes: Range<Int>, for id: Int) {
        guard #available(iOS 26, *), completed < total else { return }
        let previous = delivered[id]?.count ?? 0
        delivered[id, default: IndexSet()].insert(integersIn: bytes)
        completed += Int64((delivered[id]?.count ?? previous) - previous)
        (task as? BGContinuedProcessingTask)?.progress.completedUnitCount = completed
        if completed == total { end(success: true) }
    }

    func end(success: Bool = false) {
        guard Self.current === self else { return }
        Self.current = nil
        submission = nil
        let identifier = Self.identifier
        Self.submissions.async { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) }
        task?.expirationHandler = nil
        task?.setTaskCompleted(success: success)
        task = nil
    }
}
