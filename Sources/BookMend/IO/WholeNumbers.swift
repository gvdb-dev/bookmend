/// A time or size worked out from a file's numbers can be anything: infinite, not a number, or
/// too large for the integer it goes in. Each such conversion goes through here, and a value
/// that does not fit is nil, never a trap. The caller says what nil means for that book.
extension FixedWidthInteger {
    /// `value` rounded by `rule`, or nil when the result is not finite or does not fit.
    init?(rounding value: Double, _ rule: FloatingPointRoundingRule = .toNearestOrAwayFromZero) {
        self.init(exactly: value.rounded(rule))
    }
}
