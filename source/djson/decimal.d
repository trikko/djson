/++ Exact decimal to double conversion, the slow path of the number parser.

    Used only when the fast paths cannot decide: more than 19 significant digits, subnormal
    results, exponents outside the Eisel-Lemire table. The number is kept as a big decimal
    (up to 800 digits, then a "truncated" flag) and scaled by powers of two until it can be
    rounded to 53 bits, as in Go's strconv and fast_float's simple decimal conversion: always
    correctly rounded (to nearest, ties to even), independent of the C locale. ++/
module djson.decimal;

private enum maxDigits = 800;
private enum maxShift = 60;  // n*10 + 9 must fit in 64 bits while shifting

private struct Decimal {
    ubyte[maxDigits] d;  // digits, 0-9, most significant first
    int nd;              // number of digits used
    int dp;              // decimal point: value is 0.d[0..nd] * 10^dp
    bool trunc;          // nonzero digits were dropped after d[0..nd]

    void trim() @safe pure nothrow @nogc {
        while (nd > 0 && d[nd - 1] == 0) nd--;
        if (nd == 0) dp = 0;
    }

    // value * 2^k, 0 < k <= maxShift
    void leftShift(uint k) @safe pure nothrow @nogc {
        immutable delta = cast(int)(k / 3 + 1); // upper bound of the new digits: 2^k < 10^(k/3+1)
        int r = nd - 1;
        int w = nd + delta;
        ulong n = 0;
        for (; r >= 0; r--) {
            n += cast(ulong)d[r] << k;
            immutable quo = n / 10, rem = n - 10 * quo;
            w--;
            if (w < maxDigits) d[w] = cast(ubyte)rem;
            else if (rem != 0) trunc = true;
            n = quo;
        }
        while (n > 0) {
            immutable quo = n / 10, rem = n - 10 * quo;
            w--;
            if (w < maxDigits) d[w] = cast(ubyte)rem;
            else if (rem != 0) trunc = true;
            n = quo;
        }
        // the digits are now in d[w .. min(nd + delta, maxDigits)]
        int end = nd + delta;
        if (end > maxDigits) end = maxDigits;
        if (w > 0) {
            foreach (i; w .. end) d[i - w] = d[i];
        }
        nd = end - w;
        dp += delta - w;
        trim();
    }

    // value / 2^k, 0 < k <= maxShift
    void rightShift(uint k) @safe pure nothrow @nogc {
        int r = 0, w = 0;
        ulong n = 0;
        for (; (n >> k) == 0; r++) {
            if (r >= nd) {
                if (n == 0) { nd = 0; dp = 0; return; }
                while ((n >> k) == 0) { n *= 10; r++; }
                break;
            }
            n = n * 10 + d[r];
        }
        dp -= r - 1;
        immutable ulong mask = (1UL << k) - 1;
        for (; r < nd; r++) {
            immutable dig = n >> k;
            n &= mask;
            d[w++] = cast(ubyte)dig;
            n = n * 10 + d[r];
        }
        while (n > 0) {
            immutable dig = n >> k;
            n &= mask;
            if (w < maxDigits) d[w++] = cast(ubyte)dig;
            else if (dig > 0) trunc = true;
            n *= 10;
        }
        nd = w;
        trim();
    }

    void shift(int k) @safe pure nothrow @nogc {
        if (nd == 0) return;
        if (k > 0) {
            while (k > maxShift) { leftShift(maxShift); k -= maxShift; }
            leftShift(k);
        } else if (k < 0) {
            while (k < -maxShift) { rightShift(maxShift); k += maxShift; }
            rightShift(-k);
        }
    }

    // Whether rounding the digits to the first `n` ones goes up (ties to even)
    bool shouldRoundUp(int n) const @safe pure nothrow @nogc {
        if (n < 0 || n >= nd) return false;
        if (d[n] == 5 && n + 1 == nd) {  // exactly halfway, unless digits were dropped
            if (trunc) return true;
            return n > 0 && (d[n - 1] & 1) == 1;
        }
        return d[n] >= 5;
    }

    // The integer part, rounded
    ulong roundedInteger() const @safe pure nothrow @nogc {
        if (dp > 20) return ulong.max;
        ulong n = 0;
        int i = 0;
        for (; i < dp && i < nd; i++) n = n * 10 + d[i];
        for (; i < dp; i++) n *= 10;
        if (shouldRoundUp(dp)) n++;
        return n;
    }
}

/++ Converts an already validated JSON number to the nearest double. Out of range values give
    ±0.0 or ±infinity. ++/
