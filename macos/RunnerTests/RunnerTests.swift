import Darwin
import Foundation
import XCTest

class RunnerTests: XCTestCase {
  private typealias Handle = @convention(c) (
    UnsafeMutablePointer<UInt8>?, Int32, UnsafeMutablePointer<UInt8>?, Int32
  ) -> Int32

  // Resolve as Dart's DynamicLibrary.process() does. A direct symbol reference
  // from the test target could mask a missing linker retention flag.
  func testLinkedGoPlan() throws {
    let process = try XCTUnwrap(dlopen(nil, RTLD_NOW))
    defer { _ = dlclose(process) }
    let entry = try XCTUnwrap(dlsym(process, "RDHandle"))
    let call = unsafeBitCast(entry, to: Handle.self)
    var input = Array(#"{"v":1,"op":"plan","deps":[[1],[]],"sizes":[2,3]}"#.utf8)
    var output = [UInt8](repeating: 0, count: 65536)
    let size = input.withUnsafeMutableBufferPointer { src in
      output.withUnsafeMutableBufferPointer { dst in
        call(src.baseAddress, Int32(src.count), dst.baseAddress, Int32(dst.count))
      }
    }
    guard size > 0 && Int(size) <= output.count else {
      XCTFail("Invalid RDHandle response size")
      return
    }
    let raw = try JSONSerialization.jsonObject(with: Data(output.prefix(Int(size))))
    let plan = try XCTUnwrap(raw as? [String: Any])
    XCTAssertEqual(plan["ok"] as? Bool, true)
    XCTAssertEqual(plan["order"] as? [Int], [1, 0])
    XCTAssertEqual(plan["total"] as? Int, 5)
  }

  func testLinkedGoTransform() throws {
    let process = try XCTUnwrap(dlopen(nil, RTLD_NOW))
    defer { _ = dlclose(process) }
    let entry = try XCTUnwrap(dlsym(process, "RDTransform"))
    let call = unsafeBitCast(entry, to: Handle.self)
    // RDC1 operation 3, SHA-256("abc"), payload.
    let digest: [UInt8] = [
      0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea, 0x41, 0x41, 0x40, 0xde, 0x5d, 0xae, 0x22, 0x23,
      0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c, 0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00, 0x15, 0xad,
    ]
    var input = Array("RDC1".utf8) + [UInt8(3)] + digest + Array("abc".utf8)
    for expected in [UInt8(1), UInt8(0)] {
      var output: UInt8 = 0xff
      let size = input.withUnsafeMutableBufferPointer { src in
        call(src.baseAddress, Int32(src.count), &output, 1)
      }
      XCTAssertEqual(size, 1)
      XCTAssertEqual(output, expected)
      input[5] ^= 1
    }
  }
}
