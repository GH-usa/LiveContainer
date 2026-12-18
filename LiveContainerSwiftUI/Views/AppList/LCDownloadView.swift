//
//  LCDownloadView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2025/1/22.
//

import SwiftUI

public final class DownloadHelper : ObservableObject {
    @Published var downloadProgress : Float = 0.0
    @Published var downloadedSize : Int64 = 0
    @Published var totalSize : Int64 = 0
    @Published var isDownloading = false
    @Published var cancelled = false
    private var downloadTask: URLSessionDownloadTask?
    private var continuation: UnsafeContinuation<(), Never>?
    /// The session of the download under way. A session keeps its delegate,
    /// and with it this helper, until it is invalidated.
    private var session: URLSession?
    private var sessionIdentifier: String?

    /// Background-session completion handlers the system handed
    /// the app delegate while a download of ours is live in this
    /// process (2.0.0.10): the delegate runs them once the
    /// session's events finish, as the system expects.
    private static var backgroundCompletions: [String: () -> Void] = [:]
    private static var liveSessionIdentifiers: Set<String> = []

    static func registerBackgroundCompletion(sessionID: String, handler: @escaping () -> Void) -> Bool {
        guard liveSessionIdentifiers.contains(sessionID) else { return false }
        backgroundCompletions[sessionID] = handler
        return true
    }

    static func finishBackgroundEvents(sessionID: String) {
        backgroundCompletions.removeValue(forKey: sessionID)?()
    }

    func download(url: URL, to: URL) async throws {
        var ansError: Error? = nil

        await MainActor.run {
            cancelled = false
            
            downloadProgress = 0.0
            downloadedSize = 0
            totalSize = 0
            
            isDownloading = true
        }
        
        await withUnsafeContinuation { c in
            continuation = c
            
            let identifier = "com.livecontainer.download.\(UUID().uuidString)"
            sessionIdentifier = identifier
            Self.liveSessionIdentifiers.insert(identifier)
            let bgConfig = URLSessionConfiguration.background(withIdentifier: identifier)
            let session = URLSession(configuration: bgConfig, delegate: DownloadDelegate(progressCallback: { progress, downloaded, total in
                Task{ await MainActor.run {
                    self.downloadProgress = progress
                    self.downloadedSize = downloaded
                    self.totalSize = total
                }}
            }, completeCallback: {endedSession, tempFileURL, error in
                // Cancel already ended this download, or it already ended.
                guard endedSession === self.session else {
                    return
                }
                Task{ await MainActor.run {
                    self.isDownloading = false
                }}
                if let error {
                    print(error)
                    ansError = error
                }
                if let tempFileURL {
                    do {
                        let fm = FileManager.default
                        print(to)
                        try fm.moveItem(at: tempFileURL, to: to)
                    } catch {
                        ansError = error
                    }
                }
                if let sessionIdentifier = self.sessionIdentifier {
                    Self.liveSessionIdentifiers.remove(sessionIdentifier)
                }
                self.session = nil
                self.continuation = nil
                c.resume()

            }), delegateQueue: .main)

            self.session = session
            downloadTask = session.downloadTask(with: url)
            downloadTask?.resume()
            // Lets the task finish and deliver its delegate calls, then
            // releases the delegate.
            session.finishTasksAndInvalidate()
        }
        if let ansError {
            throw ansError
        }
    }
    
    func cancel() {
        if let continuation {
            continuation.resume()
        }
        cancelled = true
        continuation = nil
        downloadTask?.cancel()
        session?.invalidateAndCancel()
        if let sessionIdentifier {
            Self.liveSessionIdentifiers.remove(sessionIdentifier)
        }
        session = nil
        isDownloading = false
    }
}

class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
    let progressCallback: (Float, Int64, Int64) -> Void
    let completeCallback: (URLSession, URL?, Error?) -> Void

    init(progressCallback: @escaping (Float, Int64, Int64) -> Void,
         completeCallback: @escaping (URLSession, URL?, Error?) -> Void) {
        self.progressCallback = progressCallback
        self.completeCallback = completeCallback
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let progress = Float(totalBytesWritten) / Float(totalBytesExpectedToWrite)
        progressCallback(progress, totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let httpResponse = downloadTask.response as? HTTPURLResponse {
            let statusCode = httpResponse.statusCode

            // Check if the status code is in the 2xx range
            if (200...299).contains(statusCode) {
                completeCallback(session, location, nil)
            } else {
                completeCallback(session, location, NSError(domain: "", code: statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP Error: \(statusCode)"]))
            }
        } else {
            completeCallback(session, location, NSError(domain: "", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"]))
        }
        

    }
    
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        if let identifier = session.configuration.identifier {
            DownloadHelper.finishBackgroundEvents(sessionID: identifier)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            completeCallback(session, nil, error)
        } else {

        }
    }
}
