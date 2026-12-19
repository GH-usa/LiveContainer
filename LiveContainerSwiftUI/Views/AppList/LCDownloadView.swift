//
//  LCDownloadView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2025/1/22.
//
//  DownloadHelper is the install flow's observable
//  front-end over the global download engine
//  (2.0.0.30): the engine owns connections, resume,
//  the stall watchdog and background handoff; this
//  helper only mirrors progress for the installing
//  icon and the pending-install queue.
//

import SwiftUI

public final class DownloadHelper: ObservableObject {
    @Published var downloadProgress: Float = 0.0
    @Published var downloadedSize: Int64 = 0
    @Published var totalSize: Int64 = 0
    @Published var isDownloading = false
    @Published var cancelled = false

    private var downloadTask: Task<Void, Error>?

    func download(url: URL, to: URL) async throws {
        await MainActor.run {
            cancelled = false
            downloadProgress = 0.0
            downloadedSize = 0
            totalSize = 0
            isDownloading = true
        }
        defer {
            Task { @MainActor in isDownloading = false }
        }
        let task = Task {
            try await ZCDownloadEngine.shared.download(from: url, to: to) { [weak self] progress in
                self?.downloadProgress = Float(progress.fraction)
                self?.downloadedSize = progress.bytesWritten
                self?.totalSize = max(progress.totalBytes, 0)
            }
        }
        downloadTask = task
        do {
            try await task.value
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if cancelled {
                throw CancellationError()
            }
            throw error
        }
    }

    func cancel() {
        cancelled = true
        downloadTask?.cancel()
        downloadTask = nil
        isDownloading = false
    }
}
