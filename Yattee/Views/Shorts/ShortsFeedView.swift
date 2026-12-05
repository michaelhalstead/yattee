//
//  ShortsFeedView.swift
//  Yattee
//
//  Full-screen vertical feed of popular Shorts for the On device source.
//

#if os(iOS)
import Foundation
import AVFoundation
import SwiftUI

// ponytail: feed playback deliberately skips watch history and SponsorBlock; it is a TikTok-style
// scroller, not the main player. Add them if Shorts should count as watched.

// MARK: - Model

@MainActor @Observable
private final class ShortsFeedModel {
    struct Category: Identifiable, Hashable {
        let key: String
        let query: String?
        var id: String { key }
        var title: String { NSLocalizedString("shorts.category.\(key)", comment: "") }
    }

    // Queries must stay topical; bare "shorts" returns poor results.
    static let categories = [
        Category(key: "trending", query: nil),
        Category(key: "funny", query: "funny"),
        Category(key: "music", query: "music"),
        Category(key: "dance", query: "dance"),
        Category(key: "animals", query: "cute animals"),
        Category(key: "food", query: "food"),
        Category(key: "sports", query: "sports"),
        Category(key: "gaming", query: "gaming"),
        Category(key: "satisfying", query: "satisfying"),
        Category(key: "lifeHacks", query: "life hacks"),
        Category(key: "comedySkits", query: "comedy skit")
    ]

    var category = categories[0]
    private(set) var videos: [Video] = []
    private(set) var players: [String: ShortPlayer] = [:]
    private(set) var errorMessage: String?
    private(set) var isLoading = false
    private var continuation: String?
    private var isLoadingMore = false
    private var current: String?
    private var visible = false

    func load() async {
        stopAll()
        isLoading = true
        errorMessage = nil
        videos = []
        continuation = nil
        let category = category
        do {
            let page = try await fetch(category, continuation: nil)
            guard !Task.isCancelled, category == self.category else { return }
            videos = page.videos
            continuation = page.continuation
            focus(videos.first?.id.videoID)
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func fetch(_ category: Category, continuation: String?) async throws -> ChannelVideosPage {
        guard let query = category.query else { return try await OnDeviceAPI.shared.shortsFeed(continuation: continuation) }
        return try await OnDeviceAPI.shared.popularShorts(query: query, continuation: continuation)
    }

    private func loadMore() async {
        guard let token = continuation, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let category = category
        guard let page = try? await fetch(category, continuation: token),
              category == self.category else { return }
        let seen = Set(videos.map(\.id.videoID))
        videos += page.videos.filter { !seen.contains($0.id.videoID) }
        continuation = page.continuation
        focus(current)
    }

    /// Keeps players only for the current Short and its neighbours; only the current one plays.
    func focus(_ id: String?) {
        current = id
        guard let id, let index = videos.firstIndex(where: { $0.id.videoID == id }) else { return }
        let window = videos[max(0, index - 1)...min(videos.count - 1, index + 1)]
        let keep = Set(window.map(\.id.videoID))
        for (key, player) in players where !keep.contains(key) {
            player.stop()
            players[key] = nil
        }
        for video in window where players[video.id.videoID] == nil {
            let player = ShortPlayer(video: video)
            players[video.id.videoID] = player
            player.prepare()
        }
        applyActive()
        if index >= videos.count - 5 { Task { await loadMore() } }
    }

    func setVisible(_ visible: Bool) {
        self.visible = visible
        applyActive()
    }

    private func applyActive() {
        for (key, player) in players { player.setActive(visible && key == current) }
    }

    private func stopAll() {
        players.values.forEach { $0.stop() }
        players = [:]
    }
}

// MARK: - View

struct ShortsFeedView: View {
    @Environment(\.appEnvironment) private var appEnvironment
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = ShortsFeedModel()
    @State private var position: String?

    var body: some View {
        GeometryReader { geo in
            // The feed stays inside the safe area so the status bar and tab bar never cover the video.
            ZStack(alignment: .topLeading) {
                Color.black.ignoresSafeArea()
                // A ScrollView extends under the floating tab bar on its own, so pin it to an
                // explicit frame between the insets and clip what would draw beneath the bar.
                feed(insets: EdgeInsets())
                    .frame(height: geo.size.height)
                    .clipped()
                    .padding(.top, geo.safeAreaInsets.top)
                    .ignoresSafeArea()
                topicMenu.padding(.top, 8).padding(.leading, 12)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .task(id: model.category) {
            await model.load()
            position = model.videos.first?.id.videoID
        }
        .onChange(of: position) { _, id in model.focus(id) }
        .onChange(of: scenePhase) { _, phase in model.setVisible(phase == .active) }
        .onAppear {
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            try? AVAudioSession.sharedInstance().setActive(true)
            if let service = appEnvironment?.playerService, service.state.playbackState == .playing {
                service.pause()
            }
            model.setVisible(true)
        }
        .onDisappear { model.setVisible(false) }
    }

    private func feed(insets: EdgeInsets) -> some View {
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(model.videos, id: \.id.videoID) { video in
                    ShortPage(video: video, player: model.players[video.id.videoID], insets: insets)
                        .containerRelativeFrame([.horizontal, .vertical])
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $position)
        .scrollIndicators(.hidden)
        .overlay {
            if model.isLoading && model.videos.isEmpty {
                ProgressView().tint(.white)
            } else if let message = model.errorMessage, model.videos.isEmpty {
                VStack(spacing: 12) {
                    Text(message).foregroundStyle(.white).multilineTextAlignment(.center)
                    Button(String(localized: "common.retry")) { Task { await model.load() } }
                        .buttonStyle(.bordered).tint(.white)
                }
                .padding()
            }
        }
    }

    private var topicMenu: some View {
        Menu {
            Picker(String(localized: "shorts.title"), selection: $model.category) {
                ForEach(ShortsFeedModel.categories) { Text($0.title).tag($0) }
            }
        } label: {
            Label(model.category.title, systemImage: "chevron.down")
                .labelStyle(TrailingIconLabelStyle())
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.45), in: Capsule())
                .foregroundStyle(.white)
        }
    }
}

private struct TrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.title; configuration.icon.imageScale(.small) }
    }
}

