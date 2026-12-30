import Foundation

/// Save objects to file on disk
final public class DiskStorage<Key: Hashable, Value> {
    enum Error: Swift.Error {
        case fileEnumeratorFailed
    }
    
    /// File manager to read/write to the disk
    public let fileManager: FileManager
    /// Configuration
    private let config: DiskConfig
    /// The computed path `directory+name`
    public let path: String
    /// The closure to be called when single file has been removed
    var onRemove: ((String) -> Void)?
    
    // Per-storage enumeration boundary; configure before sharing the storage.
    // Nil preserves FileManager's resource prefetch, options and error handling.
    typealias EnumerationFactory = (URL, [URLResourceKey]?, FileManager.DirectoryEnumerationOptions,
                                    ((URL, Swift.Error) -> Bool)?) -> NSEnumerator?
    var enumerationFactory: EnumerationFactory?

    private let acquireExecutionLease: CacheStorageExecutionProtection.Acquisition?
    private let transformer: Transformer<Value>
    private let hasher = Hasher.constantAccrossExecutions()
    
    // MARK: - Initialization
    public convenience init(config: DiskConfig, fileManager: FileManager = FileManager.default, transformer: Transformer<Value>, acquireExecutionLease: CacheStorageExecutionProtection.Acquisition? = nil) throws {
        let execution: CacheStorageExecutionLease?
        if let acquireExecutionLease {
            execution = try acquireExecutionLease()
        } else {
            execution = try CacheStorageExecutionProtection.acquire()
        }
        defer { execution?.release() }
        let checkpoint: () throws -> Void = { try execution?.checkpoint() }
        try checkpoint()
        let url: URL
        if let directory = config.directory {
            url = directory
        } else {
            url = try fileManager.url(
                for: .cachesDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
        }
        
        // path
        let path = url.appendingPathComponent(config.name, isDirectory: true).path
        
        self.init(config: config, fileManager: fileManager, path: path, transformer: transformer, acquireExecutionLease: acquireExecutionLease)
        
        try createDirectory(checkpoint: checkpoint)
    }
    
    public required init(config: DiskConfig, fileManager: FileManager = FileManager.default, path: String, transformer: Transformer<Value>, acquireExecutionLease: CacheStorageExecutionProtection.Acquisition? = nil) {
        self.acquireExecutionLease = acquireExecutionLease
        self.config = config
        self.fileManager = fileManager
        self.path = path
        self.transformer = transformer
    }
}

extension DiskStorage: StorageAware {
    public var allKeys: [Key] { [] }
    
    public var allObjects: [Value] { [] }
    
    public func entry(forKey key: Key) throws -> Entry<Value> {
        return try withExecutionProtection { checkpoint in
            let filePath = makeFilePath(for: key)
            let fileURL = URL(fileURLWithPath: filePath, isDirectory: false)
            
            try checkpoint()
            let object: Value
            if let fromFile = transformer.fromFile {
                // Let the Transformer do direct on-disk MD5, memory-mapping, etc.
                object = try fromFile(fileURL)
            } else {
                // Fallback to reading all data into memory
                let data = try Data(contentsOf: fileURL)
                object = try transformer.fromData(data)
            }
            
            try checkpoint()
            let attributes = try fileManager.attributesOfItem(atPath: filePath)
            guard let date = attributes[.modificationDate] as? Date else {
                throw StorageError.malformedFileAttributes
            }
            
            return Entry(object: object, expiry: Expiry.date(date), filePath: filePath)
        }
    }
    
    public func setObject(_ object: Value, forKey key: Key, expiry: Expiry? = nil) throws {
        return try withExecutionProtection { checkpoint in
            let expiry = expiry ?? config.expiry
            let data = try transformer.toData(object)
            try checkpoint()
            let filePath = makeFilePath(for: key)
            let fileURL = URL(fileURLWithPath: filePath, isDirectory: false)
            try createDirectory(checkpoint: checkpoint)
            try checkpoint()
            do {
                try data.write(to: fileURL, options: .atomic)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                try createDirectory(checkpoint: checkpoint)
                try checkpoint()
                try data.write(to: fileURL, options: .atomic)
            }
            try checkpoint()
            do {
                try fileManager.setAttributes([.modificationDate: expiry.date], ofItemAtPath: filePath)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                try createDirectory(checkpoint: checkpoint)
                try checkpoint()
                try data.write(to: fileURL, options: .atomic)
                try checkpoint()
                try fileManager.setAttributes([.modificationDate: expiry.date], ofItemAtPath: filePath)
            }
        }
    }

