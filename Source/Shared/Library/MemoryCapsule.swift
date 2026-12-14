import Foundation

/// Helper class to hold cached instance and expiry date.
/// Used in memory storage to work with NSCache.
class MemoryCapsule: NSObject {
  /// Object to be cached
  let object: Any
  /// Expiration date
  let expiry: Expiry
  /// Storage key associated with this entry for eviction callbacks
  let key: Any?
  /// Unique entry identity so evicting a replaced capsule cannot remove a newer key entry
  let token: UUID

  /**
   Creates a new instance of Capsule.
   - Parameter value: Object to be cached
   - Parameter expiry: Expiration date
   - Parameter key: Storage key associated with this entry
   - Parameter token: Entry token identifying this specific cached capsule
   */
  init(value: Any, expiry: Expiry, key: Any? = nil, token: UUID = UUID()) {
    self.object = value
    self.expiry = expiry
    self.key = key
    self.token = token
  }
}
