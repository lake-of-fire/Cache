import Foundation

private final class MemoryCacheDelegate: NSObject, NSCacheDelegate {
  private let onEvict: (MemoryCapsule) -> Void

  init(onEvict: @escaping (MemoryCapsule) -> Void) {
    self.onEvict = onEvict
    super.init()
  }

  func cache(_ cache: NSCache<AnyObject, AnyObject>, willEvictObject obj: Any) {
    guard let capsule = obj as? MemoryCapsule else { return }
    onEvict(capsule)
  }
}

public class MemoryStorage<Key: Hashable, Value>: StorageAware {
  final class WrappedKey: NSObject {
    let key: Key

    init(_ key: Key) { self.key = key }

    override var hash: Int { return key.hashValue }

    override func isEqual(_ object: Any?) -> Bool {
      guard let value = object as? WrappedKey else {
        return false
      }

      return value.key == key
    }
  }

  fileprivate let cache = NSCache<WrappedKey, MemoryCapsule>()
  private let mutationLock = NSLock()
  private let keysLock = NSLock()
  // Memory cache keys mapped to the active capsule token
  fileprivate var keyTokens = [Key: UUID]()
  private var cacheDelegate: MemoryCacheDelegate?
  /// Configuration
  fileprivate let config: MemoryConfig
  #if DEBUG
  internal var beforeExpiredRemovalForTesting: ((Key) -> Void)?
  #endif

  public init(config: MemoryConfig) {
    self.config = config
    self.cache.countLimit = Int(min(config.countLimit, UInt(Int.max)))
    self.cache.totalCostLimit = Int(min(config.totalCostLimit, UInt(Int.max)))
    let delegate = MemoryCacheDelegate { [weak self] capsule in
      guard let self, let key = capsule.key as? Key else { return }
      self.handleEvictedCapsule(token: capsule.token, forKey: key)
    }
    self.cacheDelegate = delegate
    self.cache.delegate = delegate
  }

  deinit {
    cache.delegate = nil
  }

  fileprivate func withMutationLock<T>(_ work: () -> T) -> T {
    mutationLock.lock()
    defer { mutationLock.unlock() }
    return work()
  }

  fileprivate func withKeysLock<T>(_ work: () -> T) -> T {
    keysLock.lock()
    defer { keysLock.unlock() }
    return work()
  }

  private func handleEvictedCapsule(token: UUID, forKey key: Key) {
    withKeysLock {
      if keyTokens[key] == token {
        keyTokens.removeValue(forKey: key)
      }
    }
  }

  @discardableResult
  private func removeObjectIfTokenMatches(_ token: UUID, forKey key: Key) -> Bool {
    withMutationLock {
      let shouldRemove = withKeysLock { () -> Bool in
        guard keyTokens[key] == token else { return false }
        keyTokens.removeValue(forKey: key)
        return true
      }
      if shouldRemove {
        cache.removeObject(forKey: WrappedKey(key))
      }
      return shouldRemove
    }
  }

  private func pruneMissingEntryIfTokenMatches(_ token: UUID, forKey key: Key) {
    withMutationLock {
      guard cache.object(forKey: WrappedKey(key)) == nil else { return }
      handleEvictedCapsule(token: token, forKey: key)
    }
  }
}

extension MemoryStorage {
  public var allKeys: [Key] {
    withKeysLock { Array(keyTokens.keys) }
  }

  public var allObjects: [Value] {
    allKeys.compactMap { try? object(forKey: $0) }
  }

  public func setObject(_ object: Value, forKey key: Key, expiry: Expiry? = nil) {
    let token = UUID()
    let capsule = MemoryCapsule(
      value: object,
      expiry: .date(expiry?.date ?? config.expiry.date),
      key: key,
      token: token
    )
    withMutationLock {
      withKeysLock {
        keyTokens[key] = token
      }
      cache.setObject(capsule, forKey: WrappedKey(key))
    }
  }

  public func removeAll() {
    withMutationLock {
      withKeysLock {
        keyTokens.removeAll()
      }
      cache.removeAllObjects()
    }
  }

  public func removeExpiredObjects() {
    _ = removeExpiredObjectsReturningKeys()
  }

  internal func removeExpiredObjectsReturningKeys() -> [Key] {
    let snapshot = withKeysLock { Array(keyTokens) }
    var removedKeys = [Key]()
    for (key, token) in snapshot {
      guard let capsule = cache.object(forKey: WrappedKey(key)) else {
        pruneMissingEntryIfTokenMatches(token, forKey: key)
        continue
      }
      if capsule.expiry.isExpired {
        #if DEBUG
        beforeExpiredRemovalForTesting?(key)
        #endif
        if removeObjectIfTokenMatches(capsule.token, forKey: key) {
          removedKeys.append(key)
        }
      }
    }
    return removedKeys
  }

  public func removeObjectIfExpired(forKey key: Key) {
    let expectedToken = withKeysLock { keyTokens[key] }
    guard let capsule = cache.object(forKey: WrappedKey(key)) else {
      if let expectedToken {
        pruneMissingEntryIfTokenMatches(expectedToken, forKey: key)
      }
      return
    }
    if capsule.expiry.isExpired {
      #if DEBUG
      beforeExpiredRemovalForTesting?(key)
      #endif
      removeObjectIfTokenMatches(capsule.token, forKey: key)
    }
  }

  public func removeObject(forKey key: Key) {
    withMutationLock {
      withKeysLock {
        keyTokens.removeValue(forKey: key)
      }
      cache.removeObject(forKey: WrappedKey(key))
    }
  }
    
  public func removeInMemoryObject(forKey key: Key) throws {
    withMutationLock {
      withKeysLock {
        keyTokens.removeValue(forKey: key)
      }
      cache.removeObject(forKey: WrappedKey(key))
    }
  }

  public func entry(forKey key: Key) throws -> Entry<Value> {
    guard let capsule = cache.object(forKey: WrappedKey(key)) else {
      throw StorageError.notFound
    }

    guard let object = capsule.object as? Value else {
      throw StorageError.typeNotMatch
    }

    return Entry(object: object, expiry: capsule.expiry)
  }
}

public extension MemoryStorage {
  func transform<U>() -> MemoryStorage<Key, U> {
    let storage = MemoryStorage<Key, U>(config: config)
    return storage
  }
}
