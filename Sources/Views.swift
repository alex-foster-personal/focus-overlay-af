import AppKit

enum FocusStyle {
    static let failureColor = NSColor(calibratedRed: 1.00, green: 0.20, blue: 0.20, alpha: 0.98)
    static let taskColor = NSColor(calibratedWhite: 0.97, alpha: 0.96)
    static let quietColor = NSColor(calibratedWhite: 0.72, alpha: 0.85)

    static func color(for status: FocusStatus) -> NSColor {
        switch status {
        case .ok: return taskColor
        case .pending, .empty: return quietColor
        case .notRunning, .unavailable: return failureColor
        }
    }

    /// One centred line with a soft black halo so it reads over any background.
    static func lineAttributes(status: FocusStatus) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        let halo = NSShadow()
        halo.shadowColor = NSColor.black.withAlphaComponent(CFG.haloAlpha)
        halo.shadowBlurRadius = CFG.haloBlurRadius
        halo.shadowOffset = .zero
        return [
            .font: NSFont.monospacedDigitSystemFont(ofSize: CFG.fontSize, weight: .bold),
            .foregroundColor: color(for: status),
            .shadow: halo,
            .paragraphStyle: paragraph,
        ]
    }

    static func textAttributes(
        size: CGFloat, weight: NSFont.Weight, color: NSColor, wraps: Bool = true
    ) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
        return [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
    }
}

final class FocusView: NSView {
    var result = FocusResult.pending { didSet { needsDisplay = true } }
    var onOpenTask: (() -> Void)?

    override var isOpaque: Bool { false }

    /// The modifier is checked again here because it may have been released since the last poll.
    override func mouseDown(with event: NSEvent) {
        guard event.modifierFlags.contains(CFG.openTaskModifier) else { return }
        onOpenTask?()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let line = NSAttributedString(string: result.displayText, attributes: FocusStyle.lineAttributes(status: result.status))
        let size = line.size()
        // A rect exactly one line high makes a long title truncate instead of wrapping.
        line.draw(in: NSRect(x: 0, y: (bounds.height - size.height) / 2, width: bounds.width, height: size.height))
    }
}

/// Column positions in the detail panel, in top-left coordinates. Column 0 is the top task, drawn
/// in the middle; 1 is on its left and 2 on its right.
struct DetailLayout: Equatable {
    let size: NSSize
    let columns: [NSRect]
    /// Clickable title bands of the side columns, keyed by task index.
    let promoteTargets: [Int: NSRect]

    static let empty = DetailLayout(size: .zero, columns: [], promoteTargets: [:])

    static func make(titleHeights: [CGFloat], bodyHeights: [CGFloat]) -> DetailLayout {
        let count = min(titleHeights.count, bodyHeights.count, CFG.quickDrawCount)
        guard count > 0 else { return .empty }
        let pad = CFG.detailPadding, gap = CFG.detailColumnGap, side = CFG.detailSideWidth
        func columnHeight(_ index: Int) -> CGFloat { titleHeights[index] + bodyHeights[index] }
        let centreX = pad + (count > 1 ? side + gap : 0)
        var columns = [NSRect(x: centreX, y: pad, width: CFG.detailCentreWidth, height: columnHeight(0))]
        var targets: [Int: NSRect] = [:]
        var rightEdge = centreX + CFG.detailCentreWidth
        for index in 1..<count {
            let x = index == 1 ? pad : rightEdge + gap
            columns.append(NSRect(x: x, y: pad, width: side, height: columnHeight(index)))
            // Only the title is clickable, so reading the notes cannot reorder Today.
            targets[index] = NSRect(x: x, y: pad, width: side, height: titleHeights[index])
            if index == 2 { rightEdge = x + side }
        }
        let height = pad * 2 + ((0..<count).map(columnHeight).max() ?? 0)
        return DetailLayout(size: NSSize(width: rightEdge + pad, height: height), columns: columns, promoteTargets: targets)
    }

    func promoteIndex(at point: NSPoint) -> Int? {
        promoteTargets.first { $0.value.contains(point) }?.key
    }
}

final class DetailView: NSView {
    private(set) var layout = DetailLayout.empty
    private var columns: [Column] = []
    var hotIndex: Int? { didSet { if hotIndex != oldValue { needsDisplay = true } } }
    var onPromote: ((Int) -> Void)?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    private static let metaAttributes = FocusStyle.textAttributes(
        size: CFG.detailMetaFontSize, weight: .regular, color: FocusStyle.quietColor.withAlphaComponent(0.75),
        wraps: false
    )
    private static let notesAttributes = FocusStyle.textAttributes(
        size: CFG.detailNotesFontSize, weight: .regular, color: FocusStyle.quietColor
    )

    /// One measured column. Sizing and drawing use the same numbers.
    private struct Column {
        let title: String
        let titleHeight: CGFloat
        let metaLines: [String]
        let metaLineHeight: CGFloat
        let notes: String
        let notesHeight: CGFloat

        var bodyHeight: CGFloat {
            let gap = CFG.detailPadding / 2
            let meta = metaLines.isEmpty ? 0 : gap + metaLineHeight * CGFloat(metaLines.count)
            return meta + (notesHeight > 0 ? gap + notesHeight : 0)
        }
    }

    private static func titleAttributes(index: Int, hot: Bool) -> [NSAttributedString.Key: Any] {
        index == 0
            ? FocusStyle.textAttributes(size: CFG.detailTitleFontSize, weight: .bold, color: FocusStyle.taskColor)
            : FocusStyle.textAttributes(
                size: CFG.detailNotesFontSize, weight: .semibold,
                color: hot ? FocusStyle.taskColor : FocusStyle.quietColor
            )
    }

