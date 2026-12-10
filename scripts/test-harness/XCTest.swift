import Foundation
open class XCTestCase {
    public init() {}
    open func setUpWithError() throws {}
    open func tearDownWithError() throws {}
    open func setUp() {}
    open func tearDown() {}
    public var teardowns: [() -> Void] = []
    public func addTeardownBlock(_ block: @escaping () -> Void) { teardowns.append(block) }
    public func finish() { try? tearDownWithError(); tearDown(); teardowns.reversed().forEach { $0() } }
}
nonisolated(unsafe) public var failures: [String] = []
nonisolated(unsafe) public var assertions = 0
struct UnwrapError: Error {}
func fail(_ what: String, _ message: String, _ file: StaticString, _ line: UInt) {
    failures.append("\(("\(file)" as NSString).lastPathComponent):\(line): \(what) \(message)")
}
public func XCTFail(_ message: String = "", file: StaticString = #filePath, line: UInt = #line) { fail("XCTFail", message, file, line) }
public func XCTAssertEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    assertions += 1
    do { let x = try a(), y = try b(); if x != y { fail("XCTAssertEqual (\(x)) != (\(y))", message(), file, line) } }
    catch { fail("XCTAssertEqual threw \(error)", message(), file, line) }
}
public func XCTAssertGreaterThan<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    assertions += 1
    do { let x = try a(), y = try b(); if !(x > y) { fail("XCTAssertGreaterThan (\(x)) <= (\(y))", message(), file, line) } }
    catch { fail("XCTAssertGreaterThan threw \(error)", message(), file, line) }
}
public func XCTAssertTrue(_ a: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    assertions += 1
    do { if try !a() { fail("XCTAssertTrue", message(), file, line) } } catch { fail("XCTAssertTrue threw \(error)", message(), file, line) }
}
public func XCTAssertFalse(_ a: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    assertions += 1
    do { if try a() { fail("XCTAssertFalse", message(), file, line) } } catch { fail("XCTAssertFalse threw \(error)", message(), file, line) }
}
public func XCTAssertNil<T>(_ a: @autoclosure () throws -> T?, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    assertions += 1
    do { if let x = try a() { fail("XCTAssertNil got \(x)", message(), file, line) } } catch { fail("XCTAssertNil threw \(error)", message(), file, line) }
}
public func XCTAssertThrowsError<T>(_ a: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    assertions += 1
    do { _ = try a(); fail("XCTAssertThrowsError did not throw", message(), file, line) } catch {}
}
public func XCTUnwrap<T>(_ a: @autoclosure () throws -> T?, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) throws -> T {
    assertions += 1
    guard let x = try a() else { fail("XCTUnwrap nil", message(), file, line); throw UnwrapError() }
    return x
}

public func XCTAssertNoThrow<T>(_ a: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    assertions += 1
    do { _ = try a() } catch { fail("XCTAssertNoThrow threw \(error)", message(), file, line) }
}
public func XCTAssertNotNil<T>(_ a: @autoclosure () throws -> T?, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    assertions += 1
    do { if try a() == nil { fail("XCTAssertNotNil got nil", message(), file, line) } } catch { fail("XCTAssertNotNil threw \(error)", message(), file, line) }
}
