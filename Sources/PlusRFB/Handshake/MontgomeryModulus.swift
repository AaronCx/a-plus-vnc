import Foundation

/// One odd modulus, made ready once for a whole key agreement: its
/// Montgomery constant and the square of its radix, which `BigUInt.modPow`
/// would otherwise work out for every power. A login that raises numbers
/// to three powers modulo one prime, and multiplies and subtracts modulo it,
/// makes one of these.
///
/// What it adds to `BigUInt` is what such a login needs beyond the account
/// login of rfb.md 15: a product and a difference modulo the prime, a value
/// of any length reduced modulo it, and the ordinary product and sum of
/// numbers that are not reduced. Every value it returns has as many limbs as
/// the modulus. Its own memory is zeroed when it goes.
///
/// Not `Sendable`: its operations share one scratch block, so one
/// computation on one thread owns it.
package final class MontgomeryModulus {
    /// Limbs of the modulus.
    package let count: Int
    private let modulus: BigUInt
    /// The modulus, R^2 mod m, the scratch of a multiplication, and two
    /// operands, in one block.
    private let block: UnsafeMutablePointer<UInt64>
    private let total: Int
    private let m0inv: UInt64

    private var m: UnsafeMutablePointer<UInt64> { block }
    private var radixSquared: UnsafeMutablePointer<UInt64> { block + count }
    private var scratch: UnsafeMutablePointer<UInt64> { block + 2 * count }
    private var left: UnsafeMutablePointer<UInt64> { block + 3 * count + 2 }
    private var right: UnsafeMutablePointer<UInt64> { block + 4 * count + 2 }

    /// Nil unless the modulus is odd and above 1.
    package init?(_ modulus: BigUInt) {
        guard modulus.isOdd, BigUInt(1) < modulus else { return nil }
        self.modulus = modulus
        count = modulus.limbs.count
        total = 5 * count + 2
        block = UnsafeMutablePointer<UInt64>.allocate(capacity: total)
        block.initialize(repeating: 0, count: total)
        for index in 0..<count { block[index] = modulus.limbs[index] }
        m0inv = Montgomery.negativeInverse(of: block[0])
        Montgomery.radixSquared(into: block + count, modulus: UnsafePointer(block), n: count,
                                scratch: block + 2 * count)
    }

    deinit {
        _ = memset_s(block, total * MemoryLayout<UInt64>.stride, 0, total * MemoryLayout<UInt64>.stride)
        block.deallocate()
    }

    /// `base` to the power `exponent` modulo the modulus, with every
    /// property of `BigUInt.modPow`; the exponent is used at its own length,
    /// so a short one costs less. Nil when the base is not below the modulus
    /// or `shouldStop` says so.
    package func power(_ base: BigUInt, _ exponent: BigUInt, shouldStop: () -> Bool) -> BigUInt? {
        let squared = BigUInt(limbs: (0..<count).map { radixSquared[$0] })
        return BigUInt.modPow(base: base, exponent: exponent, modulus: modulus, radixSquared: squared,
                              shouldStop: shouldStop)
    }

    /// a times b modulo the modulus; both below it.
    package func multiply(_ a: BigUInt, _ b: BigUInt) -> BigUInt {
        load(a, into: left)
        load(b, into: right)
        // a b / R, then times R^2 / R: a b.
        Montgomery.multiply(left, UnsafePointer(left), UnsafePointer(right), UnsafePointer(m), m0inv, count, scratch)
        Montgomery.multiply(left, UnsafePointer(left), UnsafePointer(radixSquared), UnsafePointer(m), m0inv, count,
                            scratch)
        return take(left)
    }

    /// a less b modulo the modulus; both below it. The modulus is added back
    /// under a mask, not a branch.
    package func subtract(_ a: BigUInt, _ b: BigUInt) -> BigUInt {
        load(a, into: left)
        load(b, into: right)
        var borrow: UInt64 = 0
        for index in 0..<count {
            let first = left[index].subtractingReportingOverflow(right[index])
            let second = first.partialValue.subtractingReportingOverflow(borrow)
            left[index] = second.partialValue
            borrow = (first.overflow ? 1 : 0) | (second.overflow ? 1 : 0)
        }
        let mask = 0 &- borrow
        var carry: UInt64 = 0
        for index in 0..<count {
            let first = left[index].addingReportingOverflow(m[index] & mask)
            let second = first.partialValue.addingReportingOverflow(carry)
            left[index] = second.partialValue
            carry = (first.overflow ? 1 : 0) | (second.overflow ? 1 : 0)
        }
        return take(left)
    }

    /// a plus b modulo the modulus; both below it. The modulus is taken off
    /// under a mask, not a branch.
    package func add(_ a: BigUInt, _ b: BigUInt) -> BigUInt {
        load(a, into: left)
        load(b, into: right)
        var carry: UInt64 = 0
        for index in 0..<count {
            let first = left[index].addingReportingOverflow(right[index])
            let second = first.partialValue.addingReportingOverflow(carry)
            left[index] = second.partialValue
            carry = (first.overflow ? 1 : 0) | (second.overflow ? 1 : 0)
        }
        var borrow: UInt64 = 0
        for index in 0..<count {
            let first = left[index].subtractingReportingOverflow(m[index])
            let second = first.partialValue.subtractingReportingOverflow(borrow)
            right[index] = second.partialValue
            borrow = (first.overflow ? 1 : 0) | (second.overflow ? 1 : 0)
        }
        // The difference when the sum was at least m.
        let keep = 0 &- (carry | (borrow ^ 1))
        for index in 0..<count { left[index] = (left[index] & ~keep) | (right[index] & keep) }
        return take(left)
    }

    /// A value of any length modulo the modulus, one bit at a time from the
    /// top, by doubling and a subtraction kept or not under a mask. Slow,
    /// and only needed where a digest is longer than the modulus, as in a
    /// small group of test vectors.
    package func reduce(_ wide: BigUInt) -> BigUInt {
        let value = left
        let difference = right
        for index in 0..<count { value[index] = 0 }
        for limb in wide.limbs.reversed() {
            var bit = 63
            while bit >= 0 {
                var carry = (limb >> UInt64(bit)) & 1
                for index in 0..<count {
                    let word = value[index]
                    value[index] = word << 1 | carry
                    carry = word >> 63
                }
                var borrow: UInt64 = 0
                for index in 0..<count {
                    let first = value[index].subtractingReportingOverflow(m[index])
                    let second = first.partialValue.subtractingReportingOverflow(borrow)
                    difference[index] = second.partialValue
                    borrow = (first.overflow ? 1 : 0) | (second.overflow ? 1 : 0)
                }
                // Keep the difference when twice the value was at least m.
                let keep = 0 &- (carry | (borrow ^ 1))
                for index in 0..<count { value[index] = (value[index] & ~keep) | (difference[index] & keep) }
                bit -= 1
            }
        }
        return take(value)
    }

    private func load(_ value: BigUInt, into target: UnsafeMutablePointer<UInt64>) {
        for index in 0..<count { target[index] = index < value.limbs.count ? value.limbs[index] : 0 }
    }

    /// The limbs at `source` as a value, and the place zeroed.
    private func take(_ source: UnsafeMutablePointer<UInt64>) -> BigUInt {
        let result = BigUInt(limbs: (0..<count).map { source[$0] })
        _ = memset_s(source, count * MemoryLayout<UInt64>.stride, 0, count * MemoryLayout<UInt64>.stride)
        _ = memset_s(scratch, (count + 2) * MemoryLayout<UInt64>.stride, 0, (count + 2) * MemoryLayout<UInt64>.stride)
        _ = memset_s(right, count * MemoryLayout<UInt64>.stride, 0, count * MemoryLayout<UInt64>.stride)
        return result
    }
}

