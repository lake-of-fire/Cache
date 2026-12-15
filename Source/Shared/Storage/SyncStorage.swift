import Foundation
import Dispatch

/// Manipulate storage in a "all sync" manner.
/// Block the current queue until the operation completes.
public class SyncStorage<Key: Hashable, Value> {
  public let innerStorage: HybridStorage<Key, Value>
  public let serialQueue: DispatchQueue
  private let serialQueueKey: DispatchSpecificKey<Void>

  public init(
    storage: HybridStorage<Key, Value>,
    serialQueue: DispatchQueue,
    serialQueueKey: DispatchSpecificKey<Void> = DispatchSpecificKey<Void>()
  ) {
    self.innerStorage = storage
    self.serialQueue = serialQueue
    self.serialQueueKey = serialQueueKey
    if serialQueue.getSpecific(key: serialQueueKey) == nil {
      serialQueue.setSpecific(key: serialQueueKey, value: ())
    }
  }

  private func onSerialQueue<T>(_ work: () throws -> T) rethrows -> T {
    if DispatchQueue.getSpecific(key: serialQueueKey) != nil {
      return try work()
    }
    return try serialQueue.sync(execute: work)
  }
}

extension SyncStorage: StorageAware {
  public var allKeys: [Key] {
    onSerialQueue {
      self.innerStorage.allKeys
    }
  }

  public var allObjects: [Value] {
    onSerialQueue {
      self.innerStorage.allObjects
    }
  }

  public func entry(forKey key: Key) throws -> Entry<Value> {
    try onSerialQueue {
      try innerStorage.entry(forKey: key)
    }
  }

  public func removeObject(forKey key: Key) throws {
    try onSerialQueue {
      try self.innerStorage.removeObject(forKey: key)
    }
  }

  public func setObject(_ object: Value, forKey key: Key, expiry: Expiry? = nil) throws {
    try onSerialQueue {
      try innerStorage.setObject(object, forKey: key, expiry: expiry)
    }
  }

  public func removeAll() throws {
    try onSerialQueue {
      try innerStorage.removeAll()
    }
  }

  public func removeExpiredObjects() throws {
    try onSerialQueue {
      try innerStorage.removeExpiredObjects()
    }
  }

  public func removeInMemoryObject(forKey key: Key) throws {
    try onSerialQueue {
      try self.innerStorage.removeInMemoryObject(forKey: key)
    }
  }

}

public extension SyncStorage {
  func transform<U>(transformer: Transformer<U>) -> SyncStorage<Key, U> {
    let storage = SyncStorage<Key, U>(
      storage: innerStorage.transform(transformer: transformer),
      serialQueue: serialQueue,
      serialQueueKey: serialQueueKey
    )

    return storage
  }
}
