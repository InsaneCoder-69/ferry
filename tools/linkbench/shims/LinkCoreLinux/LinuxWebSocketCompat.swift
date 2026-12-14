// Linux only: swift-corelibs-foundation's URLSessionWebSocketTask has async send/receive but not Apple's
// completion-handler forms that RelayTransport calls. These run the async calls strictly in call order
// (one serial queue per task), as Apple's do.
#if canImport(FoundationNetworking)
import Foundation
import FoundationNetworking

private let compatLock = NSLock()
private var sendQueues: [ObjectIdentifier: DispatchQueue] = [:]
private var recvQueues: [ObjectIdentifier: DispatchQueue] = [:]
private func serial(_ t: AnyObject, _ table: inout [ObjectIdentifier: DispatchQueue], _ label: String) -> DispatchQueue {
    compatLock.lock(); defer { compatLock.unlock() }
    let k = ObjectIdentifier(t)
    if let q = table[k] { return q }
    let q = DispatchQueue(label: label); table[k] = q; return q
}
private final class Out<T>: @unchecked Sendable { var v: T?; init() {} }

extension URLSessionWebSocketTask {
    func send(_ m: URLSessionWebSocketTask.Message, completionHandler: @escaping (Error?) -> Void) {
        serial(self, &sendQueues, "ws.send").async {
            let sem = DispatchSemaphore(value: 0); let e = Out<Error>()
            Task { do { try await self.send(m) } catch { e.v = error }; sem.signal() }
            sem.wait(); completionHandler(e.v)
        }
    }
    func receive(completionHandler: @escaping (Result<URLSessionWebSocketTask.Message, Error>) -> Void) {
        serial(self, &recvQueues, "ws.recv").async {
            let sem = DispatchSemaphore(value: 0); let r = Out<Result<URLSessionWebSocketTask.Message, Error>>()
            Task { do { r.v = .success(try await self.receive()) } catch { r.v = .failure(error) }; sem.signal() }
            sem.wait(); completionHandler(r.v!)
        }
    }
}
#endif
