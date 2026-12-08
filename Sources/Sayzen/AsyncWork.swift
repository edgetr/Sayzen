import Foundation

/// Independent work with a bounded number of children. Results keep input order; failure or cancellation
/// cancels the remaining children and waits for their cleanup before returning.
enum AsyncWork {
    static func map<Input: Sendable, Output: Sendable>(
        _ inputs: [Input], limit: Int = 4,
        operation: @escaping @Sendable (Input) async throws -> Output
    ) async throws -> [Output] {
        precondition(limit > 0)
        try Task.checkCancellation()
        return try await withThrowingTaskGroup(of: (Int, Output).self) { group in
            var next = 0
            var results = [Output?](repeating: nil, count: inputs.count)
            func enqueue(_ index: Int) {
                group.addTask {
                    try Task.checkCancellation()
                    return (index, try await operation(inputs[index]))
                }
            }
            while next < min(limit, inputs.count) { enqueue(next); next += 1 }
            while let (index, result) = try await group.next() {
                results[index] = .some(result)
                try Task.checkCancellation()
                if next < inputs.count { enqueue(next); next += 1 }
            }
            return results.map { $0! }
        }
    }
}
