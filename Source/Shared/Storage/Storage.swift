import Foundation
import Dispatch

/// Manage storage. Use memory storage if specified.
/// Synchronous by default. Use `async` for asynchronous operations.
public final class Storage<Key: Hashable, Value> {
  /// Used for sync operations
  private let syncStorage: SyncStorage<Key, Value>
  private let asyncStorage: AsyncStorage<Key, Value>
  private let hybridStorage: HybridStorage<Key, Value>
  private let serialQueue: DispatchQueue
  private let serialQueueKey: DispatchSpecificKey<Void>

  /// Initialize storage with configuration options.
  ///
  /// - Parameters:
  ///   - diskConfig: Configuration for disk storage
  ///   - memoryConfig: Optional. Pass config if you want memory cache
  ///   - fileManager: File manager used by disk storage
  ///   - transformer: Converts values to and from disk data
  /// - Throws: Throw StorageError if any.
  public convenience init(
    diskConfig: DiskConfig,
    memoryConfig: MemoryConfig,
    fileManager: FileManager = .default,
    transformer: Transformer<Value>
  ) throws {
    let disk = try DiskStorage<Key, Value>(config: diskConfig, fileManager: fileManager, transformer: transformer)
    let memory = MemoryStorage<Key, Value>(config: memoryConfig)
    let hybridStorage = HybridStorage(memoryStorage: memory, diskStorage: disk)
    self.init(hybridStorage: hybridStorage)
  }

  /// Initialise with sync and async storages
  ///
  /// - Parameter syncStorage: Synchronous storage
  /// - Paraeter: asyncStorage: Asynchronous storage
  public convenience init(hybridStorage: HybridStorage<Key, Value>) {
    let queue = DispatchQueue(label: "Cache.Storage.SerialQueue")
    let queueKey = DispatchSpecificKey<Void>()
    queue.setSpecific(key: queueKey, value: ())
    self.init(
      hybridStorage: hybridStorage,
      serialQueue: queue,
      serialQueueKey: queueKey
    )
  }

  private init(
    hybridStorage: HybridStorage<Key, Value>,
    serialQueue: DispatchQueue,
    serialQueueKey: DispatchSpecificKey<Void>
  ) {
    self.hybridStorage = hybridStorage
    self.serialQueue = serialQueue
    self.serialQueueKey = serialQueueKey
    if serialQueue.getSpecific(key: serialQueueKey) == nil {
      serialQueue.setSpecific(key: serialQueueKey, value: ())
    }
    self.syncStorage = SyncStorage(
      storage: hybridStorage,
      serialQueue: serialQueue,
      serialQueueKey: serialQueueKey
    )
    self.asyncStorage = AsyncStorage(
      storage: hybridStorage,
      serialQueue: serialQueue
    )
  }

  private static func onSerialQueue<T>(
    _ queue: DispatchQueue,
    key: DispatchSpecificKey<Void>,
    _ work: () throws -> T
  ) rethrows -> T {
    if DispatchQueue.getSpecific(key: key) != nil {
      return try work()
    }
    return try queue.sync(execute: work)
  }

  private func onSerialQueue<T>(_ work: () throws -> T) rethrows -> T {
    try Self.onSerialQueue(serialQueue, key: serialQueueKey, work)
  }

  /// Used for async operations
  public var async: AsyncStorage<Key, Value> {
    asyncStorage
  }
}

extension Storage: StorageAware {
  public func removeInMemoryObject(forKey key: Key) throws {
    try self.syncStorage.removeInMemoryObject(forKey: key)
  }
    
  public var allKeys: [Key] {
    self.syncStorage.allKeys
  }

  public var allObjects: [Value] {
    self.syncStorage.allObjects
  }

  public func entry(forKey key: Key) throws -> Entry<Value> {
    return try self.syncStorage.entry(forKey: key)
  }

  public func removeObject(forKey key: Key) throws {
    try self.syncStorage.removeObject(forKey: key)
  }

  public func setObject(_ object: Value, forKey key: Key, expiry: Expiry? = nil) throws {
    try self.syncStorage.setObject(object, forKey: key, expiry: expiry)
  }

  public func removeAll() throws {
    try self.syncStorage.removeAll()
  }

  public func removeExpiredObjects() throws {
    try self.syncStorage.removeExpiredObjects()
  }
}

public extension Storage {
  func transform<U>(transformer: Transformer<U>) -> Storage<Key, U> {
    return Storage<Key, U>(
      hybridStorage: hybridStorage.transform(transformer: transformer),
      serialQueue: serialQueue,
      serialQueueKey: serialQueueKey
    )
  }
}

extension Storage: StorageObservationRegistry {
  @discardableResult
  public func addStorageObserver<O: AnyObject>(
    _ observer: O,
    closure: @escaping (O, Storage, StorageChange<Key>) -> Void
  ) -> ObservationToken {
    let token = onSerialQueue {
      hybridStorage.addStorageObserver(observer) { [weak self] observer, _, change in
        guard let strongSelf = self else { return }
        closure(observer, strongSelf, change)
      }
    }
    let queue = self.serialQueue
    let queueKey = self.serialQueueKey
    return ObservationToken {
      Storage.onSerialQueue(queue, key: queueKey) {
        token.cancel()
      }
    }
  }

  public func removeAllStorageObservers() {
    onSerialQueue {
      hybridStorage.removeAllStorageObservers()
    }
  }
}

extension Storage: KeyObservationRegistry {
  @discardableResult
  public func addObserver<O: AnyObject>(
    _ observer: O,
    forKey key: Key,
    closure: @escaping (O, Storage, KeyChange<Value>) -> Void
  ) -> ObservationToken {
    let token = onSerialQueue {
      hybridStorage.addObserver(observer, forKey: key) { [weak self] observer, _, change in
        guard let strongSelf = self else { return }
        closure(observer, strongSelf, change)
      }
    }
    let queue = self.serialQueue
    let queueKey = self.serialQueueKey
    return ObservationToken {
      Storage.onSerialQueue(queue, key: queueKey) {
        token.cancel()
      }
    }
  }

  public func removeObserver(forKey key: Key) {
    onSerialQueue {
      hybridStorage.removeObserver(forKey: key)
    }
  }

  public func removeAllKeyObservers() {
    onSerialQueue {
      hybridStorage.removeAllKeyObservers()
    }
  }
}

public extension Storage {
  /// Returns the total size of the DiskStorage of the underlying HybridStorage in bytes.
  var totalDiskStorageSize: Int? {
    return onSerialQueue {
      self.hybridStorage.diskStorage.totalSize
    }
  }
}
