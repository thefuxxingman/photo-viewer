import UIKit
import SwiftUI
import Combine

/// 영상 PIP 위에 자막 글자만 한 겹 얹는다. 영상은 건드리지 않아서 화질·배터리에 거의 영향이 없다.
/// (애플이 정식으로 열어 둔 방법은 아니다: PIP가 뜨면 앱 안에 PIP용 창이 하나 생기는데, 거기에 글자 뷰를 붙인다.
///  창을 못 찾으면 아무 일도 하지 않으므로 PIP 자체에는 영향이 없다)
final class PiPSubtitles {
    static let shared = PiPSubtitles()
    private let view = PiPSubtitleView()
    private var sub: AnyCancellable?

    /// 지금까지 만들어진 PIP용 창들. iOS 27부터는 창 목록(windows)에 안 나와서, 창이 생길 때 오는 알림으로 붙잡아 둔다
    private let windows = NSHashTable<UIWindow>.weakObjects()

    private init() {
        NotificationCenter.default.addObserver(forName: UIWindow.didBecomeVisibleNotification, object: nil, queue: nil) { [weak self] n in
            guard let w = n.object as? UIWindow, let role = w.windowScene?.session.role.rawValue, role.contains("PictureInPicture") else { return }
            self?.windows.add(w)
        }
    }

    /// 지금 떠 있는 PIP의 창 (가사·시계 PIP도 각자 창이 있어서, 실제로 화면에 떠 있는 것만 고른다)
    private var pipWindow: UIWindow? {
        windows.allObjects.first { $0.windowScene?.activationState == .foregroundActive && $0.bounds.width > 20 }
    }

    func start() {
        attach(retry: 12)
        if sub == nil {
            sub = PlayerEngine.shared.$subtitleText.removeDuplicates().receive(on: DispatchQueue.main)
                .sink { [weak self] in self?.view.show($0) }
        }
    }

    private func attach(retry: Int) {
        if let w = pipWindow {
            if view.superview !== w {
                view.frame = w.bounds
                view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                w.addSubview(view)
            }
            w.bringSubviewToFront(view)
            return
        }
        guard retry > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.sub != nil else { return }
            self.attach(retry: retry - 1)
        }
    }

    func stop() {
        sub = nil
        view.removeFromSuperview()
        view.show("")
    }
}

private final class PiPSubtitleView: UIView {
    private let box = UIView(), label = UILabel()
    private var text = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        label.numberOfLines = 0
        label.textAlignment = .center
        box.layer.cornerCurve = .continuous
        box.addSubview(label)
        addSubview(box)
        box.isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ s: String) {
        text = s
        box.isHidden = s.isEmpty
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !text.isEmpty, bounds.width > 20, bounds.height > 20 else { return }
        let d = UserDefaults.standard
        func pick<T>(_ a: [T], _ key: String, _ def: Int) -> T { a[max(0, min(a.count - 1, d.object(forKey: key) as? Int ?? def))] }
        let color = UIColor(pick(SubtitleStyle.colors, SubtitleStyle.colorKey, 0))
        let bg = pick(SubtitleStyle.bgs, SubtitleStyle.bgKey, 1), edge = d.integer(forKey: SubtitleStyle.edgeKey)
        let para = NSMutableParagraphStyle(); para.alignment = .center
        // 앱에서 정한 자막 크기를 PIP 창 너비에 맞춰. 길면 창의 절반을 넘지 않게 줄인다
        var size = max(11, min(bounds.height * 0.15, (d.object(forKey: "subFontSize") as? Double ?? 22) * bounds.width / 300))
        let maxW = bounds.width - 20
        var fit = CGSize.zero
        while true {
            let font = UIFont.systemFont(ofSize: size, weight: .semibold)
            let s = NSMutableAttributedString(attributedString: SubtitleMarkup.ns(text, font: font, color: color, para: para)
                ?? NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: para]))
            if edge == 1 { s.addAttributes([.strokeColor: UIColor.black, .strokeWidth: -4], range: NSRange(location: 0, length: s.length)) }
            label.attributedText = s
            fit = label.sizeThatFits(CGSize(width: maxW, height: .greatestFiniteMagnitude))
            if fit.height <= bounds.height * 0.5 || size <= 9 { break }
            size -= 1
        }
        label.layer.shadowColor = UIColor.black.cgColor
        label.layer.shadowOpacity = edge == 0 ? 1 : 0
        label.layer.shadowRadius = 1.5
        label.layer.shadowOffset = CGSize(width: 0.5, height: 0.5)
        box.backgroundColor = UIColor.black.withAlphaComponent(bg)
        box.layer.cornerRadius = 4
        let w = min(maxW, ceil(fit.width)) + 10, h = min(bounds.height, ceil(fit.height) + 4)
        box.frame = CGRect(x: (bounds.width - w) / 2, y: bounds.height - h - max(4, bounds.height * 0.04), width: w, height: h)
        label.frame = box.bounds.insetBy(dx: 5, dy: 2)
    }
}
