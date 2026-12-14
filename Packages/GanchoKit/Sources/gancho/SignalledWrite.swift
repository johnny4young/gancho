import GanchoKit

/// Runs a write to the shared store and, only if it succeeds, tells the app.
func signalledWrite<Value>(
    signal: () -> Void = { StoreChangeSignal.post() },
    _ write: () async throws -> Value
) async throws -> Value {
    let value = try await write()
    signal()
    return value
}
