import XCTest
@testable import Cache

final class DiskStorageTests: XCTestCase {
  private let key = "youknownothing"
  private let testObject = User(firstName: "John", lastName: "Snow")
  private let fileManager = FileManager()
  private var storage: DiskStorage<String, User>!
  private let config = DiskConfig(name: "Floppy")

  override func setUp() {
    super.setUp()
    storage = try! DiskStorage<String, User>(config: config, transformer: TransformerFactory.forCodable(ofType: User.self))
  }

  override func tearDown() {
    try? storage.removeAll()
    super.tearDown()
  }

  func testSetObjectRejectsDirectoryAtCacheFilePath() throws {
    let directory = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fileManager.removeItem(at: directory) }
    let disk = try DiskStorage<String, Data>(
      config: DiskConfig(name: "WriteFailure", directory: directory),
      transformer: TransformerFactory.forData()
    )
    let destination = URL(fileURLWithPath: disk.makeFilePath(for: "entry"))
    try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
    let sentinel = destination.appendingPathComponent("keep")
    try Data("existing directory".utf8).write(to: sentinel)

    XCTAssertThrowsError(try disk.setObject(Data("replacement".utf8), forKey: "entry"))
    XCTAssertEqual(try Data(contentsOf: sentinel), Data("existing directory".utf8))
  }

  func testSuccessfulAtomicReplacementPreservesDataAndExpiry() throws {
    let directory = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fileManager.removeItem(at: directory) }
    let disk = try DiskStorage<String, Data>(
      config: DiskConfig(name: "Replacement", directory: directory),
      transformer: TransformerFactory.forData()
    )
    let original = Data(repeating: 0x41, count: 4096)
    let replacement = Data("new".utf8)
    let expiry = Date(timeIntervalSince1970: 2_000_000_000)
    try disk.setObject(original, forKey: "entry")
    try disk.setObject(replacement, forKey: "entry", expiry: .date(expiry))

    let reopened = try DiskStorage<String, Data>(
      config: DiskConfig(name: "Replacement", directory: directory),
      transformer: TransformerFactory.forData()
    )
    let entry = try reopened.entry(forKey: "entry")
    XCTAssertEqual(entry.object, replacement)
    XCTAssertEqual(entry.expiry.date.timeIntervalSince1970, expiry.timeIntervalSince1970, accuracy: 0.001)
  }

  func testInit() {
    // Test that it creates cache directory
    let fileExist = fileManager.fileExists(atPath: storage.path)
    XCTAssertTrue(fileExist)

    // Test that it returns the default maximum size of a cache
    XCTAssertEqual(config.maxSize, 0)
  }

  /// Test that it returns the correct path
  func testDefaultPath() {
    let paths = NSSearchPathForDirectoriesInDomains(
      .cachesDirectory, FileManager.SearchPathDomainMask.userDomainMask, true
    )
    let path = "\(paths.first!)/\(config.name.capitalized)"
    XCTAssertEqual(storage.path, path)
  }

  /// Test that it returns the correct path
  func testCustomPath() throws {
    let url = try fileManager.url(
      for: .applicationSupportDirectory,
      in: .userDomainMask,
      appropriateFor: nil,
      create: true
    )

    let customConfig = DiskConfig(name: "SSD", directory: url)

    storage = try DiskStorage<String, User>(config: customConfig, transformer: TransformerFactory.forCodable(ofType: User.self))

    XCTAssertEqual(
      storage.path,
      url.appendingPathComponent("SSD", isDirectory: true).path
    )
  }

  /// Test that it sets attributes
  func testSetDirectoryAttributes() throws {
    try storage.setObject(testObject, forKey: key)
    try storage.setDirectoryAttributes([FileAttributeKey.immutable: true])
    let attributes = try fileManager.attributesOfItem(atPath: storage.path)

    XCTAssertTrue(attributes[FileAttributeKey.immutable] as? Bool == true)
    try storage.setDirectoryAttributes([FileAttributeKey.immutable: false])
  }

  /// Test that it saves an object
  func testsetObject() throws {
    try storage.setObject(testObject, forKey: key)
    let fileExist = fileManager.fileExists(atPath: storage.makeFilePath(for: key))
    XCTAssertTrue(fileExist)
  }

  /// Test that
  func testCacheEntry() throws {
    // Returns nil if entry doesn't exist
    var entry: Entry<User>?
    do {
      entry = try storage.entry(forKey: key)
    } catch {}
    XCTAssertNil(entry)

    // Returns entry if object exists
    try storage.setObject(testObject, forKey: key)
    entry = try storage.entry(forKey: key)
    let attributes = try fileManager.attributesOfItem(atPath: storage.makeFilePath(for: key))
    let expiry = Expiry.date(attributes[FileAttributeKey.modificationDate] as! Date)

    XCTAssertEqual(entry?.object.firstName, testObject.firstName)
    XCTAssertEqual(entry?.object.lastName, testObject.lastName)
    XCTAssertEqual(entry?.expiry.date, expiry.date)
  }

  func testCacheEntryPath() throws {
    let key = "test.mp4"
    try storage.setObject(testObject, forKey: key)
    let entry = try storage.entry(forKey: key)
    let filePath = storage.makeFilePath(for: key)

    XCTAssertEqual(entry.filePath, filePath)
  }

  /// Test that it resolves cached object
  func testSetObject() throws {
    try storage.setObject(testObject, forKey: key)
    let cachedObject: User? = try storage.object(forKey: key)

    XCTAssertEqual(cachedObject?.firstName, testObject.firstName)
    XCTAssertEqual(cachedObject?.lastName, testObject.lastName)
  }

  /// Test that it removes cached object
  func testRemoveObject() throws {
    try storage.setObject(testObject, forKey: key)
    try storage.removeObject(forKey: key)
    let fileExist = fileManager.fileExists(atPath: storage.makeFilePath(for: key))
    XCTAssertFalse(fileExist)
  }

  /// Test that it removes expired object
  func testRemoveObjectIfExpiredWhenExpired() throws {
    let expiry: Expiry = .date(Date().addingTimeInterval(-100000))
    try storage.setObject(testObject, forKey: key, expiry: expiry)
    try storage.removeObjectIfExpired(forKey: key)
    var cachedObject: User?
    do {
      cachedObject = try storage.object(forKey: key)
    } catch {}

    XCTAssertNil(cachedObject)
  }

  /// Test that it doesn't remove not expired object
  func testRemoveObjectIfExpiredWhenNotExpired() throws {
    try storage.setObject(testObject, forKey: key)
    try storage.removeObjectIfExpired(forKey: key)
    let cachedObject: User? = try storage.object(forKey: key)
    XCTAssertNotNil(cachedObject)
  }
  
  /// Test expired object
  func testExpiredObject() throws {
    try storage.setObject(testObject, forKey: key, expiry: .seconds(0.9))
    XCTAssertFalse(try! storage.isExpiredObject(forKey: key))
    sleep(1)
    XCTAssertTrue(try! storage.isExpiredObject(forKey: key))
  }

  /// Test that it clears cache directory
  func testClear() throws {
    try given("create some files inside folder so that it is not empty") {
      try storage.setObject(testObject, forKey: key)
    }

    when("call removeAll to remove the whole the folder") {
      do {
        try storage.removeAll()
      } catch {
        XCTFail(error.localizedDescription)
      }
    }

    then("the folder should exist") {
      let fileExist = fileManager.fileExists(atPath: storage.path)
      XCTAssertTrue(fileExist)
    }

    then("the folder should be empty") {
      let contents = try? fileManager.contentsOfDirectory(atPath: storage.path)
      XCTAssertEqual(contents?.count, 0)
    }
}

  /// Test that it clears cache files, but keeps root directory
  func testCreateDirectory() {
    do {
      try storage.removeAll()
      XCTAssertTrue(fileManager.fileExists(atPath: storage.path))
      let contents = try? fileManager.contentsOfDirectory(atPath: storage.path)
      XCTAssertEqual(contents?.count, 0)
    } catch {
      XCTFail(error.localizedDescription)
    }
  }

  /// Test that it removes expired objects
  func testClearExpired() throws {
    let expiry1: Expiry = .date(Date().addingTimeInterval(-100000))
    let expiry2: Expiry = .date(Date().addingTimeInterval(100000))
    let key1 = "item1"
    let key2 = "item2"
    try storage.setObject(testObject, forKey: key1, expiry: expiry1)
    try storage.setObject(testObject, forKey: key2, expiry: expiry2)
    try storage.removeExpiredObjects()
    var object1: User?
    let object2 = try storage.object(forKey: key2)

    do {
      object1 = try storage.object(forKey: key1)
    } catch {}

    XCTAssertNil(object1)
    XCTAssertNotNil(object2)
  }

  /// Test that it returns a correct file name
  func testMakeFileName() {
    XCTAssertEqual(storage.makeFileName(for: key), MD5(key))
    XCTAssertEqual(storage.makeFileName(for: "test.mp4"), "\(MD5("test.mp4")).mp4")
  }

  /// Test that it returns a correct file path
  func testMakeFilePath() {
    let filePath = "\(storage.path)/\(storage.makeFileName(for: key))"
    XCTAssertEqual(storage.makeFilePath(for: key), filePath)
  }

  func testLiteralKeyModeCannotEscapeItsCacheDirectory() throws {
    let root = fileManager.temporaryDirectory
      .appendingPathComponent("cache-path-" + UUID().uuidString, isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }
    let disk = try DiskStorage<String, Data>(
      config: DiskConfig(name: "Named", directory: root, keysAsFilenames: true),
      transformer: TransformerFactory.forData()
    )
    let cacheDirectory = URL(fileURLWithPath: disk.path, isDirectory: true).standardizedFileURL
    let outside = root.appendingPathComponent("outside.bin")
    let sentinel = Data("not a cache entry".utf8)
    try sentinel.write(to: outside)

    for key in ["../outside.bin", "../../other.bin", "a/b", "a\\b", "..", ".", "", "nul\u{0}key"] {
      let filePath = URL(fileURLWithPath: disk.makeFilePath(for: key))
      XCTAssertEqual(filePath.deletingLastPathComponent().standardizedFileURL,
                     cacheDirectory, key)
      let payload = Data(("value for " + key).utf8)
      try disk.setObject(payload, forKey: key)
      XCTAssertEqual(try disk.object(forKey: key), payload, key)
      XCTAssertEqual(try Data(contentsOf: outside), sentinel, key)
      try disk.removeObject(forKey: key)
      XCTAssertEqual(try Data(contentsOf: outside), sentinel, key)
    }
  }

  func testLiteralKeyModePreservesOrdinaryFilenameCompatibility() throws {
    let root = fileManager.temporaryDirectory
      .appendingPathComponent("cache-safe-names-" + UUID().uuidString, isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }
    let disk = try DiskStorage<String, Data>(
      config: DiskConfig(name: "Named", directory: root, keysAsFilenames: true),
      transformer: TransformerFactory.forData()
    )

    for key in ["plain", "chapter.html", "日本語.txt", ".hidden"] {
      XCTAssertEqual(disk.makeFilePath(for: key), disk.path + "/" + key)
      try disk.setObject(Data(key.utf8), forKey: key)
      XCTAssertEqual(try disk.object(forKey: key), Data(key.utf8))
    }
  }


  func testTotalSizeUsesFileURLForDirectoriesContainingURICharacters() throws {
    let directory = fileManager.temporaryDirectory
      .appendingPathComponent("cache-size-" + UUID().uuidString, isDirectory: true)
    defer { try? fileManager.removeItem(at: directory) }
    let disk = try DiskStorage<String, Data>(
      config: DiskConfig(name: "Cache # fragment %", directory: directory),
      transformer: TransformerFactory.forData()
    )
    try disk.setObject(Data(repeating: 0x41, count: 8192), forKey: "payload")

    let actualDirectory = URL(fileURLWithPath: disk.path, isDirectory: true)
    let expected = try XCTUnwrap(fileManager.sizeOfDirectory(at: actualDirectory))
    XCTAssertGreaterThan(expected, 0)
    XCTAssertEqual(disk.totalSize, expected)
  }


  func testExpiredHiddenLiteralFilenameIsRemovedDuringDiskSweep() throws {
    let root = fileManager.temporaryDirectory
      .appendingPathComponent("cache-hidden-expiry-" + UUID().uuidString, isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }
    let disk = try DiskStorage<String, Data>(
      config: DiskConfig(name: "Named", directory: root, keysAsFilenames: true),
      transformer: TransformerFactory.forData()
    )
    let expired = Expiry.date(Date().addingTimeInterval(-3600))
    try disk.setObject(Data("hidden".utf8), forKey: ".hidden", expiry: expired)
    try disk.setObject(Data("visible".utf8), forKey: "visible", expiry: expired)
    let hiddenPath = disk.makeFilePath(for: ".hidden")
    let visiblePath = disk.makeFilePath(for: "visible")
    XCTAssertTrue(fileManager.fileExists(atPath: hiddenPath))
    XCTAssertTrue(fileManager.fileExists(atPath: visiblePath))

    try disk.removeExpiredObjects()
    XCTAssertFalse(fileManager.fileExists(atPath: hiddenPath))
    XCTAssertFalse(fileManager.fileExists(atPath: visiblePath))
  }

  func testNonexpiredHiddenLiteralFilenameCountsTowardDiskSizeLimit() throws {
    let root = fileManager.temporaryDirectory
      .appendingPathComponent("cache-hidden-size-" + UUID().uuidString, isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }
    let disk = try DiskStorage<String, Data>(
      config: DiskConfig(name: "Named", maxSize: 1024, directory: root, keysAsFilenames: true),
      transformer: TransformerFactory.forData()
    )
    let future = Date().addingTimeInterval(24 * 60 * 60)
    try disk.setObject(Data(repeating: 0x41, count: 64 * 1024),
                       forKey: ".hidden", expiry: .date(future))
    let hiddenPath = disk.makeFilePath(for: ".hidden")
    XCTAssertTrue(fileManager.fileExists(atPath: hiddenPath))
    XCTAssertGreaterThan(try disk.entry(forKey: ".hidden").expiry.date, Date())

    try disk.removeExpiredObjects()
    XCTAssertFalse(fileManager.fileExists(atPath: hiddenPath))
  }

  func testRemoveResourceObjectsDeductsConcurrentlyDeletedFileWithoutOverEvicting() throws {
    let root = fileManager.temporaryDirectory
      .appendingPathComponent("cache-evict-concurrent-" + UUID().uuidString, isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }
    let payload = Data(repeating: 0x42, count: 16 * 1024)
    let baseTime = Date().addingTimeInterval(3600)

    let setupDisk = try DiskStorage<String, Data>(
      config: DiskConfig(name: "Evict", maxSize: 0, directory: root, keysAsFilenames: true),
      transformer: TransformerFactory.forData()
    )
    try setupDisk.setObject(payload, forKey: "oldest", expiry: .date(baseTime))
    try setupDisk.setObject(payload, forKey: "middle", expiry: .date(baseTime.addingTimeInterval(10)))
    try setupDisk.setObject(payload, forKey: "newest", expiry: .date(baseTime.addingTimeInterval(20)))

    let keys: Set<URLResourceKey> = [.contentModificationDateKey, .totalFileAllocatedSizeKey]
    let urls = ["oldest", "middle", "newest"].map { URL(fileURLWithPath: setupDisk.makeFilePath(for: $0)) }
    let objects: [ResourceObject] = try urls.map { url in
      (url: url, resourceValues: try url.resourceValues(forKeys: keys))
    }
    let allocatedSizes = try objects.map { try XCTUnwrap($0.resourceValues.totalFileAllocatedSize) }
    XCTAssertTrue(allocatedSizes.allSatisfy { $0 > 0 })
    let oldestSize = UInt(allocatedSizes[0])
    let middleSize = UInt(allocatedSizes[1])
    let newestSize = UInt(allocatedSizes[2])
    let totalSize = oldestSize + middleSize + newestSize

    // Set maxSize so totalSize > maxSize and targetSize == newestSize, requiring eviction
    // of oldest and middle (leaving newest untouched).
    let disk = DiskStorage<String, Data>(
      config: DiskConfig(name: "Evict", maxSize: newestSize * 2, directory: root, keysAsFilenames: true),
      fileManager: fileManager,
      path: setupDisk.path,
      transformer: TransformerFactory.forData()
    )
    var removedPaths: [String] = []
    disk.onRemove = { removedPaths.append($0) }

    // Simulate concurrent deletion of the oldest file before eviction runs.
    try fileManager.removeItem(at: urls[0])

    try disk.removeResourceObjects(objects, totalSize: totalSize)

    XCTAssertEqual(removedPaths, [urls[1].path],
                   "Concurrently missing file must skip onRemove while still deducting its size")
    XCTAssertFalse(fileManager.fileExists(atPath: urls[1].path))
    XCTAssertTrue(fileManager.fileExists(atPath: urls[2].path),
                  "Newest live entry must not be over-evicted after concurrent deletion")
  }

  func testRemoveResourceObjectsClampsUnderflowAndStopsAtZeroTargetSize() throws {
    let root = fileManager.temporaryDirectory
      .appendingPathComponent("cache-evict-underflow-" + UUID().uuidString, isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }
    let payload = Data(repeating: 0x43, count: 16 * 1024)
    let baseTime = Date().addingTimeInterval(3600)

    let setupDisk = try DiskStorage<String, Data>(
      config: DiskConfig(name: "Underflow", maxSize: 0, directory: root, keysAsFilenames: true),
      transformer: TransformerFactory.forData()
    )
    try setupDisk.setObject(payload, forKey: "first", expiry: .date(baseTime))
    try setupDisk.setObject(payload, forKey: "second", expiry: .date(baseTime.addingTimeInterval(10)))

    let keys: Set<URLResourceKey> = [.contentModificationDateKey, .totalFileAllocatedSizeKey]
    let firstURL = URL(fileURLWithPath: setupDisk.makeFilePath(for: "first"))
    let secondURL = URL(fileURLWithPath: setupDisk.makeFilePath(for: "second"))
    let objects: [ResourceObject] = [
      (url: firstURL, resourceValues: try firstURL.resourceValues(forKeys: keys)),
      (url: secondURL, resourceValues: try secondURL.resourceValues(forKeys: keys)),
    ]
    let firstAllocated = try XCTUnwrap(objects[0].resourceValues.totalFileAllocatedSize)
    XCTAssertGreaterThan(firstAllocated, 2)

    // maxSize == 1 yields targetSize == 0; totalSize (2) < firstAllocated tests both
    // saturating subtraction (no UInt underflow trap) and termination at totalSize == targetSize == 0.
    let disk = DiskStorage<String, Data>(
      config: DiskConfig(name: "Underflow", maxSize: 1, directory: root, keysAsFilenames: true),
      fileManager: fileManager,
      path: setupDisk.path,
      transformer: TransformerFactory.forData()
    )

    try disk.removeResourceObjects(objects, totalSize: 2)

    XCTAssertFalse(fileManager.fileExists(atPath: firstURL.path))
    XCTAssertTrue(fileManager.fileExists(atPath: secondURL.path),
                  "Eviction must break once totalSize reaches targetSize (0) instead of evicting all files")
  }

  func testRemoveExpiredObjectsHandlesZeroByteFilesWithoutUnderflow() throws {
    let root = fileManager.temporaryDirectory
      .appendingPathComponent("cache-evict-zero-" + UUID().uuidString, isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }
    let baseTime = Date().addingTimeInterval(3600)

    let disk = try DiskStorage<String, Data>(
      config: DiskConfig(name: "ZeroBytes", maxSize: 1, directory: root, keysAsFilenames: true),
      transformer: TransformerFactory.forData()
    )
    try disk.setObject(Data(), forKey: "empty-oldest", expiry: .date(baseTime))
    try disk.setObject(Data(repeating: 0x44, count: 16 * 1024), forKey: "large-middle", expiry: .date(baseTime.addingTimeInterval(10)))
    try disk.setObject(Data(), forKey: "empty-newest", expiry: .date(baseTime.addingTimeInterval(20)))

    try disk.removeExpiredObjects()

    XCTAssertFalse(fileManager.fileExists(atPath: disk.makeFilePath(for: "empty-oldest")))
    XCTAssertFalse(fileManager.fileExists(atPath: disk.makeFilePath(for: "large-middle")))
    XCTAssertTrue(fileManager.fileExists(atPath: disk.makeFilePath(for: "empty-newest")),
                  "Zero-byte newest entry should remain once totalSize drops to 0 <= targetSize")
  }

  func testMakeFileNameRejectsUnsafeAndOversizedExtensionsAndPreservesSafeOnes() throws {
    let root = fileManager.temporaryDirectory
      .appendingPathComponent("cache-ext-safety-" + UUID().uuidString, isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }
    let disk = try DiskStorage<String, Data>(
      config: DiskConfig(name: "ExtSafety", directory: root),
      transformer: TransformerFactory.forData()
    )

    let normalName = disk.makeFileName(for: "https://example.com/image.png")
    XCTAssertTrue(normalName.hasSuffix(".png"), normalName)

    let signature = String(repeating: "a", count: 350)
    let presignedURL = "https://cdn.example.com/book/cover.jpg?X-Amz-Signature=\(signature)"
    let presignedName = disk.makeFileName(for: presignedURL)
    XCTAssertLessThanOrEqual(presignedName.utf8.count, 255)
    XCTAssertFalse(presignedName.contains("?"))
    try disk.setObject(Data("cover".utf8), forKey: presignedURL)
    XCTAssertEqual(try disk.object(forKey: presignedURL), Data("cover".utf8))

    let nulKey = "file.a\u{0}b"
    let nulName = disk.makeFileName(for: nulKey)
    XCTAssertFalse(nulName.unicodeScalars.contains(where: { $0.value == 0 }))
    try disk.setObject(Data("nul-safe".utf8), forKey: nulKey)
    XCTAssertEqual(try disk.object(forKey: nulKey), Data("nul-safe".utf8))

    let fragmentKey = "https://example.com/doc.html#section"
    XCTAssertFalse(disk.makeFileName(for: fragmentKey).contains("#"))
  }

  func testLiteralKeyModeHashesKeysOver255UTF8Bytes() throws {
    let root = fileManager.temporaryDirectory
      .appendingPathComponent("cache-long-keys-" + UUID().uuidString, isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }
    let disk = try DiskStorage<String, Data>(
      config: DiskConfig(name: "LongKeys", directory: root, keysAsFilenames: true),
      transformer: TransformerFactory.forData()
    )

    let longASCII = String(repeating: "x", count: 260)
    let longJapanese = String(repeating: "あ", count: 100) // 300 UTF-8 bytes
    for key in [longASCII, longJapanese] {
      let leaf = URL(fileURLWithPath: disk.makeFilePath(for: key)).lastPathComponent
      XCTAssertLessThanOrEqual(leaf.utf8.count, 255)
      XCTAssertNotEqual(leaf, key)
      let payload = Data("payload".utf8)
      try disk.setObject(payload, forKey: key)
      XCTAssertEqual(try disk.object(forKey: key), payload)
    }
  }

}

