import Observation

/// Keeps AppKit in step with the observable model.
///
/// `read` runs inside Observation's `withObservationTracking` and should only read the model; `apply` then acts on
/// the value outside the tracked scope, so views or menus it builds (which may read the model too) never widen
/// what is tracked. After any property `read` touched changes, both run again on the main actor's next turn, once
/// the mutation has finished, so several changes made in one turn cost a single update.
@MainActor
final class ObservationLoop<Value> {
    private let read: @MainActor () -> Value
    private let apply: @MainActor (Value) -> Void
    private var isCancelled = false

    init(read: @escaping @MainActor () -> Value, apply: @escaping @MainActor (Value) -> Void) {
        self.read = read
        self.apply = apply
        update()
    }

    func cancel() {
        isCancelled = true
    }

    private func update() {
        guard !isCancelled else { return }
        let value = withObservationTracking {
            read()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.update()
            }
        }
        apply(value)
    }
}
