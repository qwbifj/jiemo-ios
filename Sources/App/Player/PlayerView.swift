// SPDX-License-Identifier: GPL-3.0-only
//
// 播放页：全屏画面 + 顶部栏 + 中央播放键 + 底部进度/选集 + 竖滑换集。
//
import SwiftUI

struct PlayerView: View {

    @ObservedObject var session: PlayerSession
    @EnvironmentObject private var app: AppState

    @State private var controlsShown = true
    @State private var hideWorkItem: DispatchWorkItem?
    @State private var dragOffset: CGFloat = 0
    @State private var showEpisodes = false
    @State private var showSpeed = false
    @State private var scrubbing = false
    @State private var scrubValue: Double = 0
    @State private var favorite = false
    @State private var showMore = false
    @State private var fillScreen = false
    @State private var autoNext = true
    @ObservedObject private var downloads = DownloadManager.shared

    private var episodeTitle: String {
        session.episodes.isEmpty ? session.series.title : "第 \(session.index + 1) 集"
    }

    var body: some View {
        GeometryReader { geo in
            let pageHeight = geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom
            let pageWidth = geo.size.width
            ZStack {
                Color.black.ignoresSafeArea()

                // 三块画面竖向排列：上一集 / 当前 / 下一集（拖拽时整体位移）
                ZStack {
                    VideoSurface(player: session.prevEngine.player, fill: fillScreen)
                        .frame(width: pageWidth, height: pageHeight)
                        .offset(y: -pageHeight + dragOffset)

                    VideoSurface(player: session.engine.player, fill: fillScreen)
                        .frame(width: pageWidth, height: pageHeight)
                        .offset(y: dragOffset)

                    VideoSurface(player: session.nextEngine.player, fill: fillScreen)
                        .frame(width: pageWidth, height: pageHeight)
                        .offset(y: pageHeight + dragOffset)
                }
                .ignoresSafeArea()

                // 手势层：单击切换控制层，双击播放/暂停，上下滑换集
                Color.clear
                    .contentShape(Rectangle())
                    .ignoresSafeArea()
                    .gesture(
                        DragGesture(minimumDistance: 24)
                            .onChanged { value in
                                guard !showEpisodes, !showSpeed else { return }
                                dragOffset = value.translation.height
                            }
                            .onEnded { value in
                                let height = pageHeight
                                let dy = value.translation.height
                                let velocity = value.predictedEndTranslation.height
                                let goingNext = dy < -80 || velocity < -260
                                let goingPrev = dy > 80 || velocity > 260
                                guard goingNext || goingPrev else {
                                    withAnimation(.easeOut(duration: 0.18)) { dragOffset = 0 }
                                    return
                                }
                                if goingNext && !session.hasNext {
                                    withAnimation(.easeOut(duration: 0.18)) { dragOffset = 0 }
                                    return
                                }
                                if goingPrev && !session.hasPrevious {
                                    withAnimation(.easeOut(duration: 0.18)) { dragOffset = 0 }
                                    return
                                }
                                showControlsTemporarily()
                                let target = goingNext ? -height : height
                                withAnimation(.easeOut(duration: 0.22)) { dragOffset = target }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.23) {
                                    if goingNext {
                                        session.next()
                                    } else {
                                        session.previous()
                                    }
                                    dragOffset = 0
                                }
                            }
                    )
                    .onTapGesture(count: 2) {
                        session.togglePlay()
                        if session.playing {
                            hideControlsSoon()
                        } else {
                            showControls()
                        }
                    }
                    .onTapGesture(count: 1) {
                        if controlsShown {
                            hideControls()
                        } else {
                            showControls()
                            hideControlsSoon()
                        }
                    }

                if session.loading {
                    VStack(spacing: 12) {
                        ProgressView().tint(.white)
                        Text(session.loadingText)
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.txt2)
                    }
                }

                if let error = session.errorText {
                    VStack(spacing: 14) {
                        Text(error)
                            .font(.system(size: 14))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                        HStack(spacing: 12) {
                            Button("重试") { session.playCurrent() }
                                .buttonStyle(PlayerPillButtonStyle())
                            Button("返回") { app.closePlayer() }
                                .buttonStyle(PlayerPillButtonStyle(filled: false))
                        }
                    }
                }

                VStack {
                    topBar
                    Spacer()
                    if controlsShown && !session.loading {
                        centerControls
                    }
                    Spacer()
                    if geo.size.width > geo.size.height {
                        landscapeBar(geo: geo)
                    } else {
                        bottomPanel(geo: geo)
                    }
                }
                .opacity(controlsShown ? 1 : 0)
                .animation(.easeInOut(duration: 0.18), value: controlsShown)

                if showEpisodes {
                    EpisodePanel(session: session, onClose: { showEpisodes = false })
                }
                if showMore {
                    MorePanel(quality: Store.shared.quality,
                              autoNext: autoNext,
                              fill: fillScreen,
                              reserved: app.isReserved(session.series),
                              onReserve: { app.toggleReservation(session.series) },
                              onQuality: { session.changeQuality($0) },
                              onAutoNext: { value in
                                  autoNext = value
                                  Store.shared.autoNext = value
                              },
                              onFill: { value in
                                  fillScreen = value
                                  Store.shared.fillScreen = value
                              },
                              onClose: { showMore = false })
                }
                if showSpeed {
                    SpeedPanel(current: session.speed,
                               onPick: { session.setSpeed($0); showSpeed = false },
                               onClose: { showSpeed = false })
                }
            }
        }
        .background(Color.black)
        .statusBar(hidden: true)
        .onAppear {
            favorite = Store.shared.isFavorite(session.series.id)
            fillScreen = Store.shared.fillScreen
            autoNext = Store.shared.autoNext
            hideControlsSoon()
            if ProcessInfo.processInfo.arguments.contains("-show-more") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                    showMore = true
                    showControls()
                }
            }
            if ProcessInfo.processInfo.arguments.contains("-preview-demo") {
                // 截图用：等预览流准备好后，把画面往上拖一段，露出下一集的预览
                DispatchQueue.main.asyncAfter(deadline: .now() + 22) {
                    withAnimation(.easeInOut(duration: 0.35)) { dragOffset = -260 }
                }
            }
        }
        .onDisappear {
            hideWorkItem?.cancel()
        }
    }

    // MARK: - 顶部栏

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                app.closePlayer()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 19, weight: .semibold))
                    .frame(width: 42, height: 42)
                    .contentShape(Rectangle())
            }

            Text(episodeTitle)
                .font(.system(size: 17, weight: .bold))
                .lineLimit(1)

            Spacer()

            Button {
                toggleFavorite()
            } label: {
                Image(systemName: favorite ? "heart.fill" : "heart")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(favorite ? Theme.brand : .white)
                    .frame(width: 38, height: 38)
                    .contentShape(Rectangle())
            }

            Button {
                startDownload()
            } label: {
                if let progress = downloadProgress {
                    ZStack {
                        Circle().stroke(Color.white.opacity(0.25), lineWidth: 2).frame(width: 28, height: 28)
                        Circle()
                            .trim(from: 0, to: CGFloat(max(0.02, progress)))
                            .stroke(Theme.brand, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .frame(width: 28, height: 28)
                    }
                    .frame(width: 38, height: 38)
                } else {
                    Image(systemName: downloaded ? "checkmark.circle.fill" : "arrow.down.circle")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(downloaded ? Theme.brand : .white)
                        .frame(width: 38, height: 38)
                        .contentShape(Rectangle())
                }
            }
            Button {
                showSpeed = true
                showControls()
            } label: {
                Text(String(format: "%.1fx", session.speed))
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.white.opacity(0.18)))
            }

            Button {
                showMore = true
                showControls()
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 30, height: 38)
                    .contentShape(Rectangle())
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(
            LinearGradient(colors: [Color.black.opacity(0.8), .clear], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .top)
        )
    }

    // MARK: - 中央播放键

    private var centerControls: some View {
        Button {
            session.togglePlay()
            showControls()
            if session.playing { hideControlsSoon() }
        } label: {
            ZStack {
                Circle().fill(Color.black.opacity(0.35))
                    .frame(width: 62, height: 62)
                Image(systemName: session.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.white)
                    .offset(x: session.playing ? 0 : 2)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - 底部信息 + 进度 + 选集

    private func bottomPanel(geo: GeometryProxy) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if session.duration > 0 {
                ProgressScrubber(value: session.currentTime,
                                 total: session.duration,
                                 onScrub: { scrubbing = true; scrubValue = $0 },
                                 onEnd: { seconds in
                                     scrubbing = false
                                     session.seek(to: seconds)
                                 })
            }

            Text(session.series.title)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .onVideoShadow()

            if !session.series.description.isEmpty {
                Text(session.series.description)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineLimit(2)
                    .onVideoShadow(3, dy: 2)
            }

            HStack(spacing: 10) {
                Button {
                    showEpisodes = true
                    hideControls()
                } label: {
                    HStack(spacing: 6) {
                        Text(episodesLabel)
                            .font(.system(size: 12.5, weight: .medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .background(Capsule().fill(Color.black.opacity(0.35)))
                    .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
                }
                .buttonStyle(.plain)

                Text("\(formatTime(scrubbing ? scrubValue : session.currentTime)) / \(formatTime(session.duration))")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.4)))

                Spacer()
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 24)
        .background(
            LinearGradient(colors: [.clear, Color.black.opacity(0.65)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private var episodesLabel: String {
        guard !session.episodes.isEmpty else { return "选集" }
        return "选集 · 全\(session.episodes.count)集"
    }

    // MARK: - 横屏控制条（照 Android 的 landCtl：一行时间 + 一行功能）

    private func landscapeBar(geo: GeometryProxy) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Text(formatTime(session.currentTime))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white)
                    .monospacedDigit()
                ProgressScrubber(value: session.currentTime,
                                 total: max(0.1, session.duration),
                                 onScrub: { seconds in
                                     scrubbing = true
                                     scrubValue = seconds
                                 },
                                 onEnd: { seconds in
                                     scrubbing = false
                                     session.seek(to: seconds)
                                 })
                Text(formatTime(session.duration))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.txt2)
                    .monospacedDigit()
            }

            HStack(spacing: 18) {
                Button {
                    showEpisodes = true
                } label: {
                    Text(episodesLabel)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    showSpeed = true
                } label: {
                    Text(String(format: "%.1fx", session.speed))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)

                Button {
                    showMore = true
                } label: {
                    Text("\(Store.shared.quality)P")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)

                Button {
                    toggleFavorite()
                } label: {
                    Image(systemName: favorite ? "heart.fill" : "heart")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(favorite ? Theme.brand : .white)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 16)
        .background(
            LinearGradient(colors: [.clear, Color.black.opacity(0.75)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .bottom)
        )
    }

    // MARK: - 控制层显隐

    private var downloadKey: String { "\(session.series.id)_\(session.index)" }

    private var downloadProgress: Double? { downloads.progress[downloadKey] }

    private var downloaded: Bool { downloads.isDownloaded(seriesId: session.series.id, ep: session.index) }

    private func startDownload() {
        guard session.index < session.episodes.count else { return }
        showControls()
        downloads.download(series: session.series,
                           ep: session.index,
                           episodeId: session.episodes[session.index],
                           repo: app.repo,
                           quality: Store.shared.quality)
    }
    private func toggleFavorite() {
        favorite.toggle()
        Store.shared.setFavorite(session.series.id, favorite,
                                 title: session.series.title, cover: session.series.cover)
        showControls()
        hideControlsSoon()
    }
    private func showControls() {
        hideWorkItem?.cancel()
        controlsShown = true
    }

    private func hideControls() {
        hideWorkItem?.cancel()
        controlsShown = false
    }

    private func showControlsTemporarily() {
        showControls()
        hideControlsSoon()
    }

    private func hideControlsSoon() {
        hideWorkItem?.cancel()
        let item = DispatchWorkItem { [self] in
            if session.playing && !showEpisodes && !showSpeed {
                controlsShown = false
            }
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: item)
    }
}

// MARK: - 进度条

private struct ProgressScrubber: View {
    let value: Double
    let total: Double
    let onScrub: (Double) -> Void
    let onEnd: (Double) -> Void

    @State private var localValue: Double?

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let ratio = min(1, max(0, (localValue ?? value) / max(0.1, total)))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.22)).frame(height: 3)
                Capsule().fill(Theme.brand)
                    .frame(width: width * ratio, height: 3)
                Circle()
                    .fill(Color.white)
                    .frame(width: 9, height: 9)
                    .offset(x: min(width - 9, max(0, width * ratio - 4.5)))
            }
            .frame(height: 24)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        let x = min(width, max(0, drag.location.x))
                        let seconds = Double(x / width) * total
                        localValue = seconds
                        onScrub(seconds)
                    }
                    .onEnded { drag in
                        let x = min(width, max(0, drag.location.x))
                        let seconds = Double(x / width) * total
                        localValue = nil
                        onEnd(seconds)
                    }
            )
        }
        .frame(height: 24)
    }
}

