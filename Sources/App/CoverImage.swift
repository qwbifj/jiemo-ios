// SPDX-License-Identifier: GPL-3.0-only
//
// 封面加载：内存缓存 + 4 路并发（对照 Android 的 Covers）。
//
import SwiftUI

final class CoverCache {
    static let shared = CoverCache()

    private let cache = NSCache<NSString, UIImage>()
    private let queue = DispatchQueue(label: "com.jiemo.covers", qos: .utility, attributes: .concurrent)
    private let lock = NSLock()

    private init() {
        cache.countLimit = 200
    }

    func clear() {
        cache.removeAllObjects()
    }

    func cached(_ url: String) -> UIImage? {
        cache.object(forKey: url as NSString)
    }

    func load(_ url: String, completion: @escaping (UIImage?) -> Void) {
        guard let parsed = URL(string: url) else { completion(nil); return }
        if let hit = cached(url) { completion(hit); return }
        queue.async { [weak self] in
            guard let self else { return }
            var request = URLRequest(url: parsed)
            request.timeoutInterval = 15
            request.setValue(VendorConstants.VIDEO_UA, forHTTPHeaderField: "User-Agent")
            let task = URLSession.shared.dataTask(with: request) { data, _, _ in
                guard let data, let image = UIImage(data: data) else {
                    completion(nil)
                    return
                }
                self.cache.setObject(image, forKey: url as NSString)
                completion(image)
            }
            task.resume()
        }
    }
}

struct RemoteCover: View {
    let url: String

    @State private var image: UIImage?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(white: 0.1)
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: min(geo.size.width, geo.size.height) * 0.22))
                        .foregroundStyle(Color.white.opacity(0.16))
                }
            }
        }
        .clipped()
        .onAppear(perform: load)
        .onChange(of: url) { _ in load() }
    }

    private func load() {
        if let hit = CoverCache.shared.cached(url) {
            image = hit
            return
        }
        CoverCache.shared.load(url) { loaded in
            DispatchQueue.main.async {
                if self.image == nil { self.image = loaded }
            }
        }
    }
}
