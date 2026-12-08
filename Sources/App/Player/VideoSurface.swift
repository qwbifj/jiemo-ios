// SPDX-License-Identifier: GPL-3.0-only
//
// 视频画面：AVPlayerLayer 承载解码后的帧（AVPlayer 只认标准协议，
// 加密流由 VideoResourceLoader 现取现解后喂给它）。
//
import AVFoundation
import SwiftUI

struct VideoSurface: UIViewRepresentable {

    let player: AVPlayer
    var fill: Bool = false

    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }

        var playerLayer: AVPlayerLayer {
            // layerClass 固定是 AVPlayerLayer
            layer as! AVPlayerLayer
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            playerLayer.videoGravity = .resizeAspect
            playerLayer.backgroundColor = UIColor.black.cgColor
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
    }

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {
        if view.playerLayer.player !== player {
            view.playerLayer.player = player
        }
        view.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
    }
}