extension BigUInt {
    /// The ordinary product, in as many limbs as the two together.
    package static func product(_ a: BigUInt, _ b: BigUInt) -> BigUInt {
        var result = [UInt64](repeating: 0, count: a.limbs.count + b.limbs.count)
        for i in 0..<a.limbs.count {
            var carry: UInt64 = 0
            for j in 0..<b.limbs.count {
                let p = a.limbs[i].multipliedFullWidth(by: b.limbs[j])
                let s1 = p.low.addingReportingOverflow(result[i + j])
                let s2 = s1.partialValue.addingReportingOverflow(carry)
                result[i + j] = s2.partialValue
                carry = p.high &+ (s1.overflow ? 1 : 0) &+ (s2.overflow ? 1 : 0)
            }
            result[i + b.limbs.count] = carry
        }
        return BigUInt(limbs: result)
    }

    /// The ordinary sum, in one limb more than the longer of the two.
    package static func sum(_ a: BigUInt, _ b: BigUInt) -> BigUInt {
        let count = max(a.limbs.count, b.limbs.count)
        var result = [UInt64](repeating: 0, count: count + 1)
        var carry: UInt64 = 0
        for index in 0..<count {
            let x = index < a.limbs.count ? a.limbs[index] : 0
            let y = index < b.limbs.count ? b.limbs[index] : 0
            let s1 = x.addingReportingOverflow(y)
            let s2 = s1.partialValue.addingReportingOverflow(carry)
            result[index] = s2.partialValue
            carry = (s1.overflow ? 1 : 0) &+ (s2.overflow ? 1 : 0)
        }
        result[count] = carry
        return BigUInt(limbs: result)
    }
}