    private static func height(
        of text: String, attributes: [NSAttributedString.Key: Any], width: CGFloat, maxLines: Int
    ) -> CGFloat {
        guard !text.isEmpty, let font = attributes[.font] as? NSFont else { return 0 }
        let measured = (text as NSString).boundingRect(
            with: NSSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes
        ).height
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        return min(ceil(measured), lineHeight * CGFloat(maxLines))
    }

    private static func column(for task: FocusTask, index: Int) -> Column {
        let centre = index == 0
        let width = centre ? CFG.detailCentreWidth : CFG.detailSideWidth
        let title = task.title.isEmpty ? "(untitled task)" : task.title
        let metaLines = task.metadataRows.map { "\($0.label)  \($0.value)" }
        let notes = task.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        return Column(
            title: title,
            titleHeight: height(
                of: title, attributes: titleAttributes(index: index, hot: false),
                width: width, maxLines: CFG.detailTitleMaxLines
            ),
            metaLines: metaLines,
            metaLineHeight: height(of: "X", attributes: metaAttributes, width: width, maxLines: 1),
            notes: notes,
            notesHeight: height(
                of: notes, attributes: notesAttributes, width: width,
                maxLines: centre ? CFG.detailNotesMaxLines : CFG.detailSideNotesMaxLines
            )
        )
    }

    /// Measures the tasks and returns the size the panel should take.
    @discardableResult
    func apply(tasks: [FocusTask]) -> NSSize {
        columns = tasks.prefix(CFG.quickDrawCount).enumerated().map { DetailView.column(for: $1, index: $0) }
        layout = DetailLayout.make(titleHeights: columns.map(\.titleHeight), bodyHeights: columns.map(\.bodyHeight))
        needsDisplay = true
        return layout.size
    }

    override func mouseDown(with event: NSEvent) {
        guard let index = layout.promoteIndex(at: convert(event.locationInWindow, from: nil)) else { return }
        onPromote?(index)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.black.withAlphaComponent(0.86).setFill()
        let background = NSBezierPath(
            roundedRect: bounds, xRadius: CFG.detailCornerRadius, yRadius: CFG.detailCornerRadius
        )
        background.fill()
        NSColor.white.withAlphaComponent(0.10).setStroke()
        background.stroke()

        for (index, column) in columns.enumerated() where index < layout.columns.count {
            let frame = layout.columns[index]
            let hot = hotIndex == index
            if hot, let target = layout.promoteTargets[index] {
                NSColor.white.withAlphaComponent(0.10).setFill()
                NSBezierPath(roundedRect: target.insetBy(dx: -4, dy: -3), xRadius: 3, yRadius: 3).fill()
            }
            var y = frame.minY
            func draw(_ text: String, height: CGFloat, _ attributes: [NSAttributedString.Key: Any]) {
                (text as NSString).draw(
                    with: NSRect(x: frame.minX, y: y, width: frame.width, height: height),
                    options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine],
                    attributes: attributes
                )
                y += height
            }
            draw(column.title, height: column.titleHeight, DetailView.titleAttributes(index: index, hot: hot))
            if !column.metaLines.isEmpty {
                y += CFG.detailPadding / 2
                for line in column.metaLines { draw(line, height: column.metaLineHeight, DetailView.metaAttributes) }
            }
            if column.notesHeight > 0 {
                y += CFG.detailPadding / 2
                draw(column.notes, height: column.notesHeight, DetailView.notesAttributes)
            }
        }
    }
}

enum Preview {
    /// Draws a view offscreen and returns it as a bitmap. No window is created.
    static func bitmap(of view: NSView, scale: Int? = nil) throws -> NSBitmapImageRep {
        let size = view.bounds.size
        let scaled = scale.flatMap {
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width) * $0, pixelsHigh: Int(size.height) * $0,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        }
        scaled?.size = size
        guard let representation = scaled ?? view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw OverlayError.message("could not allocate the preview bitmap")
        }
        view.cacheDisplay(in: view.bounds, to: representation)
        return representation
    }

    /// Draws the line and the panel with made-up tasks, at three times their size. Never asks Things 3.
    static func writeDemo(to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tasks = [
            FocusTask(id: "demo1", title: "Finish the recipe-site search page",
                      notes: "Typing an ingredient should find every recipe that uses it.\nThen try it on a phone.",
                      tagNames: "recipe-site"),
            FocusTask(id: "demo2", title: "Pick photos for the album cover",
                      notes: "Three wide ones, no people.", tagNames: "photo-album"),
            FocusTask(id: "demo3", title: "Water the plants", notes: "The fern needs less than the others."),
        ]
        let promoted = [tasks[1], tasks[0], tasks[2]]
        for (name, order, hot) in [("before", tasks, nil), ("hover", tasks, 1), ("after", promoted, nil)] as [(String, [FocusTask], Int?)] {
            let line = FocusView(frame: NSRect(x: 0, y: 0, width: CFG.width, height: CFG.height))
            line.result = FocusResult(status: .ok, tasks: order)
            try write(line, to: folder.appendingPathComponent("line-\(name).png"), scale: 3)
            let panel = DetailView(frame: .zero)
            panel.frame = NSRect(origin: .zero, size: panel.apply(tasks: order))
            panel.hotIndex = hot
            try write(panel, to: folder.appendingPathComponent("panel-\(name).png"), scale: 3)
        }
    }

    static func write(_ view: NSView, to url: URL, scale: Int? = nil) throws {
        guard let png = try bitmap(of: view, scale: scale).representation(using: .png, properties: [:]) else {
            throw OverlayError.message("could not encode the preview as PNG")
        }
        try png.write(to: url, options: .atomic)
    }
}
