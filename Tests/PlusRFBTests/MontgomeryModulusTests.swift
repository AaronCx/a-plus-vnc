import Foundation
import XCTest
@testable import PlusRFB

/// The modulus made ready once, and the ordinary product and sum: against
/// the arithmetic of one limb, and by identities between them and
/// `BigUInt.modPow` at the sizes a login uses.
final class MontgomeryModulusTests: XCTestCase {
    private var random = SplitMix64(seed: 0x6c_7a_11)

    private func value(limbs: Int) -> BigUInt {
        BigUInt(limbs: (0..<limbs).map { _ in random.next() })
    }

    /// A value below `modulus`, in as many limbs.
    private func below(_ modulus: BigUInt) -> BigUInt {
        var limbs = (0..<modulus.limbs.count).map { _ in random.next() }
        limbs[limbs.count - 1] %= max(1, modulus.limbs[limbs.count - 1])
        return BigUInt(limbs: limbs)
    }

    private func oddModulus(limbs: Int) -> BigUInt {
        var limbs = (0..<limbs).map { _ in random.next() }
        limbs[0] |= 1
        limbs[limbs.count - 1] |= 1 << 63
        return BigUInt(limbs: limbs)
    }

    func testOneLimbAgainstTheMachinesArithmetic() throws {
        for _ in 0..<500 {
            let m = (random.next() >> 2) | 1 | (1 << 61)
            let modulus = try XCTUnwrap(MontgomeryModulus(BigUInt(m)))
            let a = random.next() % m
            let b = random.next() % m
            let product = a.multipliedFullWidth(by: b)
            let expected = m.dividingFullWidth((product.high, product.low)).remainder
            XCTAssertEqual(modulus.multiply(BigUInt(a), BigUInt(b)), BigUInt(expected))
            XCTAssertEqual(modulus.subtract(BigUInt(a), BigUInt(b)), BigUInt(a >= b ? a - b : m - (b - a)))
            XCTAssertEqual(modulus.add(BigUInt(a), BigUInt(b)), BigUInt((a + b) % m))
            let wide = random.next()
            XCTAssertEqual(modulus.reduce(BigUInt(limbs: [wide, 0, 0])), BigUInt(wide % m))
        }
        XCTAssertNil(MontgomeryModulus(BigUInt(1)))
        XCTAssertNil(MontgomeryModulus(BigUInt(10)))
    }

    func testIdentitiesAtTheSizeOfALogin() throws {
        let m = oddModulus(limbs: 64)
        let modulus = try XCTUnwrap(MontgomeryModulus(m))
        for _ in 0..<4 {
            let a = below(m)
            let b = below(m)
            let x = value(limbs: 8)
            let y = value(limbs: 8)
            // a b = a^1 b^1 through modPow; (a + b) - b = a.
            XCTAssertEqual(modulus.subtract(modulus.add(a, b), b), a)
            XCTAssertEqual(modulus.add(modulus.subtract(a, b), b), a)
            XCTAssertEqual(modulus.multiply(a, a), BigUInt.modPow(base: a, exponent: BigUInt(2), modulus: m, shouldStop: { false }))
            // g^x g^y = g^(x + y), with the sum not reduced.
            let gx = try XCTUnwrap(modulus.power(a, x, shouldStop: { false }))
            let gy = try XCTUnwrap(modulus.power(a, y, shouldStop: { false }))
            XCTAssertEqual(modulus.multiply(gx, gy), modulus.power(a, BigUInt.sum(x, y), shouldStop: { false }))
            // (g^x)^y = g^(x y), with the product not reduced.
            XCTAssertEqual(modulus.power(gx, y, shouldStop: { false }), modulus.power(a, BigUInt.product(x, y), shouldStop: { false }))
            // The product of two values below m, reduced, is their product
            // modulo m.
            XCTAssertEqual(modulus.reduce(BigUInt.product(a, b)), modulus.multiply(a, b))
            // The context's power is modPow's.
            XCTAssertEqual(modulus.power(a, x, shouldStop: { false }),
                           BigUInt.modPow(base: a, exponent: x, modulus: m, shouldStop: { false }))
        }
    }

    func testTheProductAndTheSumOfOrdinaryNumbers() {
        let all = UInt64.max
        XCTAssertEqual(BigUInt.product(BigUInt(all), BigUInt(all)).limbs, [1, all - 1])
        XCTAssertEqual(BigUInt.sum(BigUInt(limbs: [all, all]), BigUInt(1)).limbs, [0, 0, 1])
        XCTAssertEqual(BigUInt.product(BigUInt(limbs: [0, 1]), BigUInt(limbs: [3])), BigUInt(limbs: [0, 3]))
    }

    /// Design 3.4: one unoptimised 4,096-bit power with a 512-bit exponent
    /// stays under half a second (measured about 50 ms on an M4).
    func testTheTimeOfOnePowerOfALogin() throws {
        let m = oddModulus(limbs: 64)
        let modulus = try XCTUnwrap(MontgomeryModulus(m))
        let base = below(m)
        let exponent = value(limbs: 8)
        let start = Date()
        _ = modulus.power(base, exponent, shouldStop: { false })
        let seconds = Date().timeIntervalSince(start)
        print("montgomery-power-512: \(String(format: "%.3f", seconds)) s")
        XCTAssertLessThan(seconds, 0.5)
    }
}