// MARK: - 选集面板

private struct EpisodePanel: View {
    @ObservedObject var session: PlayerSession
    let onClose: () -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 5)

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.55)
                .ignoresSafeArea()
                .onTapGesture(perform: onClose)

            VStack(spacing: 0) {
                HStack {
                    Text("选集")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.white)
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.txt2)
                            .frame(width: 32, height: 32)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 16)
                .padding(.bottom, 10)

                ScrollView {
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(Array(session.episodes.enumerated()), id: \.offset) { index, _ in
                            Button {
                                session.jump(to: index)
                                onClose()
                            } label: {
                                Text("\(index + 1)")
                                    .font(.system(size: 13.5, weight: index == session.index ? .bold : .regular))
                                    .foregroundStyle(index == session.index ? Color.black : Color.white)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 40)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8)
                                            .fill(index == session.index ? Theme.brand : Theme.bgControl)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 24)
                }
                .frame(maxHeight: 340)
            }
            .background(
                TopRoundedShape()
                    .fill(Theme.bgSheet)
                    .ignoresSafeArea(edges: .bottom)
            )
        }
    }
}

// MARK: - 倍速面板

private struct SpeedPanel: View {
    let current: Double
    let onPick: (Double) -> Void
    let onClose: () -> Void

    private let speeds: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.55).ignoresSafeArea().onTapGesture(perform: onClose)
            VStack(spacing: 14) {
                Text("倍速播放")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.txt2)
                HStack(spacing: 8) {
                    ForEach(speeds, id: \.self) { speed in
                        Button {
                            onPick(speed)
                        } label: {
                            Text(String(format: "%gx", speed))
                                .font(.system(size: 13.5, weight: speed == current ? .bold : .regular))
                                .foregroundStyle(speed == current ? Color.black : Color.white)
                                .frame(maxWidth: .infinity)
                                .frame(height: 38)
                                .background(
                                    RoundedRectangle(cornerRadius: 9)
                                        .fill(speed == current ? Theme.brand : Theme.bgControl)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
            .padding(.top, 18)
            .padding(.bottom, 34)
            .frame(maxWidth: .infinity)
            .background(
                TopRoundedShape()
                    .fill(Theme.bgSheet)
                    .ignoresSafeArea(edges: .bottom)
            )
        }
    }
}

private struct PlayerPillButtonStyle: ButtonStyle {
    var filled = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(filled ? Color.black : Color.white)
            .padding(.horizontal, 22)
            .padding(.vertical, 10)
            .background(
                Capsule().fill(filled ? Theme.brand : Color.white.opacity(0.16))
            )
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

// MARK: - 更多面板（清晰度 / 自动连播 / 铺满画面）

private struct MorePanel: View {
    let quality: Int
    let autoNext: Bool
    let fill: Bool
    let reserved: Bool
    let onReserve: () -> Void
    let onQuality: (Int) -> Void
    let onAutoNext: (Bool) -> Void
    let onFill: (Bool) -> Void
    let onClose: () -> Void

    private let qualities = [1080, 720, 480, 360]

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.55)
                .ignoresSafeArea()
                .onTapGesture(perform: onClose)

            ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("更多")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                    Spacer()
                    Button("完成", action: onClose)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Theme.brand)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("清晰度")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.txt3)
                    HStack(spacing: 8) {
                        ForEach(qualities, id: \.self) { value in
                            Button {
                                onQuality(value)
                            } label: {
                                Text(String(value) + "P")
                                    .font(.system(size: 13, weight: value == quality ? .bold : .regular))
                                    .foregroundStyle(value == quality ? Color.black : Color.white)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 38)
                                    .background(RoundedRectangle(cornerRadius: 9)
                                        .fill(value == quality ? Theme.brand : Theme.bgControl))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                toggleRow("自动连播", on: autoNext) { onAutoNext(!autoNext) }
                toggleRow("铺满屏幕", on: fill) { onFill(!fill) }
                Button(action: onReserve) {
                    HStack {
                        Text(reserved ? "已预约下一季 · 点此取消" : "预约下一季")
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.txt2)
                        Spacer()
                        Image(systemName: reserved ? "star.fill" : "star")
                            .font(.system(size: 16))
                            .foregroundStyle(reserved ? Theme.brand : Theme.txt3)
                    }
                    .frame(height: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(TopRoundedShape().fill(Theme.bgSheet))
            }
            .frame(maxHeight: UIScreen.main.bounds.height * 0.72)
        }
        .ignoresSafeArea(edges: .bottom)
        .frame(width: UIScreen.main.bounds.width, height: UIScreen.main.bounds.height)
        .position(x: UIScreen.main.bounds.width / 2, y: UIScreen.main.bounds.height / 2)
    }

    private func toggleRow(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.txt2)
                Spacer()
                Image(systemName: on ? "checkmark.square.fill" : "square")
                    .font(.system(size: 17))
                    .foregroundStyle(on ? Theme.brand : Theme.txt3)
            }
            .frame(height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}