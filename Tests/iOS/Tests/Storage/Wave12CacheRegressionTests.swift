import CommonCrypto
import Foundation
import XCTest
@testable import Cache

final class Wave12CacheRegressionTests: XCTestCase {
  func testC1LiteralKeyModeRejectsCombiningMarkSlashAndBackslashTraversal() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("cache-wave12-c1-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let disk = try DiskStorage<String, Data>(
      config: DiskConfig(name: "Named", directory: root, keysAsFilenames: true),
      transformer: TransformerFactory.forData()
    )
    let cacheDir = URL(fileURLWithPath: disk.path, isDirectory: true).standardizedFileURL
    let traversalKeys = [
      "..\u{002F}\u{0301}outside.bin",
      "a\u{005C}\u{0301}b",
      "sub\u{002F}\u{0301}file",
      "..\u{002F}\u{034F}escape",
    ]

    for key in traversalKeys {
      let fileURL = URL(fileURLWithPath: disk.makeFilePath(for: key))
      XCTAssertEqual(fileURL.deletingLastPathComponent().standardizedFileURL, cacheDir, key)
      let payload = Data("payload-\(key)".utf8)
      try disk.setObject(payload, forKey: key)
      XCTAssertEqual(try disk.object(forKey: key), payload)
    }

    // Safe literal key still uses its literal filename.
    XCTAssertEqual(URL(fileURLWithPath: disk.makeFilePath(for: "safe-key.bin")).lastPathComponent, "safe-key.bin")
  }

  func testC2InvalidJSONObjectsThrowInsteadOfRaisingObjCException() throws {
    let invalidDict: JSONDictionary = ["bad": Double.nan]
    XCTAssertThrowsError(try JSONEncoder().encode(JSONDictionaryWrapper(jsonDictionary: invalidDict)))

    let invalidArray: JSONArray = [["date": Date()]]
    XCTAssertThrowsError(try JSONEncoder().encode(JSONArrayWrapper(jsonArray: invalidArray)))

    XCTAssertThrowsError(try JSONDecoder.decode(["age": Double.infinity], to: User.self))

    // Valid JSON objects still round-trip properly.
    let validDict: JSONDictionary = ["first_name": "Ada", "last_name": "Lovelace"]
    let encodedDict = try JSONEncoder().encode(JSONDictionaryWrapper(jsonDictionary: validDict))
    let decodedDict = try JSONDecoder().decode(JSONDictionaryWrapper.self, from: encodedDict)
    XCTAssertEqual(decodedDict.jsonDictionary["first_name"] as? String, "Ada")

    let decodedUser = try JSONDecoder.decode(validDict, to: User.self)
    XCTAssertEqual(decodedUser.firstName, "Ada")
    XCTAssertEqual(decodedUser.lastName, "Lovelace")
  }

  func testC3ConcurrentFirstAccessToStorageAsync() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("cache-wave12-c3-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let storage = try Storage<String, Data>(
      diskConfig: DiskConfig(name: "AsyncRace", directory: dir),
      memoryConfig: MemoryConfig(),
      transformer: TransformerFactory.forData()
    )

    let group = DispatchGroup()
    let lock = NSLock()
    var firstError: Error?

    DispatchQueue.concurrentPerform(iterations: 32) { i in
      group.enter()
      storage.async.setObject(Data([UInt8(i & 0xFF)]), forKey: "k-\(i)") { result in
        if case .failure(let error) = result {
          lock.lock()
          if firstError == nil { firstError = error }
          lock.unlock()
        }
        group.leave()
      }
    }

    XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
    XCTAssertNil(firstError)
    for i in 0..<32 {
      XCTAssertEqual(try storage.object(forKey: "k-\(i)"), Data([UInt8(i & 0xFF)]))
    }
  }

  func testC4MemoryMappedChecksumSinglePassRejectsReplacedFileAndHandlesEmptyAndFromData() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("cache-wave12-c4-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    // 0-byte file hashes cleanly via fromData and fromFile.
    let emptySHA1 = "da39a3ee5e6b4b0d3255bfef95601890afd80709"
    let emptyTransformer = TransformerFactory.forMemoryMappedFileWithChecksum(
      expectedChecksum: emptySHA1,
      toData: { $0 },
      fromData: { $0 }
    )
    XCTAssertEqual(try emptyTransformer.fromData(Data()), Data())
    do {
      _ = try emptyTransformer.fromData(Data([0x01]))
      XCTFail("Expected checksum mismatch error")
    } catch let error as NSError {
      XCTAssertEqual(error.domain, "TransformerFactory")
      XCTAssertEqual(error.code, 5)
    }

    let emptyDisk = try DiskStorage<String, Data>(
      config: DiskConfig(name: "EmptyChecksum", directory: dir),
      transformer: emptyTransformer
    )
    try emptyDisk.setObject(Data(), forKey: "empty")
    XCTAssertEqual(try emptyDisk.object(forKey: "empty"), Data())

    // Concurrent atomic overwrite must never decode mismatched bytes.
    let validPayload = Data(repeating: 0x41, count: 1024 * 1024)
    let corruptPayload = Data(repeating: 0xFF, count: 1024 * 1024)
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
    validPayload.withUnsafeBytes { buffer in
      _ = CC_SHA1(buffer.baseAddress, CC_LONG(buffer.count), &digest)
    }
    let expectedHex = digest.map { String(format: "%02x", $0) }.joined()

    let mismatchLock = NSLock()
    var sawCorruptPayload = false

    let transformer = TransformerFactory.forMemoryMappedFileWithChecksum(
      expectedChecksum: expectedHex,
      toData: { $0 },
      fromData: { data -> Data in
        if data != validPayload {
          mismatchLock.lock()
          sawCorruptPayload = true
          mismatchLock.unlock()
        }
        return data
      }
    )
    let disk = try DiskStorage<String, Data>(
      config: DiskConfig(name: "TOCTOU", directory: dir),
      transformer: transformer
    )
    let fileURL = URL(fileURLWithPath: disk.makeFilePath(for: "entry"))
    try disk.setObject(validPayload, forKey: "entry")

    let stopLock = NSLock()
    var shouldStop = false
    let writerDone = expectation(description: "writer finished")
    DispatchQueue.global().async {
      var flip = false
      while true {
        stopLock.lock()
        let done = shouldStop
        stopLock.unlock()
        if done { break }
        flip.toggle()
        try? (flip ? corruptPayload : validPayload).write(to: fileURL, options: .atomic)
      }
      writerDone.fulfill()
    }

    for _ in 0..<150 {
      _ = try? disk.object(forKey: "entry")
    }

    stopLock.lock()
    shouldStop = true
    stopLock.unlock()
    wait(for: [writerDone], timeout: 5)

    mismatchLock.lock()
    let corrupted = sawCorruptPayload
    mismatchLock.unlock()
    XCTAssertFalse(corrupted, "fromData received unverified replacement bytes")
  }

  func testC5RemoveExpiredObjectsNotifiesKeyObserverOnlyWhenEntryGoneFromDiskAndMemory() throws {
    // (a) Disk budget eviction + expired memory in a single sweep -> single .remove
    do {
      let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("cache-wave12-c5a-\(UUID().uuidString)", isDirectory: true)
      defer { try? FileManager.default.removeItem(at: dir) }
      let disk = try DiskStorage<String, Data>(
        config: DiskConfig(name: "BudgetAndMemExpiry", expiry: .never, maxSize: 1, directory: dir),
        transformer: TransformerFactory.forData()
      )
      let memory = MemoryStorage<String, Data>(config: MemoryConfig(expiry: .date(.distantPast)))
      let cache = HybridStorage(memoryStorage: memory, diskStorage: disk)

      try cache.setObject(Data(repeating: 0xAB, count: 64 * 1024), forKey: "key")
      var keyChanges = [KeyChange<Data>]()
      let token = cache.addObserver(self, forKey: "key") { _, _, change in
        keyChanges.append(change)
      }
      defer { token.cancel() }

      try cache.removeExpiredObjects()

      XCTAssertFalse(cache.objectExists(forKey: "key"))
      XCTAssertEqual(keyChanges, [.remove])
    }

    // (b) Expired memory with surviving valid disk file -> NO .remove
    do {
      let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("cache-wave12-c5b-\(UUID().uuidString)", isDirectory: true)
      defer { try? FileManager.default.removeItem(at: dir) }
      let disk = try DiskStorage<String, Data>(
        config: DiskConfig(name: "SurvivingDisk", expiry: .never, directory: dir),
        transformer: TransformerFactory.forData()
      )
      let memory = MemoryStorage<String, Data>(config: MemoryConfig(expiry: .date(.distantPast)))
      let cache = HybridStorage(memoryStorage: memory, diskStorage: disk)

      let payload = Data("still-on-disk".utf8)
      try cache.setObject(payload, forKey: "key")
      var keyChanges = [KeyChange<Data>]()
      let token = cache.addObserver(self, forKey: "key") { _, _, change in
        keyChanges.append(change)
      }
      defer { token.cancel() }

      try cache.removeExpiredObjects()

      XCTAssertTrue(keyChanges.isEmpty)
      XCTAssertFalse(memory.objectExists(forKey: "key"))
      XCTAssertEqual(try cache.object(forKey: "key"), payload)
    }

    // (c) Two sweeps: disk evicted first while memory warm, then memory expires -> single .remove
    do {
      let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("cache-wave12-c5c-\(UUID().uuidString)", isDirectory: true)
      defer { try? FileManager.default.removeItem(at: dir) }
      let disk = try DiskStorage<String, Data>(
        config: DiskConfig(name: "TwoSweep", expiry: .never, maxSize: 1, directory: dir),
        transformer: TransformerFactory.forData()
      )
      let memory = MemoryStorage<String, Data>(config: MemoryConfig(expiry: .never))
      let cache = HybridStorage(memoryStorage: memory, diskStorage: disk)

      try cache.setObject(
        Data(repeating: 0xCD, count: 64 * 1024),
        forKey: "key",
        expiry: .seconds(0.25)
      )
      var keyChanges = [KeyChange<Data>]()
      let token = cache.addObserver(self, forKey: "key") { _, _, change in
        keyChanges.append(change)
      }
      defer { token.cancel() }

      // Sweep 1: disk budget evicts file, memory is still warm.
      try cache.removeExpiredObjects()
      XCTAssertTrue(keyChanges.isEmpty)
      XCTAssertTrue(memory.objectExists(forKey: "key"))

      // Sweep 2: after memory expires, key is now gone everywhere -> single .remove.
      Thread.sleep(forTimeInterval: 0.35)
      try cache.removeExpiredObjects()
      XCTAssertFalse(cache.objectExists(forKey: "key"))
      XCTAssertEqual(keyChanges, [.remove])
    }
  }

  func testC6FailedSetObjectWithKeyObserverDoesNotPromoteColdEntryOrEvictWarmMemory() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("cache-wave12-c6-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let transformer = Transformer<Data>(
      toData: { value in
        guard value != Data("rejected".utf8) else { throw StorageError.transformerFail }
        return value
      },
      fromData: { $0 }
    )
    let disk = try DiskStorage<String, Data>(
      config: DiskConfig(name: "NoPromoteOnFail", directory: dir),
      transformer: transformer
    )
    let memory = MemoryStorage<String, Data>(config: MemoryConfig(countLimit: 1))
    let cache = HybridStorage(memoryStorage: memory, diskStorage: disk)

    // "cold" lives only on disk; "warm" occupies the single memory slot.
    try disk.setObject(Data("old-cold".utf8), forKey: "cold")
    try cache.setObject(Data("keep-warm".utf8), forKey: "warm")
    XCTAssertFalse(memory.objectExists(forKey: "cold"))
    XCTAssertTrue(memory.objectExists(forKey: "warm"))

    var observedChanges = [KeyChange<Data>]()
    let token = cache.addObserver(self, forKey: "cold") { _, _, change in
      observedChanges.append(change)
    }
    defer { token.cancel() }

    XCTAssertThrowsError(try cache.setObject(Data("rejected".utf8), forKey: "cold"))

    XCTAssertFalse(memory.objectExists(forKey: "cold"))
    XCTAssertTrue(memory.objectExists(forKey: "warm"))
    XCTAssertTrue(observedChanges.isEmpty)

    // Successful overwrite still delivers .edit(before:after:) with the cold disk value.
    try cache.setObject(Data("new-cold".utf8), forKey: "cold")
    XCTAssertEqual(observedChanges, [.edit(before: Data("old-cold".utf8), after: Data("new-cold".utf8))])
  }
}
