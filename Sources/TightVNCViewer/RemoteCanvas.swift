import AppKit
import CoreGraphics
import RFB
import SwiftUI

struct RemoteCanvas: NSViewRepresentable {
    let framebuffer: RFBFramebuffer?
    let snapshot: RFBFramebufferSnapshot?
    let revision: Int
    let viewport: RFBRect?
    let client: RFBClient?
    let cursor: RFBCursor?

    func makeNSView(context: Context) -> RemoteCanvasNSView {
        let view = RemoteCanvasNSView()
        view.wantsLayer = true
        view.client = client
        view.framebuffer = framebuffer
        view.snapshot = snapshot
        view.viewport = viewport
        view.setRemoteCursor(cursor)
        return view
    }

    func updateNSView(_ view: RemoteCanvasNSView, context: Context) {
        view.client = client
        view.snapshot = snapshot
        view.setRemoteCursor(cursor)
        if view.framebuffer !== framebuffer || view.revision != revision || view.viewport != viewport {
            view.framebuffer = framebuffer
            view.revision = revision
            view.viewport = viewport
            view.needsDisplay = true
        }
    }
}

@MainActor
final class RemoteCanvasNSView: NSView {
    var framebuffer: RFBFramebuffer?
    var snapshot: RFBFramebufferSnapshot?
    var revision = 0
    var viewport: RFBRect?
    weak var client: RFBClient?
    private var buttons: RFBButtons = []
    private var remoteCursor: RFBCursor?
    private var displayCursor: NSCursor = .arrow

    override var wantsUpdateLayer: Bool { true }

