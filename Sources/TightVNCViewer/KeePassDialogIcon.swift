import AppKit

@MainActor
enum KeePassDialogIcon {
    // NSAlert scales its icon into a small square. Draw the transfer header
    // separately so both icons can use the full width of the dialog.
    static func install(on alert: NSAlert, exporting: Bool) {
        alert.icon = NSImage(size: NSSize(width: 64, height: 64))
        alert.layout()
        guard let content = alert.window.contentView else { return }
        let header = TransferHeader(frame: NSRect(x: 22, y: content.bounds.height - 76,
                                                   width: max(0, content.bounds.width - 44), height: 56),
                                    exporting: exporting)
        header.autoresizingMask = [.width, .minYMargin]
        content.addSubview(header)
    }

    private final class TransferHeader: NSView {
        private let exporting: Bool

        init(frame: NSRect, exporting: Bool) {
            self.exporting = exporting
            super.init(frame: frame)
        }

        required init?(coder: NSCoder) { nil }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            let size: CGFloat = 52
            NSApp.applicationIconImage?.draw(in: NSRect(x: 0, y: 2, width: size, height: size))
            drawKeePass(in: NSRect(x: bounds.width - size, y: 2, width: size, height: size))

            let midpoint = bounds.midX
            let left = midpoint - 20
            let right = midpoint + 20
            let tip = exporting ? right : left
            let tail = exporting ? left : right
            let arrow = NSBezierPath()
            arrow.lineWidth = 2.5
            arrow.lineCapStyle = .round
            arrow.lineJoinStyle = .round
            arrow.move(to: NSPoint(x: tail, y: bounds.midY))
            arrow.line(to: NSPoint(x: tip, y: bounds.midY))
            let wing = exporting ? tip - 8 : tip + 8
            arrow.move(to: NSPoint(x: wing, y: bounds.midY + 7))
            arrow.line(to: NSPoint(x: tip, y: bounds.midY))
            arrow.line(to: NSPoint(x: wing, y: bounds.midY - 7))
            NSColor.secondaryLabelColor.setStroke()
            arrow.stroke()
        }

        private func drawKeePass(in rect: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            context.saveGState()
            defer { context.restoreGState() }
            context.translateBy(x: rect.minX, y: rect.minY)
            context.scaleBy(x: rect.width / 48, y: rect.height / 48)
            let badge = NSBezierPath(ovalIn: NSRect(x: 1, y: 1, width: 46, height: 46))
            NSGradient(starting: NSColor(calibratedRed: 0.83, green: 0.89, blue: 1, alpha: 1),
                       ending: NSColor(calibratedRed: 0.28, green: 0.43, blue: 0.88, alpha: 1))?.draw(in: badge, angle: -45)
            NSColor.black.setStroke()
            badge.lineWidth = 2.2
            badge.stroke()
            let shackle = NSBezierPath()
            shackle.lineWidth = 4.5
            shackle.move(to: NSPoint(x: 15, y: 24))
            shackle.line(to: NSPoint(x: 15, y: 29))
            shackle.curve(to: NSPoint(x: 33, y: 29), controlPoint1: NSPoint(x: 15, y: 41), controlPoint2: NSPoint(x: 33, y: 41))
            shackle.line(to: NSPoint(x: 33, y: 24))
            shackle.stroke()
            NSColor.black.setFill()
            NSBezierPath(roundedRect: NSRect(x: 11, y: 11, width: 26, height: 15), xRadius: 1, yRadius: 1).fill()
            NSColor(calibratedWhite: 0.85, alpha: 1).setFill()
            NSBezierPath(rect: NSRect(x: 22, y: 15, width: 4, height: 7)).fill()
        }
    }
}
