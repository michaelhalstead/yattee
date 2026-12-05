//
//  ShortPlayer.swift
//  Yattee
//
//  Lightweight AVPlayer for one Short in the feed. Tries YouTube's HLS manifest, then the local
//  sidx-HLS the AirPlay path builds, then the muxed 360p MP4.
//

#if os(iOS)
import Foundation
import AVFoundation
import SwiftUI

@MainActor @Observable
final class ShortPlayer {
    enum Path: Int, CustomStringConvertible {
        case hls, sidx, mp4
        var description: String { ["hls", "sidx-hls", "muxed-mp4"][rawValue] }
    }

    let video: Video
    let player = AVPlayer()
    private(set) var isReady = false
    private(set) var isPortrait = true
    private(set) var failed = false
    private(set) var userPaused = false
    private(set) var details: Video?

    private var path: Path?
    private var wantsPlay = false
    private var streams: [Stream] = []
    private var sidxBackend: AirPlayBackend?
    private var observations: [NSKeyValueObservation] = []
    private var endObserver: NSObjectProtocol?
    private var marker: Any?
    private var watchdog: Task<Void, Never>?
    private var setup: Task<Void, Never>?

    init(video: Video) { self.video = video }

    func prepare() {
        guard setup == nil else { return }
        setup = Task {
            do {
                let result = try await OnDeviceAPI.shared.videoWithStreams(id: video.id.videoID)
                details = result.video
                streams = result.streams
                await begin(.hls, at: 0)
            } catch {
                failed = true
                LoggingService.shared.warning("Shorts: \(video.id.videoID) streams failed: \(error.localizedDescription)", category: .player)
            }
        }
    }

    func setActive(_ active: Bool) {
        guard wantsPlay != active else { return }
        wantsPlay = active
        userPaused = false
        if !active { player.seek(to: .zero) }
        applyPlay()
    }

    func togglePause() {
        userPaused.toggle()
        applyPlay()
    }

    func stop() {
        setup?.cancel()
        setup = nil
        teardownItem()
        player.replaceCurrentItem(with: nil)
    }

    // MARK: - Stream paths

    private func begin(_ path: Path, at time: TimeInterval) async {
        teardownItem()
        guard !Task.isCancelled else { return }
        self.path = path
        let url: URL?
        switch path {
        case .hls:
            url = streams.first { $0.format == "hls" }?.url
        case .sidx:
            let adaptive = streams.filter { !$0.isMuxed && $0.format != "hls" }
            if let backend = try? await AirPlayBackend.make(streams: adaptive, preferredAudio: nil, loopback: true) {
                sidxBackend = backend
                url = backend.url
            } else {
                url = nil
            }
        case .mp4:
            url = streams.filter { $0.isMuxed && $0.format.lowercased() == "mp4" }
                .max { ($0.resolution?.height ?? 0) < ($1.resolution?.height ?? 0) }?.url
        }
        guard !Task.isCancelled else { return }
        guard let url else { return fallback(at: time) }
        LoggingService.shared.info("Shorts: \(video.id.videoID) trying \(path)", category: .player)
        attach(url, at: time)
    }

    private func attach(_ url: URL, at time: TimeInterval) {
        let item = AVPlayerItem(url: url)
        observations = [
            item.observe(\.status) { [weak self] item, _ in
                let status = item.status
                Task { @MainActor [weak self] in self?.statusChanged(status, startAt: time) }
            },
            item.observe(\.presentationSize) { [weak self] item, _ in
                let size = item.presentationSize
                Task { @MainActor [weak self] in
                    if size.width > 0 { self?.isPortrait = size.height >= size.width }
                }
            },
            player.observe(\.timeControlStatus) { [weak self] player, _ in
                let status = player.timeControlStatus
                Task { @MainActor [weak self] in self?.timeControlChanged(status) }
            },
        ]
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.itemEnded() }
        }
        let path = path
        marker = player.addBoundaryTimeObserver(forTimes: [NSValue(time: CMTime(seconds: 61, preferredTimescale: 600))], queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                LoggingService.shared.info("Shorts: \(self?.video.id.videoID ?? "") past 61s via \(path.map(String.init(describing:)) ?? "?")", category: .player)
            }
        }
        player.replaceCurrentItem(with: item)
        armWatchdog()
    }

    private func statusChanged(_ status: AVPlayerItem.Status, startAt time: TimeInterval) {
        switch status {
        case .readyToPlay:
            watchdog?.cancel()
            guard !isReady else { return }
            isReady = true
            if time > 0 { player.seek(to: CMTime(seconds: time, preferredTimescale: 600)) }
            LoggingService.shared.info("Shorts: \(video.id.videoID) ready via \(path.map(String.init(describing:)) ?? "?")", category: .player)
            applyPlay()
        case .failed:
            fallback(at: player.currentTime().seconds)
        default:
            break
        }
    }

    private func timeControlChanged(_ status: AVPlayer.TimeControlStatus) {
        if status == .waitingToPlayAtSpecifiedRate, wantsPlay, !userPaused { armWatchdog() }
        if status == .playing { watchdog?.cancel() }
    }

    /// Not ready, or stuck buffering, for 10 s counts as a stall.
    private func armWatchdog() {
        watchdog?.cancel()
        watchdog = Task {
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            LoggingService.shared.warning("Shorts: \(video.id.videoID) stalled on \(path.map(String.init(describing:)) ?? "?")", category: .player)
            fallback(at: max(0, player.currentTime().seconds))
        }
    }

    private func itemEnded() {
        let time = player.currentTime().seconds
        // googlevideo cuts unauthenticated streams short, so ending well before the duration is a failure.
        let duration = video.duration == 0 ? (details?.duration ?? 0) : video.duration
        if duration > time + 3 { return fallback(at: time) }
        player.seek(to: .zero)
        applyPlay()
    }

    private func fallback(at time: TimeInterval) {
        guard let path, let next = Path(rawValue: path.rawValue + 1) else {
            failed = true
            return
        }
        LoggingService.shared.warning("Shorts: \(video.id.videoID) \(path) failed, falling back to \(next)", category: .player)
        setup = Task { await begin(next, at: time) }
    }

    private func applyPlay() {
        if wantsPlay && !userPaused { player.play() } else { player.pause() }
    }

    private func teardownItem() {
        watchdog?.cancel()
        observations = []
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if let marker { player.removeTimeObserver(marker) }
        marker = nil
        isReady = false
        sidxBackend?.stop()
        sidxBackend = nil
    }
}
#endif
