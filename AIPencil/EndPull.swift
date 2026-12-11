import UIKit

/// At the end of a document, going on past the last page adds a page: the pages are pulled further than
/// they go, a small sign says so, and letting go with the sign showing "let go" asks for the page.
///
/// It listens to the drag of the scroll view the pages are in and changes nothing about it. Where pages
/// scroll on downward, "past the end" is past the bottom of the last page; where one page is turned at a
/// time, it is a drag onward from the last page.
final class EndPull: NSObject {
    /// How far past the end the pages have to be pulled, in points of the screen. (A scroll view gives
    /// way about half as far as the finger moves once it is past its end.)
    static let far: CGFloat = 56

    private weak var scroll: UIScrollView?
    private weak var host: UIView?
    private let sign = EndPullSign()
    private var sideways = false
    private var ready = false
    private var noted = false

    /// Room the tool bar takes at the bottom, which the sign keeps clear of.
    var lift: CGFloat = 0
    /// Where a page is turned at a time: whether the page on show is the last.
    var isLastPage: () -> Bool = { true }
    var allowed: () -> Bool = { true }
    var onPull: () -> Void = {}

    func attach(to scroll: UIScrollView, in host: UIView, sideways: Bool) {
        if self.scroll === scroll, self.sideways == sideways { return }
        detach()
        self.scroll = scroll
        self.host = host
        self.sideways = sideways
        scroll.panGestureRecognizer.addTarget(self, action: #selector(dragged(_:)))
        sign.isHidden = true
        host.addSubview(sign)
        DebugLog.write("end pull: listening to a \(type(of: scroll)), \(sideways ? "turned a page at a time" : "scrolling on")")
    }

    func detach() {
        scroll?.panGestureRecognizer.removeTarget(self, action: #selector(dragged(_:)))
        scroll = nil
        sign.removeFromSuperview()
        ready = false
    }

    /// How far the pages are pulled past their end, in points; nought or less when they are not.
    private func past(_ scroll: UIScrollView) -> CGFloat {
        if sideways {
            // A page view controller keeps the page on show in the middle of three: at rest it stands
            // one width in.
            let width = scroll.bounds.width
            if scroll.contentSize.width > width * 2.5 { return scroll.contentOffset.x - width }
            let end = scroll.contentSize.width + scroll.adjustedContentInset.right - width
            return scroll.contentOffset.x - max(end, 0)
        }
        let inset = scroll.adjustedContentInset
        let end = scroll.contentSize.height + inset.bottom - scroll.bounds.height
        return scroll.contentOffset.y - max(end, -inset.top)
    }

    private func show(_ over: CGFloat) {
        guard let host else { return }
        if over < 10 {
            sign.isHidden = true
            return
        }
        sign.set(letGo: over >= Self.far)
        let size = sign.intrinsicContentSize
        let safe = host.safeAreaInsets
        if sideways {
            sign.frame = CGRect(x: host.bounds.maxX - size.width - 18 - safe.right, y: host.bounds.midY - size.height / 2, width: size.width, height: size.height)
        } else {
            sign.frame = CGRect(x: host.bounds.midX - size.width / 2, y: host.bounds.maxY - size.height - 58 - lift - safe.bottom, width: size.width, height: size.height)
        }
        sign.alpha = min(1, max(0.35, over / Self.far))
        sign.isHidden = false
        host.bringSubviewToFront(sign)
    }

    @objc private func dragged(_ drag: UIPanGestureRecognizer) {
        guard let scroll else { return }
        switch drag.state {
        case .began, .changed:
            // (Two fingers closing or opening change the size of the page; that is not a pull.)
            let can = allowed() && !scroll.isZooming && (!sideways || isLastPage())
            guard can else {
                ready = false
                show(0)
                return
            }
            let over = past(scroll)
            show(over)
            let now = over >= Self.far
            if now, !ready { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
            if over > 10, !noted {
                noted = true
                DebugLog.write(String(format: "end pull: pulled %.0f points past the end (a page at %.0f)", Double(over), Double(Self.far)))
            }
            ready = now
        case .ended:
            let fire = ready && allowed()
            ready = false
            noted = false
            show(0)
            if fire {
                DebugLog.write("end pull: let go past the end; a page is asked for")
                onPull()
            }
        default:
            ready = false
            noted = false
            show(0)
        }
    }
}

/// The sign shown while the pages are pulled past their end.
private final class EndPullSign: UIView {
    private let back = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    private let icon = UIImageView()
    private let label = UILabel()
    private var letGo: Bool?

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        back.clipsToBounds = true
        addSubview(back)
        icon.tintColor = .label
        icon.contentMode = .center
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.textColor = .label
        back.contentView.addSubview(icon)
        back.contentView.addSubview(label)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.14
        layer.shadowRadius = 6
        layer.shadowOffset = CGSize(width: 0, height: 2)
        set(letGo: false)
    }

    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    func set(letGo: Bool) {
        guard letGo != self.letGo else { return }
        self.letGo = letGo
        label.text = letGo ? "놓으면 쪽 추가" : "당겨서 쪽 추가"
        let symbol = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        icon.image = UIImage(systemName: "plus", withConfiguration: symbol)
        icon.alpha = letGo ? 1 : 0.45
        label.sizeToFit()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: ceil(label.bounds.width) + 52, height: 36)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        back.frame = bounds
        back.layer.cornerRadius = bounds.height / 2
        icon.frame = CGRect(x: 12, y: 0, width: 20, height: bounds.height)
        label.frame = CGRect(x: 36, y: 0, width: label.bounds.width, height: bounds.height)
    }
}
