/// A one-entry cache: the value computed for the last key, reused while the key stays equal (#159).
///
/// The key is the whole invalidation rule. Put every input the value is computed from into it, and
/// compute from the key's fields only: then a changed input always means a changed key, and there are
/// no "clear the cache" hooks on each input for the next new input to forget. A key holding the caller's
/// own arrays compares in O(1) while they are unchanged (equal arrays that share storage are equal
/// without comparing elements), so keying on a large list stays cheap.
public struct Memo<Key: Equatable, Value> {
    private var last: (key: Key, value: Value)?

    public init() {}

    /// The value for `key`: the kept one when `key` equals the last key, else `compute()`'s, kept for
    /// the next read.
    public mutating func value(for key: Key, compute: () -> Value) -> Value {
        if let last, last.key == key { return last.value }
        let value = compute()
        last = (key, value)
        return value
    }
}