package double decimalToDouble(scope const(char)[] s) @trusted pure nothrow @nogc {
    Decimal dec;
    size_t i = 0;
    bool neg = false;
    if (i < s.length && s[i] == '-') { neg = true; i++; }

    bool sawDot = false;
    for (; i < s.length; i++) {
        immutable c = s[i];
        if (c == '.') { sawDot = true; dec.dp = dec.nd; continue; }
        if (c < '0' || c > '9') break;
        if (c == '0' && dec.nd == 0) { dec.dp--; continue; }  // leading zeros
        if (dec.nd < maxDigits) dec.d[dec.nd++] = cast(ubyte)(c - '0');
        else if (c != '0') dec.trunc = true;
    }
    if (!sawDot) dec.dp = dec.nd;

    if (i < s.length && (s[i] == 'e' || s[i] == 'E')) {
        i++;
        bool expNeg = false;
        if (i < s.length && (s[i] == '+' || s[i] == '-')) { expNeg = s[i] == '-'; i++; }
        int e = 0;
        for (; i < s.length && s[i] >= '0' && s[i] <= '9'; i++)
            if (e < 10_000) e = e * 10 + (s[i] - '0');
        dec.dp += expNeg ? -e : e;
    }

    enum int mantBits = 52, expBits = 11, bias = -1023;
    static immutable int[9] powTab = [1, 3, 6, 9, 13, 16, 19, 23, 26];

    ulong mant;
    int exp;
    bool overflow = false;

    if (dec.nd == 0 || dec.dp < -330) {
        mant = 0;
        exp = bias;
    } else if (dec.dp > 310) {
        overflow = true;
    } else {
        exp = 0;
        // Scale to [0.5, 1)
        while (dec.dp > 0) {
            immutable n = dec.dp >= powTab.length ? 27 : powTab[dec.dp];
            dec.shift(-n);
            exp += n;
        }
        while (dec.dp < 0 || (dec.dp == 0 && dec.d[0] < 5)) {
            immutable n = -dec.dp >= powTab.length ? 27 : powTab[-dec.dp];
            dec.shift(n);
            exp -= n;
        }
        exp--;  // now [1, 2)

        if (exp < bias + 1) {  // subnormal: fewer mantissa bits
            immutable n = bias + 1 - exp;
            dec.shift(-n);
            exp += n;
        }
        if (exp - bias >= (1 << expBits) - 1) {
            overflow = true;
        } else {
            dec.shift(1 + mantBits);
            mant = dec.roundedInteger();
            if (mant == (2UL << mantBits)) {  // rounding carried into a new bit
                mant >>= 1;
                exp++;
                if (exp - bias >= (1 << expBits) - 1) overflow = true;
            }
            if (!overflow && (mant & (1UL << mantBits)) == 0) exp = bias;  // subnormal or zero
        }
    }

    if (overflow) {
        mant = 0;
        exp = (1 << expBits) - 1 + bias;
    }

    ulong bits = mant & ((1UL << mantBits) - 1);
    bits |= cast(ulong)((exp - bias) & ((1 << expBits) - 1)) << mantBits;
    if (neg) bits |= 1UL << 63;
    return *cast(double*)&bits;
}

unittest {
    static ulong bitsOf(double d) @trusted { return *cast(ulong*)&d; }
    static void check(string s, ulong expected) {
        immutable got = bitsOf(decimalToDouble(s));
        assert(got == expected, s);
    }
    check("0", 0);
    check("-0.0", 0x8000_0000_0000_0000);
    check("1", 0x3FF0_0000_0000_0000);
    check("1e-10000", 0);
    check("-1e-10000", 0x8000_0000_0000_0000);
    check("1e-214748364", 0);
    check("1e400", 0x7FF0_0000_0000_0000);
    check("-1e400", 0xFFF0_0000_0000_0000);
    check("4.9406564584124654e-324", 1);
    check("2.4703282292062327e-324", 0);   // below half the smallest subnormal
    check("2.4703282292062328e-324", 1);   // above it
    check("2.2250738585072011e-308", 0x000F_FFFF_FFFF_FFFF);
    check("2.2250738585072012e-308", 0x0010_0000_0000_0000);
    check("2.22507385850720113605740979670913197593481954635164564e-308", 0x000F_FFFF_FFFF_FFFF);
    check("2.22507385850720113605740979670913197593481954635164565e-308", 0x0010_0000_0000_0000);
    check("0.999999999999999944488848768742172978818416595458984375", 0x3FF0_0000_0000_0000);
    check("0.999999999999999944488848768742172978818416595458984374", 0x3FEF_FFFF_FFFF_FFFF);
    check("1.00000000000000011102230246251565404236316680908203125", 0x3FF0_0000_0000_0000);
    check("1.00000000000000011102230246251565404236316680908203126", 0x3FF0_0000_0000_0001);
    check("7205759403792793199999e-5", 0x436F_FFFF_FFFF_FFFF);
    check("7205759403792793200001e-5", 0x4370_0000_0000_0000);
    check("1.7976931348623157e308", 0x7FEF_FFFF_FFFF_FFFF);
    check("1.7976931348623158e308", 0x7FEF_FFFF_FFFF_FFFF); // rounds down to max
    check("1.7976931348623159e308", 0x7FF0_0000_0000_0000); // past the halfway point: infinity
    check("0.017976931348623157e+310", 0x7FEF_FFFF_FFFF_FFFF);
}