    public func removeObject(forKey key: Key) throws {
        try removeObject(forKey: key, onSuccessfulRemoval: nil)
    }

    // The call-local completion lets HybridStorage update its owned memory tier
    // without changing the existing onRemove observer semantics.
    func removeObject(
        forKey key: Key,
        onSuccessfulRemoval: ((String) -> Void)?,
        onConfirmedMissing: (() -> Void)? = nil
    ) throws {
        return try withExecutionProtection { checkpoint in
            let filePath = makeFilePath(for: key)
            try checkpoint()
            do {
                try fileManager.removeItem(atPath: filePath)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                try checkpoint()
                guard let onConfirmedMissing, confirmsMissingItem(atPath: filePath) else {
                    throw error
                }
                try checkpoint()
                onConfirmedMissing()
                return
            }
            onSuccessfulRemoval?(filePath)
            onRemove?(filePath)
        }
    }
    
    // fileExists can also be false when inspecting the path is denied. Only
    // an actual absence lets HybridStorage complete a memory-only removal.
    private func confirmsMissingItem(atPath path: String) -> Bool {
        do {
            _ = try fileManager.attributesOfItem(atPath: path)
            return false
        } catch let error as CocoaError {
            return error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
        } catch {
            return false
        }
    }

    public func removeAll() throws {
        return try withExecutionProtection { checkpoint in
            try checkpoint()
            // Clear contents in place rather than unlinking the root directory so concurrent
            // writers in sibling processes never observe a transiently missing parent path,
            // while still throwing if the cache directory itself does not exist.
            let entries = try fileManager.contentsOfDirectory(atPath: path)
            for entry in entries {
                try checkpoint()
                let entryPath = (path as NSString).appendingPathComponent(entry)
                do {
                    try fileManager.removeItem(atPath: entryPath)
                } catch let error as CocoaError where error.code == .fileNoSuchFile {
                    continue
                }
            }
            try createDirectory(checkpoint: checkpoint)
        }
    }
    
    public func removeExpiredObjects() throws {
        _ = try removeExpiredObjects(onSuccessfulExpiryRemoval: nil)
    }

    // This completion is limited to successful expiry deletions; size-budget
    // evictions keep the disk observer callback but do not invalidate memory.
    @discardableResult
    func removeExpiredObjects(onSuccessfulExpiryRemoval: ((String) -> Void)?) throws -> Set<String> {
        return try withExecutionProtection { checkpoint in
            let storageURL = URL(fileURLWithPath: path, isDirectory: true)
            let resourceKeys: [URLResourceKey] = [
                .isDirectoryKey,
                .contentModificationDateKey,
                .totalFileAllocatedSizeKey
            ]
            var resourceObjects = [ResourceObject]()
            var filesToDelete = [URL]()
            var survivingPaths = Set<String>()
            var totalSize: UInt = 0
            try checkpoint()
            let fileEnumerator = makeEnumerator(
                at: storageURL,
                includingPropertiesForKeys: resourceKeys,
                // Literal-filename caches may contain dot-prefixed keys; they
                // still participate in expiry and size enforcement.
                options: [],
                errorHandler: nil
            )

            guard let fileEnumerator else {
                throw Error.fileEnumeratorFailed
            }

            while true {
                try checkpoint()
                guard let object = fileEnumerator.nextObject() else { break }
                guard let url = object as? URL else { continue }
                try checkpoint()
                let resourceValues: URLResourceValues
                do {
                    resourceValues = try url.resourceValues(forKeys: Set(resourceKeys))
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                    continue
                }
                guard resourceValues.isDirectory != true else {
                    continue
                }

                if let expiryDate = resourceValues.contentModificationDate, expiryDate.inThePast {
                    filesToDelete.append(url)
                    continue
                }

                survivingPaths.insert(removalPath(for: url))

                if let fileSize = resourceValues.totalFileAllocatedSize {
                    if fileSize > 0 {
                        let (nextTotal, overflow) = totalSize.addingReportingOverflow(UInt(fileSize))
                        totalSize = overflow ? .max : nextTotal
                    }
                    resourceObjects.append((url: url, resourceValues: resourceValues))
                }
            }

            // Remove expired objects
            for url in filesToDelete {
                try checkpoint()
                do {
                    try fileManager.removeItem(at: url)
                } catch let error as CocoaError where error.code == .fileNoSuchFile {
                    continue
                }
                let removedPath = removalPath(for: url)
                onSuccessfulExpiryRemoval?(removedPath)
                onRemove?(removedPath)
            }

            // Remove objects if storage size exceeds max size
            let removedByBudget = try removeResourceObjects(resourceObjects, totalSize: totalSize, checkpoint: checkpoint)
            survivingPaths.subtract(removedByBudget)
            return survivingPaths
        }
    }

