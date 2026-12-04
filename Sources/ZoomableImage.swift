import SwiftUI
import UIKit
import ImageIO

struct ZoomableImage: UIViewRepresentable {
    var image: UIImage?
    var animatedData: NSData? = nil
    var playing = false
    var resetZoom: Bool
    var onTap: () -> Void
    var onZoomChange: ((Bool) -> Void)? = nil
    var onStats: ((Double, Double, Int, AnimDiag) -> Void)? = nil
    var speed: Double = 1

    func makeUIView(context: Context) -> ZoomScrollView { ZoomScrollView() }

    func updateUIView(_ v: ZoomScrollView, context: Context) {
        v.onTap = onTap
        v.onZoomChange = onZoomChange
        v.onStats = onStats
        if v.baseImage !== image {
            v.baseImage = image
            if !v.isAnimating { v.imageView.image = image }
        }
        if v.animData !== animatedData {
            v.stopAnimation()
            v.animData = animatedData
        }
        v.speed = speed
        if playing { v.startAnimation() } else { v.stopAnimation() }
        if resetZoom && v.zoomScale != 1 { v.setZoomScale(1, animated: false) }
    }

    static func dismantleUIView(_ v: ZoomScrollView, coordinator: ()) {
        v.stopAnimation()
    }
}


final class ZoomScrollView: UIScrollView, UIScrollViewDelegate {
    let imageView = UIImageView()
    var baseImage: UIImage?
    var animData: NSData?
    var onTap: (() -> Void)?
    var onZoomChange: ((Bool) -> Void)?
    var onStats: ((Double, Double, Int, AnimDiag) -> Void)?
    var speed: Double = 1 { didSet { player?.setSpeed(speed) } }
    private var player: AnimatedImagePlayer?
    private var lastZoomed = false
    var isAnimating: Bool { player != nil }

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 5
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        backgroundColor = .clear
        imageView.contentMode = .scaleAspectFit
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.require(toFail: doubleTap)
        addGestureRecognizer(singleTap)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        if zoomScale == 1 {
            imageView.frame = CGRect(origin: .zero, size: bounds.size)
            contentSize = bounds.size
        }
    }

    func startAnimation() {
        guard player == nil, let data = animData,
              let p = AnimatedImagePlayer(data: data as Data) else { return }
        p.onFrame = { [weak self] cg in self?.imageView.image = UIImage(cgImage: cg) }
        p.onStats = { [weak self] a, b, c, d in self?.onStats?(a, b, c, d) }
        player = p
        p.setSpeed(speed)
        p.start()
    }

    func stopAnimation() {
        player?.stop()
        player = nil
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        let z = zoomScale > 1.01
        if z != lastZoomed {
            lastZoomed = z
            onZoomChange?(z)
        }
    }

    @objc private func handleSingleTap() { onTap?() }

    @objc private func handleDoubleTap(_ g: UITapGestureRecognizer) {
        if zoomScale > 1 {
            setZoomScale(1, animated: true)
        } else {
            let p = g.location(in: imageView)
            let scale = 2.5
            let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
            zoom(to: CGRect(x: p.x - size.width / 2, y: p.y - size.height / 2,
                            width: size.width, height: size.height), animated: true)
        }
    }
}
