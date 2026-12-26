import Foundation

/// Deterministic byte-bounded LRU cache for rendered PDF bitmaps.
public final class BoundedTileCache: @unchecked Sendable {
    private final class Node {
        let key: PDFTileKey
        var value: RenderedBitmap
        var prev: Node?
        var next: Node?

        init(key: PDFTileKey, value: RenderedBitmap) {
            self.key = key
            self.value = value
        }
    }

    private let lock = NSLock()
    private let maxBytes: Int
    private var totalBytes: Int = 0
    private var map: [PDFTileKey: Node] = [:]
    private var head: Node?
    private var tail: Node?

    public init(maxBytes: Int = 192 * 1024 * 1024) {
        self.maxBytes = max(1, maxBytes)
    }

    public var currentBytes: Int {
        lock.withLock { totalBytes }
    }

    public var count: Int {
        lock.withLock { map.count }
    }

    public func get(_ key: PDFTileKey) -> RenderedBitmap? {
        lock.withLock {
            guard let node = map[key] else { return nil }
            moveToFront(node)
            return node.value
        }
    }

    public func set(_ value: RenderedBitmap, for key: PDFTileKey) {
        lock.withLock {
            if let existing = map[key] {
                totalBytes -= existing.value.byteCount
                existing.value = value
                totalBytes += value.byteCount
                moveToFront(existing)
            } else {
                let node = Node(key: key, value: value)
                map[key] = node
                insertAtFront(node)
                totalBytes += value.byteCount
            }
            evictIfNeeded()
        }
    }

    public func removeAll() {
        lock.withLock {
            map.removeAll()
            head = nil
            tail = nil
            totalBytes = 0
        }
    }

    private func insertAtFront(_ node: Node) {
        node.prev = nil
        node.next = head
        head?.prev = node
        head = node
        if tail == nil {
            tail = node
        }
    }

    private func moveToFront(_ node: Node) {
        guard head !== node else { return }
        detach(node)
        insertAtFront(node)
    }

    private func detach(_ node: Node) {
        let prev = node.prev
        let next = node.next
        prev?.next = next
        next?.prev = prev
        if head === node { head = next }
        if tail === node { tail = prev }
        node.prev = nil
        node.next = nil
    }

    private func evictIfNeeded() {
        while totalBytes > maxBytes, let lru = tail {
            detach(lru)
            map.removeValue(forKey: lru.key)
            totalBytes -= lru.value.byteCount
        }
    }
}
