import Foundation
import XCTest
@testable import Cache

final class Wave6CacheRegressionTests: XCTestCase {
    func testMemoryStorageClampsOversizedLimitsWithoutTrapping() throws {
        let maxStorage = MemoryStorage<String, String>(
            config: MemoryConfig(expiry: .never, countLimit: UInt.max, totalCostLimit: UInt.max)
        )
        maxStorage.setObject("value", forKey: "key")
        XCTAssertEqual(try maxStorage.object(forKey: "key"), "value")

        let overflowStorage = MemoryStorage<String, String>(
            config: MemoryConfig(
                expiry: .never,
                countLimit: UInt(Int.max) + 1,
                totalCostLimit: UInt(Int.max) + 1
            )
        )
        overflowStorage.setObject("value", forKey: "key")
        XCTAssertEqual(try overflowStorage.object(forKey: "key"), "value")
    }

    #if DEBUG
    func testRemoveExpiredObjectsDoesNotClobberConcurrentlyReplacedEntry() throws {
        let storage = MemoryStorage<String, String>(config: MemoryConfig(expiry: .never))
        storage.setObject("stale", forKey: "key", expiry: .date(.distantPast))
        var didReplace = false
        storage.beforeExpiredRemovalForTesting = { key in
            guard key == "key", !didReplace else { return }
            didReplace = true
            storage.setObject("fresh", forKey: "key", expiry: .never)
        }

        storage.removeExpiredObjects()

        XCTAssertTrue(didReplace)
        XCTAssertEqual(try storage.object(forKey: "key"), "fresh")
        XCTAssertTrue(storage.allKeys.contains("key"))
    }

    func testRemoveObjectIfExpiredDoesNotClobberConcurrentlyReplacedEntry() throws {
        let storage = MemoryStorage<String, String>(config: MemoryConfig(expiry: .never))
        storage.setObject("stale", forKey: "key", expiry: .date(.distantPast))
        var didReplace = false
        storage.beforeExpiredRemovalForTesting = { key in
            guard key == "key", !didReplace else { return }
            didReplace = true
            storage.setObject("fresh", forKey: "key", expiry: .never)
        }

        storage.removeObjectIfExpired(forKey: "key")

        XCTAssertTrue(didReplace)
        XCTAssertEqual(try storage.object(forKey: "key"), "fresh")
        XCTAssertTrue(storage.allKeys.contains("key"))
    }
    #endif

    func testRemoveExpiredObjectsRemovesUnreplacedExpiredAndKeepsFresh() throws {
        let storage = MemoryStorage<String, String>(config: MemoryConfig(expiry: .never))
        storage.setObject("old-sweep", forKey: "expired-sweep", expiry: .date(.distantPast))
        storage.setObject("old-single", forKey: "expired-single", expiry: .date(.distantPast))
        storage.setObject("alive", forKey: "fresh", expiry: .date(Date().addingTimeInterval(60)))

        storage.removeObjectIfExpired(forKey: "expired-single")
        XCTAssertNil(try? storage.object(forKey: "expired-single"))
        XCTAssertFalse(storage.allKeys.contains("expired-single"))

        storage.removeExpiredObjects()
        XCTAssertNil(try? storage.object(forKey: "expired-sweep"))
        XCTAssertFalse(storage.allKeys.contains("expired-sweep"))
        XCTAssertEqual(try storage.object(forKey: "fresh"), "alive")
        XCTAssertTrue(storage.allKeys.contains("fresh"))
    }

    func testConcurrentSetAndRemoveExpiredObjectsDoesNotDeadlock() throws {
        let storage = MemoryStorage<String, String>(
            config: MemoryConfig(expiry: .never, countLimit: 8, totalCostLimit: 0)
        )
        DispatchQueue.concurrentPerform(iterations: 64) { iteration in
            let key = "key-\(iteration % 12)"
            switch iteration % 4 {
            case 0:
                storage.setObject("stale-\(iteration)", forKey: key, expiry: .date(.distantPast))
            case 1:
                storage.setObject("fresh-\(iteration)", forKey: key, expiry: .never)
            case 2:
                storage.removeExpiredObjects()
            default:
                storage.removeObjectIfExpired(forKey: key)
                _ = storage.allKeys
            }
        }
        storage.setObject("final", forKey: "sentinel", expiry: .never)
        XCTAssertEqual(try storage.object(forKey: "sentinel"), "final")
    }
}