    public func removeInMemoryObject(forKey key: Key) throws { }
}

extension DiskStorage {
    /**
     Sets attributes on the disk cache folder.
     - Parameter attributes: Directory attributes
     */
    func setDirectoryAttributes(_ attributes: [FileAttributeKey: Any]) throws {
        return try withExecutionProtection { checkpoint in
            try checkpoint()
            try fileManager.setAttributes(attributes, ofItemAtPath: path)
        }
    }
}

typealias ResourceObject = (url: Foundation.URL, resourceValues: URLResourceValues)

extension DiskStorage {
    /**
     Builds file name from the key.
     - Parameter key: Unique key to identify the object in the cache
     - Returns: A md5 string
     */
    func makeFileName(for key: Key) -> String {
        if let key = key as? String {
            let fileExtension = (key as NSString).pathExtension
            let fileName = MD5(key)
            if Self.isSafeFileExtension(fileExtension, baseNameByteCount: fileName.utf8.count) {
                return "\(fileName).\(fileExtension)"
            }
            return fileName
        }
        
        var hasher = self.hasher
        key.hash(into: &hasher)
        return String(hasher.finalize())
    }

    private static func isSafeFileExtension(_ ext: String, baseNameByteCount: Int) -> Bool {
        let extBytes = ext.utf8.count
        guard extBytes > 0, extBytes <= 32, baseNameByteCount + 1 + extBytes <= 255 else {
            return false
        }
        return ext.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39) // 0-9
                || (v >= 0x41 && v <= 0x5A) // A-Z
                || (v >= 0x61 && v <= 0x7A) // a-z
                || v == 0x2D                // -
                || v == 0x5F                // _
        }
    }
    
    /**
     Builds file path from the key.
     - Parameter key: Unique key to identify the object in the cache
     - Returns: A string path based on key
     */
    func makeFilePath(for key: Key) -> String {
        if config.keysAsFilenames, let keyStr = key as? String,
           !keyStr.isEmpty, keyStr != ".", keyStr != "..",
           keyStr.utf8.count <= 255,
           !keyStr.unicodeScalars.contains(where: { $0.value == 0 || $0.value == 0x2F || $0.value == 0x5C }) {
            // Only a single path component may be a literal cache filename.
            // Unsafe names take the deterministic hashed path, never a parent.
            return "\(path)/\(keyStr)"
        }
        return "\(path)/\(makeFileName(for: key))"
    }
    
    // Enumeration can resolve an alias such as /var to /private/var. Report
    // direct children using the same directory spelling as makeFilePath.
    private func removalPath(for url: URL) -> String {
        let parent = url.deletingLastPathComponent()
        if parent.path == path { return url.path }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        guard parent.resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path else {
            return url.path
        }
        return "\(path)/\(url.lastPathComponent)"
    }

    func createDirectory() throws {
        try withExecutionProtection { try createDirectory(checkpoint: $0) }
    }

    private func createDirectory(checkpoint: () throws -> Void) throws {
        try checkpoint()
        try fileManager.createDirectory(atPath: path, withIntermediateDirectories: true,
                                        attributes: nil)
        if let protectionType = config.protectionType {
            try checkpoint()
            try fileManager.setAttributes([FileAttributeKey.protectionKey: protectionType], ofItemAtPath: path)
        }
    }
    
    /**
     Removes objects if storage size exceeds max size.
     - Parameter objects: Resource objects to remove
     - Parameter totalSize: Total size
     */
    func removeResourceObjects(_ objects: [ResourceObject], totalSize: UInt) throws {
        _ = try withExecutionProtection { try removeResourceObjects(objects, totalSize: totalSize, checkpoint: $0) }
    }

    @discardableResult
    private func removeResourceObjects(_ objects: [ResourceObject], totalSize: UInt, checkpoint: () throws -> Void) throws -> Set<String> {
        guard config.maxSize > 0 && totalSize > config.maxSize else {
            return []
        }
        
        var totalSize = totalSize
        let targetSize = config.maxSize / 2
        var removedPaths = Set<String>()
        
        let sortedFiles = objects.sorted {
            let time1 = $0.resourceValues.contentModificationDate?.timeIntervalSinceReferenceDate ?? -.infinity
            let time2 = $1.resourceValues.contentModificationDate?.timeIntervalSinceReferenceDate ?? -.infinity
            return time1 < time2
        }
        
        for file in sortedFiles {
            try checkpoint()
            do {
                try fileManager.removeItem(at: file.url)
                let removedPath = removalPath(for: file.url)
                removedPaths.insert(removedPath)
                onRemove?(removedPath)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // File was already deleted concurrently; deduct its size below so
                // live entries are not over-evicted, while skipping onRemove.
                removedPaths.insert(removalPath(for: file.url))
            }
            
            if let fileSize = file.resourceValues.totalFileAllocatedSize, fileSize > 0 {
                let size = UInt(fileSize)
                totalSize = totalSize > size ? totalSize - size : 0
            }
            
            if totalSize <= targetSize {
                break
            }
        }
        return removedPaths
    }
    
    /**
     Removes the object from the cache if it's expired.
     - Parameter key: Unique key to identify the object in the cache
     */
    func removeObjectIfExpired(forKey key: Key) throws {
        return try withExecutionProtection { checkpoint in
            let filePath = makeFilePath(for: key)
            try checkpoint()
            let attributes = try fileManager.attributesOfItem(atPath: filePath)
            if let expiryDate = attributes[.modificationDate] as? Date, expiryDate.inThePast {
                try checkpoint()
                try fileManager.removeItem(atPath: filePath)
                onRemove?(filePath)
            }
        }
    }
}

