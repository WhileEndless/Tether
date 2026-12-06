import Foundation

/// One fair UI budget for all terminals, rather than a frame budget per terminal. Producers
/// prepare their next bounded piece off the main actor and register it when it is ready.
@MainActor
public final class OutputScheduler {
    public static let shared = OutputScheduler()
    private struct Job {
        let id: UUID
        let visible: () -> Bool
        let step: () -> Bool
    }
    private var jobs: [Job] = []
    private var scheduled = false
    private var draining = false
    /// Prioritize visible tabs 4:1 over hidden tabs whenever both have queued output, so
    /// background tabs never consume half of the main-thread UI budget while still progressing.
    private var visibleStreak = 0

    public func enqueue(id: UUID, visible: @escaping () -> Bool, step: @escaping () -> Bool) {
        guard !jobs.contains(where: { $0.id == id }) else { return }
        jobs.append(Job(id: id, visible: visible, step: step))
        schedule()
    }

    public func cancel(id: UUID) { jobs.removeAll { $0.id == id } }

    private func schedule() {
        // Never schedule while `drain()` is still inside its 4 ms slice: otherwise a job that
        // re-enqueues itself schedules a +1 ms timer that is already overdue when `drain()` yields,
        // leaving 0 ms for AppKit input events. `drain()` calls `schedule()` once after yielding.
        guard !draining, !scheduled, !jobs.isEmpty else { return }
        scheduled = true
        // A small gap also gives AppKit sources a chance to run during sustained output.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.001) { [weak self] in self?.drain() }
    }

    private func drain() {
        scheduled = false
        draining = true
        let start = DispatchTime.now().uptimeNanoseconds
        while !jobs.isEmpty {
            let index: Int
            if visibleStreak < 4, let vis = jobs.firstIndex(where: { $0.visible() }) {
                index = vis
                visibleStreak += 1
            } else {
                index = 0
                visibleStreak = 0
            }
            let job = jobs.remove(at: index)
            if job.step() { jobs.append(job) }
            if DispatchTime.now().uptimeNanoseconds - start >= 4_000_000 { break }
        }
        draining = false
        schedule()
    }
}
