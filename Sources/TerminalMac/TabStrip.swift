import AppKit

// The tabs in the title bar since 1.1.1: every tab the same fixed width, whatever its name (a long name ends in "…",
// the whole name shows on hover), and the row scrolls sideways when more tabs are open than fit. Before, they were a
// toolbar item group that AppKit sized to each name, so a tab grew while it said "Shutting Down…".
// Still Apple's segmented control, so it keeps the system look; TabGestures adds the ×, drag-out and right-click to it.

@MainActor
final class TabStrip: NSScrollView {
    /// One tab's width (picked from drawn options, 1.1.2). Fits a name like "Design review" with room for the × at
    /// its right edge; longer names end in "…".
    static let tabWidth: CGFloat = 130
    /// Room between the toolbar's capsule and the tabs, matching Apple's own tab group in a toolbar.
    static let inset: CGFloat = 0

    /// The name as its tab shows it: centered, and short enough that the × at the right edge never covers it. Spaces around it
    /// did this before 1.4.1, but AppKit leaves a trailing one out when it centers, so every name sat a little to the right.
    static func fitted(_ name: String) -> String {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
        let room = tabWidth - 2 * 22
        guard width(name) > room else { return name }
        var short = name
        while !short.isEmpty, width(short + "…") > room { short.removeLast() }
        return short.trimmingCharacters(in: .whitespaces) + "…"
    }

    let control = NSSegmentedControl()
    /// Holds the control (and the × that TabGestures places beside it), so both scroll together.
    private let holder = NSView()
    private var widthConstraint: NSLayoutConstraint!
    private var heightConstraint: NSLayoutConstraint!

    /// The most the row may take in the title bar; past it, the row scrolls.
    var maxVisibleWidth: CGFloat = 520 { didSet { if maxVisibleWidth != oldValue { fit() } } }

    init(target: AnyObject, action: Selector) {
        super.init(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
        control.trackingMode = .selectOne
        control.segmentStyle = .automatic
        // The size Apple's toolbar group uses on macOS 26 (the picked tab fills the capsule's height); large before it.
        if #available(macOS 26.0, *) { control.controlSize = .extraLarge } else { control.controlSize = .large }
        control.target = target
        control.action = action
        control.setAccessibilityLabel("Virtual Machines")
        holder.addSubview(control)
        documentView = holder
        drawsBackground = false
        borderType = .noBorder
        hasHorizontalScroller = true
        hasVerticalScroller = false
        autohidesScrollers = true
        scrollerStyle = .overlay
        verticalScrollElasticity = .none
        horizontalScrollElasticity = .allowed
        translatesAutoresizingMaskIntoConstraints = false
        widthConstraint = widthAnchor.constraint(equalToConstant: 200)
        heightConstraint = heightAnchor.constraint(equalToConstant: 30)
        NSLayoutConstraint.activate([widthConstraint, heightConstraint])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// The tabs' labels (each the same width), their full names for the hover text, and the picked one (-1: none).
    func set(labels: [String], names: [String], selected: Int) {
        if control.segmentCount != labels.count { control.segmentCount = labels.count }
        for (index, label) in labels.enumerated() {
            if control.label(forSegment: index) != label { control.setLabel(label, forSegment: index) }
            control.setWidth(Self.tabWidth, forSegment: index)
            control.setToolTip(names.indices.contains(index) ? names[index] : label, forSegment: index)
        }
        if selected >= 0, selected < labels.count { control.selectedSegment = selected }
        else { for index in 0..<control.segmentCount { control.setSelected(false, forSegment: index) } }
        fit()
        if selected >= 0 { reveal(selected) }
    }

    /// Sizes the control to its tabs and the row to what fits.
    private func fit() {
        control.sizeToFit()
        let size = control.frame.size
        control.frame.origin = NSPoint(x: Self.inset, y: 0)
        holder.frame = NSRect(x: 0, y: 0, width: size.width + Self.inset * 2, height: size.height)
        widthConstraint.constant = max(1, min(size.width + Self.inset * 2, maxVisibleWidth))
        heightConstraint.constant = size.height
    }

    /// Scrolls so the given tab is in view (a newly picked or added tab is never left out of sight).
    func reveal(_ index: Int) {
        guard control.segmentCount > 0 else { return }
        let width = control.frame.width / CGFloat(control.segmentCount)
        holder.scrollToVisible(NSRect(x: Self.inset + CGFloat(index) * width, y: 0, width: width, height: control.frame.height))
    }

    /// A mouse wheel (up and down only) scrolls the row sideways too.
    override func scrollWheel(with event: NSEvent) {
        guard control.frame.width > bounds.width else { nextResponder?.scrollWheel(with: event); return }
        if abs(event.scrollingDeltaX) >= abs(event.scrollingDeltaY) { super.scrollWheel(with: event); return }
        let step = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 12
        var origin = contentView.bounds.origin
        origin.x = min(max(0, origin.x - step), control.frame.width - contentView.bounds.width)
        contentView.scroll(to: origin)
        reflectScrolledClipView(contentView)
    }
}