// MARK: - Page

private struct ShortPage: View {
    let video: Video
    let player: ShortPlayer?
    let insets: EdgeInsets
    @State private var glyphVisible = false

    var body: some View {
        ZStack {
            Color.black
            if let player {
                ShortPlayerLayer(player: player)
                if !player.isReady && !player.failed { ProgressView().tint(.white) }
                if player.failed { Image(systemName: "exclamationmark.triangle").foregroundStyle(.white) }
            }
            Image(systemName: player?.userPaused == true ? "pause.fill" : "play.fill")
                .font(.system(size: 56))
                .foregroundStyle(.white.opacity(0.9))
                .opacity(glyphVisible ? 1 : 0)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            player?.togglePause()
            glyphVisible = true
            withAnimation(.easeOut(duration: 0.5).delay(0.4)) { glyphVisible = false }
        }
        .overlay(alignment: .bottomLeading) { caption }
    }

    private var caption: some View {
        let video = video.title.isEmpty ? (player?.details ?? video) : video
        return VStack(alignment: .leading, spacing: 4) {
            Text(video.title).font(.headline).lineLimit(2)
            if !video.author.name.isEmpty { Text(video.author.name).font(.subheadline) }
            if let views = video.formattedViewCount { Text(views).font(.caption).opacity(0.8) }
        }
        .foregroundStyle(.white)
        .shadow(radius: 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.bottom, insets.bottom + 12)
        .padding(.top, 60)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom))
        .allowsHitTesting(false)
    }
}

// MARK: - Player layer

private struct ShortPlayerLayer: UIViewRepresentable {
    let player: ShortPlayer

    final class View: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> View {
        let view = View()
        view.playerLayer.player = player.player
        return view
    }

    func updateUIView(_ view: View, context: Context) {
        // Fit, never crop: the page is already about 9:16 between the status bar and tab bar.
        view.playerLayer.videoGravity = .resizeAspect
    }
}
#endif