public extension DiskStorage {
    func transform<U>(transformer: Transformer<U>) -> DiskStorage<Key, U> {
        let storage = DiskStorage<Key, U>(
            config: config,
            fileManager: fileManager,
            path: path,
            transformer: transformer,
            acquireExecutionLease: acquireExecutionLease
        )
        
        storage.enumerationFactory = enumerationFactory
        return storage
    }
}

public extension DiskStorage {
    /// Calculates the total size of the cache directory in bytes.
    var totalSize: Int? {
        try? withExecutionProtection { checkpoint -> Int? in
            let directory = URL(fileURLWithPath: self.path, isDirectory: true)
            guard let enumerator = makeEnumerator(at: directory, includingPropertiesForKeys: [], options: [], errorHandler: { _, _ in false }) else { return nil }
            var size = 0
            while true {
                try checkpoint()
                guard let object = enumerator.nextObject() else { break }
                guard let url = object as? URL else { continue }
                try checkpoint()
                size += url.fileSize ?? 0
            }
            return size
        }
    }
}

private extension DiskStorage {
    func makeEnumerator(at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?,
                        options: FileManager.DirectoryEnumerationOptions,
                        errorHandler: ((URL, Swift.Error) -> Bool)?) -> NSEnumerator? {
        if let enumerationFactory {
            return enumerationFactory(url, keys, options, errorHandler)
        }
        return fileManager.enumerator(at: url, includingPropertiesForKeys: keys,
                                      options: options, errorHandler: errorHandler)
    }

    func withExecutionProtection<Result>(_ operation: (() throws -> Void) throws -> Result) throws -> Result {
        try CacheStorageExecutionProtection.withLease(acquisition: acquireExecutionLease, operation: operation)
    }
}