    override var acceptsFirstResponder: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: displayCursor)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowDidResignKey(_:)), name: NSWindow.didResignKeyNotification, object: window)
        }
        window?.acceptsMouseMovedEvents = true
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { releaseLocalInput() }
        return resigned
    }

    @objc private func windowDidResignKey(_ notification: Notification) {
        _ = notification
        releaseLocalInput()
    }

    private func releaseLocalInput() {
        client?.releaseInput()
        buttons = []
        modifierFlags = []
    }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resizeAspect
        layer?.contentsScale = window?.backingScaleFactor ?? 1
        guard let snapshot, let framebuffer else {
            layer?.contents = nil
            return
        }
        let visible = currentViewport(for: framebuffer)
        if visible == framebuffer.bounds {
            layer?.contents = snapshot.image
        } else {
            layer?.contents = snapshot.image.cropping(to: CGRect(x: visible.x, y: visible.y, width: visible.width, height: visible.height))
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        buttons.insert(.left)
        sendPointer(event)
    }

    override func mouseUp(with event: NSEvent) {
        buttons.remove(.left)
        sendPointer(event)
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        buttons.insert(.right)
        sendPointer(event)
    }

    override func rightMouseUp(with event: NSEvent) {
        buttons.remove(.right)
        sendPointer(event)
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.buttonNumber == 2 { buttons.insert(.middle) }
        sendPointer(event)
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 { buttons.remove(.middle) }
        sendPointer(event)
    }

    override func mouseDragged(with event: NSEvent) { sendPointer(event) }
    override func rightMouseDragged(with event: NSEvent) { sendPointer(event) }
    override func otherMouseDragged(with event: NSEvent) { sendPointer(event) }
    override func mouseMoved(with event: NSEvent) { sendPointer(event) }

    override func scrollWheel(with event: NSEvent) {
        guard let client else { return }
        let point = remotePoint(event)
        let wheel: RFBButtons = event.scrollingDeltaY >= 0 ? .wheelUp : .wheelDown
        client.pointer(x: point.x, y: point.y, buttons: buttons.union(wheel))
        client.pointer(x: point.x, y: point.y, buttons: buttons)
    }

    override func keyDown(with event: NSEvent) {
        guard let client,
              let symbol = RFBKeyMap.keysym(keyCode: event.keyCode, characters: event.charactersIgnoringModifiers) else { return }
        client.key(symbol, down: true, scancode: RFBKeyMap.scancode(keyCode: event.keyCode))
    }

    override func keyUp(with event: NSEvent) {
        guard let client,
              let symbol = RFBKeyMap.keysym(keyCode: event.keyCode, characters: event.charactersIgnoringModifiers) else { return }
        client.key(symbol, down: false, scancode: RFBKeyMap.scancode(keyCode: event.keyCode))
    }

    override func flagsChanged(with event: NSEvent) {
        guard let client else { return }
        let mappings: [(NSEvent.ModifierFlags, UInt32)] = [
            (.shift, 0xFFE1), (.control, 0xFFE3), (.option, 0xFFE9), (.command, 0xFFE7)
        ]
        for (flag, symbol) in mappings where event.modifierFlags.contains(flag) != eventBefore(event, contains: flag) {
            client.key(symbol, down: event.modifierFlags.contains(flag))
        }
        modifierFlags = event.modifierFlags
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "v",
              let text = NSPasteboard.general.string(forType: .string), let client else {
            return super.performKeyEquivalent(with: event)
        }
        client.setClipboard(text)
        client.key(0xFFE3, down: true)
        client.key(0x76, down: true)
        client.key(0x76, down: false)
        client.key(0xFFE3, down: false)
        return true
    }

    private var modifierFlags: NSEvent.ModifierFlags = []

    private func eventBefore(_ event: NSEvent, contains flag: NSEvent.ModifierFlags) -> Bool {
        _ = event
        return modifierFlags.contains(flag)
    }

    private func sendPointer(_ event: NSEvent) {
        let point = remotePoint(event)
        client?.pointer(x: point.x, y: point.y, buttons: buttons)
    }

    private func remotePoint(_ event: NSEvent) -> (x: Int, y: Int) {
        guard let framebuffer else { return (0, 0) }
        let visible = currentViewport(for: framebuffer)
        let point = convert(event.locationInWindow, from: nil)
        let rect = fittedRect(imageWidth: CGFloat(visible.width), imageHeight: CGFloat(visible.height))
        guard rect.width > 0, rect.height > 0 else { return (0, 0) }
        let x = visible.x + Int((point.x - rect.minX) / rect.width * CGFloat(visible.width))
        let y = visible.y + Int((rect.maxY - point.y) / rect.height * CGFloat(visible.height))
        return (min(max(x, 0), framebuffer.width - 1), min(max(y, 0), framebuffer.height - 1))
    }

    private func currentViewport(for framebuffer: RFBFramebuffer) -> RFBRect {
        let visible = (viewport ?? framebuffer.bounds).intersection(framebuffer.bounds)
        return visible.isEmpty ? framebuffer.bounds : visible
    }

    private func fittedRect(imageWidth: CGFloat, imageHeight: CGFloat) -> CGRect {
        guard imageWidth > 0, imageHeight > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / imageWidth, bounds.height / imageHeight)
        let size = CGSize(width: imageWidth * scale, height: imageHeight * scale)
        return CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
    }

    func setRemoteCursor(_ cursor: RFBCursor?) {
        guard remoteCursor != cursor else { return }
        remoteCursor = cursor
        if let cursor, let image = Self.makeCursorImage(cursor),
           (0..<cursor.width).contains(cursor.hotspotX), (0..<cursor.height).contains(cursor.hotspotY) {
            let cursorImage = NSImage(cgImage: image, size: NSSize(width: cursor.width, height: cursor.height))
            displayCursor = NSCursor(image: cursorImage, hotSpot: NSPoint(x: cursor.hotspotX, y: cursor.hotspotY))
        } else {
            displayCursor = .arrow
        }
        window?.invalidateCursorRects(for: self)
    }

    private static func makeCursorImage(_ cursor: RFBCursor) -> CGImage? {
        guard cursor.width > 0, cursor.height > 0,
              cursor.pixels.count == cursor.width * cursor.height * 4,
              let provider = CGDataProvider(data: Data(cursor.pixels) as CFData) else { return nil }
        let format = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
        return CGImage(
            width: cursor.width,
            height: cursor.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: cursor.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: format,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}
