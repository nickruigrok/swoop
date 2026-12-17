/// Maps native nodes to opaque scoped IDs.
///
/// IDs are non-zero, start from a per-service counter and are never reused,
/// even after ``reset()`` or eviction, so a stale ID can never name a different
/// element. The same node always receives the same ID while it is retained.
/// Capacity is bounded; evicted IDs stop resolving and fail closed.
struct ElementRegistry<Node: Hashable> {
    private var nextID: UInt64 = 1
    private var idsByNode: [Node: UInt64] = [:]
    private var nodesByID: [UInt64: Node] = [:]
    private var order: [UInt64] = []
    private var orderStart = 0
    let capacity: Int

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    var count: Int { nodesByID.count }

    /// A fresh ID that names no node (for example the "focus outside scope" placeholder).
    mutating func mint() -> UInt64 {
        defer { nextID += 1 }
        return nextID
    }

    mutating func id(for node: Node) -> UInt64 {
        if let id = idsByNode[node] { return id }
        let id = mint()
        idsByNode[node] = id
        nodesByID[id] = node
        order.append(id)
        evictIfNeeded()
        return id
    }

    func existingID(for node: Node) -> UInt64? { idsByNode[node] }

    func node(for id: UInt64) -> Node? { nodesByID[id] }

    /// Forgets every node. The counter keeps increasing.
    mutating func reset() {
        idsByNode.removeAll()
        nodesByID.removeAll()
        order.removeAll()
        orderStart = 0
    }

    private mutating func evictIfNeeded() {
        while nodesByID.count > capacity, orderStart < order.count {
            let oldest = order[orderStart]
            orderStart += 1
            if let node = nodesByID.removeValue(forKey: oldest) { idsByNode.removeValue(forKey: node) }
        }
        if orderStart > 1024, orderStart * 2 > order.count {
            order.removeFirst(orderStart)
            orderStart = 0
        }
    }
}
