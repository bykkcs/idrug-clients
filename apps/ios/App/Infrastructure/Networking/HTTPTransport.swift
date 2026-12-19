import Foundation
import os

private final class BoundedTransferDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class TransferState {
        var buffer = Data()
        var response: URLResponse?
        var continuation: CheckedContinuation<(Data, URLResponse), Error>?
        let output: TransferOutput
        init(output: TransferOutput) { self.output = output }
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: [Int: TransferState]())

    func register(taskID: Int, output: TransferOutput) {
        state.withLock { s in
            s[taskID] = TransferState(output: output)
        }
    }

    func attach(taskID: Int, continuation: CheckedContinuation<(Data, URLResponse), Error>) -> Bool {
        state.withLock { s in
            // Cancellation can remove the suspended URLSessionTask before attachment.
            guard let entry = s[taskID] else { return false }
            entry.continuation = continuation
            return true
        }
    }

    func cancel(taskID: Int) {
        finish(taskID: taskID, result: .failure(CancellationError()))
    }

    private func finish(taskID: Int, result: Result<(Data, URLResponse), Error>) {
        let cont: CheckedContinuation<(Data, URLResponse), Error>? = state.withLock { s in
            guard let entry = s.removeValue(forKey: taskID) else { return nil }
            entry.buffer = Data()
            entry.response = nil
            let c = entry.continuation
            entry.continuation = nil
            return c
        }
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let taskID = task.taskIdentifier
        guard state.withLock({ $0[taskID]?.output.allowsRedirects == true }),
              let original = task.originalRequest?.url,
              let next = request.url,
              !original.path.hasPrefix("/api/v1/support/"),
              next.scheme == "https", next.user == nil, next.password == nil,
              original.host == next.host,
              original.port == next.port
        else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let taskID = dataTask.taskIdentifier
        let allowed = state.withLock { s -> Bool in
            guard let entry = s[taskID] else { return false }
            if response.expectedContentLength > Int64(entry.output.limit) {
                return false
            }
            entry.response = response
            if entry.output.file == nil && response.expectedContentLength > 0 {
                entry.buffer.reserveCapacity(Int(response.expectedContentLength))
            }
            return true
        }
        if allowed {
            completionHandler(.allow)
        } else {
            completionHandler(.cancel)
            finish(taskID: taskID, result: .failure(SubscriptionError.tooLarge))
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let taskID = dataTask.taskIdentifier
        do {
            let file = try state.withLock { s -> GeoTransfer? in
                guard let entry = s[taskID] else { return nil }
                if let file = entry.output.file { return file }
                guard data.count <= entry.output.limit - entry.buffer.count else { throw SubscriptionError.tooLarge }
                entry.buffer.append(data)
                return nil
            }
            // Avoid holding the shared transfer lock during disk I/O.
            try file?.append(data)
        } catch {
            if case GeoTransfer.Failure.tooLarge = error {
                finish(taskID: taskID, result: .failure(SubscriptionError.tooLarge))
            } else {
                finish(taskID: taskID, result: .failure(error))
            }
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let taskID = task.taskIdentifier
        if let error {
            finish(taskID: taskID, result: .failure(error))
            return
        }
        let outcome: (CheckedContinuation<(Data, URLResponse), Error>?, Result<(Data, URLResponse), Error>) = state.withLock { s in
            guard let entry = s.removeValue(forKey: taskID) else {
                return (nil, .failure(ApiError.invalidResponse))
            }
            let c = entry.continuation
            entry.continuation = nil
            guard let resp = entry.response else {
                entry.buffer = Data()
                return (c, .failure(ApiError.invalidResponse))
            }
            let data = entry.buffer
            entry.buffer = Data()
            entry.response = nil
            return (c, .success((data, resp)))
        }
        outcome.0?.resume(with: outcome.1)
    }
}

extension ApiClient {
    private nonisolated static func makeSessionPool(cookies: Bool) -> (session: URLSession, delegate: BoundedTransferDelegate) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 45
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = cookies
        config.httpMaximumConnectionsPerHost = 4
        let delegate = BoundedTransferDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        return (session, delegate)
    }

    private nonisolated static let noCookiePool = makeSessionPool(cookies: false)
    private nonisolated static let cookiePool = makeSessionPool(cookies: true)

    nonisolated static func bounded(_ req: URLRequest, limit: Int, cookies: Bool) async throws -> (Data, URLResponse) {
        try await bounded(req, cookies: cookies, output: .memory(limit: limit))
    }

    nonisolated static func bounded(_ req: URLRequest, cookies: Bool,
                                             output: TransferOutput) async throws -> (Data, URLResponse) {
        var request = req
        if request.timeoutInterval <= 0 {
            request.timeoutInterval = 20
        }
        let pool = cookies ? cookiePool : noCookiePool
        let task = pool.session.dataTask(with: request)
        let taskID = task.taskIdentifier
        pool.delegate.register(taskID: taskID, output: output)

        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
            } catch {
                pool.delegate.cancel(taskID: taskID)
                task.cancel()
                throw error
            }
            return try await withCheckedThrowingContinuation { continuation in
                if pool.delegate.attach(taskID: taskID, continuation: continuation) {
                    task.resume()
                } else {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            pool.delegate.cancel(taskID: taskID)
            task.cancel()
        }
    }
}
