import Foundation

public enum ProviderHTTP {
    /// The request timeout only covers a stall between packets; the resource timeout bounds a
    /// whole call, so a response that trickles in cannot hold a refresh open.
    public static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }()
}
