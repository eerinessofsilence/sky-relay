import Foundation
import LocalAuthentication
import Security

package protocol KeySource: Sendable {
    func read() throws -> String
}

package struct SpeechKeychain: KeySource {
    package init() {}

    /// Только при явной настройке через терминал.
    package func save(_ key: String) throws {
        guard (20...256).contains(key.utf8.count), key.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw SpeechError.key }
        let target: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: "SkydiveVoice.ElevenLabs",
            kSecAttrAccount: "speech", kSecAttrSynchronizable: false
        ]
        var item = target
        item[kSecValueData] = Data(key.utf8)
        let result = SecItemAdd(item as CFDictionary, nil)
        if result == errSecDuplicateItem {
            let update = [kSecValueData: Data(key.utf8)] as CFDictionary
            guard SecItemUpdate(target as CFDictionary, update) == errSecSuccess else { throw SpeechError.key }
        } else if result != errSecSuccess { throw SpeechError.key }
    }

    package func read() throws -> String {
        let auth = LAContext()
        auth.interactionNotAllowed = true
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "SkydiveVoice.ElevenLabs",
            kSecAttrAccount: "speech",
            kSecUseAuthenticationContext: auth,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let key = String(data: data, encoding: .utf8)
        else { throw SpeechError.key }
        return key
    }
}

package enum StreamEvent: Sendable {
    case response(url: URL, status: Int, type: String, size: Int?, reported: Int?)
    case bytes(Data)
    case end
    case failure(SpeechError)
}

package typealias Receiver = @MainActor @Sendable (StreamEvent) -> Void

@MainActor package protocol Transport {
    /// События поступают после возврата. Бросать ошибку можно только до старта POST.
    func start(_ request: URLRequest, voice: Voice, receive: @escaping Receiver) throws -> () -> Void
}

package final class HTTPS: Transport {
    private let delegate: StreamDelegate
    private let session: URLSession

    package init() {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 60
        delegate = StreamDelegate()
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: .main)
    }

    deinit { session.invalidateAndCancel() }

    package func start(_ request: URLRequest, voice: Voice,
                       receive: @escaping Receiver) throws -> () -> Void {
        try Self.checkDestination(request, voice: voice)
        let task = session.dataTask(with: request)
        delegate.receivers[task.taskIdentifier] = receive
        task.resume()
        return { [delegate] in
            delegate.errors.removeValue(forKey: task.taskIdentifier)
            delegate.receivers.removeValue(forKey: task.taskIdentifier)
            task.cancel()
        }
    }

    static func checkDestination(_ request: URLRequest, voice: Voice) throws {
        guard request.httpMethod == "POST", request.url == (try ElevenLabs.endpoint(voice))
        else { throw SpeechError.address }
    }
}

final class StreamDelegate: NSObject, URLSessionDataDelegate {
    // У каждой задачи отдельный получатель. Отмена одной не затрагивает следующую.
    @MainActor var receivers = [Int: Receiver]()

    @MainActor var errors = [Int: (status: Int, body: Data)]()

    // Все вызовы делегата поступают строго на OperationQueue.main.
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
        MainActor.assumeIsolated { receivers.removeValue(forKey: task.taskIdentifier)?(.failure(.address)) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, let url = http.url else {
            completionHandler(.cancel)
            MainActor.assumeIsolated { receivers.removeValue(forKey: dataTask.taskIdentifier)?(.failure(.format)) }
            return
        }
        if http.statusCode != 200 {
            MainActor.assumeIsolated {
                let id = dataTask.taskIdentifier
                guard receivers[id] != nil, url == dataTask.originalRequest?.url,
                      (400...599).contains(http.statusCode) else {
                    receivers.removeValue(forKey: id)?(.failure(.address))
                    completionHandler(.cancel)
                    return
                }
                errors[id] = (http.statusCode, Data())
                completionHandler(.allow)
            }
            return
        }
        let size = http.expectedContentLength
        let event = StreamEvent.response(
            url: url, status: http.statusCode,
            type: http.value(forHTTPHeaderField: "Content-Type") ?? "",
            size: size < 0 ? nil : Int(size),
            reported: http.value(forHTTPHeaderField: "character-cost").flatMap(Int.init))
        MainActor.assumeIsolated { receivers[dataTask.taskIdentifier]?(event) }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        MainActor.assumeIsolated {
            let id = dataTask.taskIdentifier
            guard var error = errors[id] else { receivers[id]?(.bytes(data)); return }
            guard data.count <= 4096 - error.body.count else {
                errors[id] = nil
                receivers.removeValue(forKey: id)?(.failure(.http(error.status)))
                dataTask.cancel()
                return
            }
            error.body.append(data)
            errors[id] = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let event: StreamEvent = switch (error as? URLError)?.code {
        case .notConnectedToInternet: .failure(.offline)
        case .timedOut: .failure(.timeout)
        default: error == nil ? .end : .failure(.interrupted)
        }
        MainActor.assumeIsolated {
            let id = task.taskIdentifier
            let receive = receivers.removeValue(forKey: id)
            if let rejected = errors.removeValue(forKey: id) {
                let reason = error == nil ? ProviderCode.failure(status: rejected.status, body: rejected.body)
                                          : .http(rejected.status)
                receive?(.failure(reason))
            } else { receive?(event) }
        }
    }
}
