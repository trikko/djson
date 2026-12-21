/*
MIT License

Copyright (c) 2026 Andrea Fontana

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
*/

/++ Shortest round-trip conversion of doubles to decimal text, with the Schubfach algorithm
    (R. Giulietti, "The Schubfach way to render doubles", 2020), following the 64-bit
    implementation of A. Bolz (Drachennest). The result is the shortest decimal that parses back
    to the same double, and among those the closest to its exact value. ++/
module djson.dtoa;

import djson.pow10 : pow10Table, pow10MinExponent;
import djson.parser : mul128;

/++ A positive decimal `digits * 10^exponent`. ++/
package struct Decimal {
    ulong digits;
    int exponent;
}

/++ Upper 64 bits of `g * cp` (with `g` a 128-bit fraction), rounded to odd. ++/
pragma(inline, true)
private ulong roundToOdd(ref const ulong[2] g, ulong cp) @safe pure nothrow @nogc {
    immutable x = mul128(g[1], cp); // [low, high]
    immutable y = mul128(g[0], cp);
    immutable z = y[0] + x[1];
    immutable carry = z < y[0] ? 1 : 0;
    return (y[1] + carry) | (z > 1 ? 1 : 0);
}

/++ Shortest decimal of a finite, strictly positive double. ++/
package Decimal toDecimal(double v) @trusted pure nothrow @nogc {
    immutable bits = *cast(ulong*)&v;
    immutable ulong fraction = bits & ((1UL << 52) - 1);
    immutable uint biased = cast(uint)(bits >> 52) & 0x7FF;

    ulong c;
    int q;
    if (biased != 0) {
        c = (1UL << 52) | fraction;
        q = cast(int)biased - 1075;
        // Small integers are exact
        if (q <= 0 && -q < 53 && (c & ((1UL << -q) - 1)) == 0) return Decimal(c >> -q, 0);
    } else {
        c = fraction;
        q = 1 - 1075;
    }

    immutable isEven = (c & 1) == 0;
    immutable lowerCloser = fraction == 0 && biased > 1; // the gap below is half the one above

    immutable ulong cbl = 4 * c - 2 + (lowerCloser ? 1 : 0);
    immutable ulong cb = 4 * c;
    immutable ulong cbr = 4 * c + 2;

    // (q * 1262611) >> 22 == floor(log10(2^q)), (q * 1262611 - 524031) >> 22 == floor(log10(3/4 2^q))
    immutable int k = (q * 1262611 - (lowerCloser ? 524031 : 0)) >> 22;
    // floor(log2(10^-k)) == (-k * 1741647) >> 19
    immutable int h = q + ((-k * 1741647) >> 19) + 1;

    const g = pow10Table[-k - pow10MinExponent];
    immutable vbl = roundToOdd(g, cbl << h);
    immutable vb = roundToOdd(g, cb << h);
    immutable vbr = roundToOdd(g, cbr << h);

    // Rounding interval, closed if the significand is even (round half to even when parsing)
    immutable ulong lower = vbl + (isEven ? 0 : 1);
    immutable ulong upper = vbr - (isEven ? 0 : 1);

    immutable ulong s = vb / 4;
    if (s >= 10) {
        // One digit less, if exactly one of the two candidates is in the interval
        immutable ulong sp = s / 10;
        immutable upInside = lower <= 40 * sp;
        immutable wpInside = 40 * sp + 40 <= upper;
        if (upInside != wpInside) return Decimal(sp + (wpInside ? 1 : 0), k + 1);
    }

    immutable uInside = lower <= 4 * s;
    immutable wInside = 4 * s + 4 <= upper;
    if (uInside != wInside) return Decimal(s + (wInside ? 1 : 0), k);

    // Both are in the interval: take the closest, ties to even
    immutable ulong mid = 4 * s + 2;
    immutable roundUp = vb > mid || (vb == mid && (s & 1) != 0);
    return Decimal(s + (roundUp ? 1 : 0), k);
}

/++ Writes a finite, nonzero double into `buf` and returns the text with the shortest digits
    that round-trip: fixed notation for decimal exponents from -4 to 16, scientific otherwise,
    with the exponent written in full and no `+` (`1.5e-7`, `1e21`). The text always reads back
    as a non-integer: integral values in fixed notation get `.0` (`3.0`). ++/
package char[] formatDouble(double d, return ref char[32] buf) @safe pure nothrow @nogc {
    size_t o = 0;
    if (d < 0) {
        buf[o++] = '-';
        d = -d;
    }
    auto dec = toDecimal(d);
    while (dec.digits % 10 == 0) { // never 0: d is nonzero
        dec.digits /= 10;
        dec.exponent++;
    }

    char[20] ds;
    size_t start = ds.length;
    for (ulong u = dec.digits; u != 0; u /= 10) ds[--start] = cast(char)('0' + u % 10);
    const digits = ds[start .. $];
    immutable n = cast(int)digits.length;
    immutable x = dec.exponent + n - 1; // exponent of the leading digit

    if (x < -4 || x >= 17) {
        buf[o++] = digits[0];
        if (n > 1) {
            buf[o++] = '.';
            buf[o .. o + n - 1] = digits[1 .. $];
            o += n - 1;
        }
        buf[o++] = 'e';
        if (x < 0) buf[o++] = '-';
        immutable ax = x < 0 ? -x : x;
        if (ax >= 100) buf[o++] = cast(char)('0' + ax / 100);
        if (ax >= 10) buf[o++] = cast(char)('0' + ax / 10 % 10);
        buf[o++] = cast(char)('0' + ax % 10);
    } else if (x >= 0) {
        if (n <= x + 1) {
            buf[o .. o + n] = digits[];
            o += n;
            foreach (_; 0 .. x + 1 - n) buf[o++] = '0';
            buf[o++] = '.';
            buf[o++] = '0';
        } else {
            buf[o .. o + x + 1] = digits[0 .. x + 1];
            o += x + 1;
            buf[o++] = '.';
            buf[o .. o + n - x - 1] = digits[x + 1 .. $];
            o += n - x - 1;
        }
    } else {
        buf[o++] = '0';
        buf[o++] = '.';
        foreach (_; 0 .. -x - 1) buf[o++] = '0';
        buf[o .. o + n] = digits[];
        o += n;
    }
    return buf[0 .. o];
}

// Shortest digits, checked against Python's repr (itself verified against several million values)
unittest {
    static struct Vector { ulong bits; ulong digits; int exponent; }
    static immutable Vector[] vectors = [
        Vector(0x3FB999999999999AUL, 1UL, -1),
        Vector(0x3FC999999999999AUL, 2UL, -1),
        Vector(0x3FD3333333333333UL, 3UL, -1),
        Vector(0x3FD5555555555555UL, 3333333333333333UL, -16),
        Vector(0x3FE5555555555555UL, 6666666666666666UL, -16),
        Vector(0x3FD3333333333334UL, 30000000000000004UL, -17),
        Vector(0x3FF8000000000000UL, 15UL, -1),
        Vector(0x3E90C6F7A0B5ED8DUL, 25UL, -8),
        Vector(0x3EE4F8B588E368F1UL, 1UL, -5),
        Vector(0x3F23A92A30553261UL, 15UL, -5),
        Vector(0x3F50624DD2F1A9FCUL, 1UL, -3),
        Vector(0x405EDD2F1A9FBE77UL, 123456UL, -3),
        Vector(0x444B1AE4D6E2EF50UL, 1UL, 21),
        Vector(0x7E41EB2D66005835UL, 15UL, 299),
        Vector(0x7FEFFFFFFFFFFFFFUL, 17976931348623157UL, 292),
        Vector(0x0010000000000000UL, 22250738585072014UL, -324),
        Vector(0x000FFFFFFFFFFFFFUL, 2225073858507201UL, -323),
        Vector(0x0000000000000001UL, 5UL, -324),
        Vector(0x0000000000000002UL, 1UL, -323),
        Vector(0x0000000000000064UL, 494UL, -324),
        Vector(0x4340000000000000UL, 9007199254740992UL, 0),
        Vector(0x43118B54F22AEB02UL, 12345678901234565UL, -1),
        Vector(0x4345EE2A2EB5A5C4UL, 12345678901234568UL, 0),
        Vector(0x43E02207973F6440UL, 93UL, 17),
        Vector(0x44B52D02C7E14AF6UL, 1UL, 23),
        Vector(0x447C7E83209E90B2UL, 841UL, 19),
        Vector(0x4830F0CF064DD592UL, 5764607523034235UL, 24),
        Vector(0x3CEB82417313D18EUL, 30540915552587736UL, -31),
        Vector(0x3E7AD7F29ABCAF48UL, 1UL, -7),
        Vector(0x40FE240B33333333UL, 1234567UL, -1),
        Vector(0x4059200000000000UL, 1005UL, -1),
        Vector(0x3F1A36E2EB1C432DUL, 1UL, -4),
        Vector(0x3F1A36E2EB1C432CUL, 9999999999999999UL, -20),
        Vector(0x4376345785D8A000UL, 1UL, 17),
        Vector(0x4011666666666666UL, 435UL, -2),
        Vector(0x40D7C760DC239827UL, 2434951343622073UL, -11),
        Vector(0x62FF233C65252B7FUL, 7344517782044138UL, 153),
        Vector(0x0010000000000000UL, 22250738585072014UL, -324),
        Vector(0x0000000000000003UL, 15UL, -324),
        Vector(0x7FE0000000000000UL, 898846567431158UL, 293),
        Vector(0x4340000000000001UL, 9007199254740994UL, 0),
        Vector(0x45EDD4243CEB3FFDUL, 73852229500215054UL, 12),
        Vector(0x2858D8DA8B529B4AUL, 25224182338784825UL, -130),
        Vector(0x5A9ED6FD5EB561A4UL, 334017925258627UL, 114),
        Vector(0x3E56E4A79A9A80FDUL, 2132093760451485UL, -23),
        Vector(0x452CAE3FA02F34A6UL, 17336394202303918UL, 9),
        Vector(0x46C2248F10C67FD9UL, 7359597267056962UL, 17),
        Vector(0x5A2A14A7035EFA25UL, 2206820458688185UL, 111),
        Vector(0x3E07E716D6645FA9UL, 6956599018921675UL, -25),
        Vector(0x43400E3B42650644UL, 903849461429364UL, 1),
        Vector(0x2C4589093BFD1D33UL, 20164258296093618UL, -111),
        Vector(0x4DE5C0E1FEE29476UL, 18327244038325132UL, 51),
        Vector(0x429F50ED78633074UL, 8608110483660113UL, -3),
        Vector(0x432D2835D6225675UL, 41034930077806665UL, -1),
        Vector(0x396AA72079F248B0UL, 41065201048376255UL, -48),
        Vector(0x571AFC78A399F82AUL, 40562097259862153UL, 95),
        Vector(0x2ED7CF61268ECC45UL, 4902549527826933UL, -98),
        Vector(0x29B42E51A2863A7FUL, 8592960288283803UL, -123),
        Vector(0x5B40E36DDE383784UL, 3746075325008222UL, 116),
        Vector(0x38F4B92485EF3430UL, 249446609493425UL, -48),
        Vector(0x20F82A04BDC2AE99UL, 7381989423282641UL, -165),
        Vector(0x3FE57C33EB1BE368UL, 6714114753695926UL, -16),
        Vector(0x3FB0645D4519CDE0UL, 640314382269973UL, -16),
        Vector(0x3FE8436C13D47A1CUL, 7582302462868173UL, -16),
        Vector(0x3FE2EA49AC2BD0E3UL, 5910995829313176UL, -16),
        Vector(0x3FD347F8263D98BEUL, 3012676595157123UL, -16),
        Vector(0x3F9FC18B696AC220UL, 31011751469749993UL, -18),
        Vector(0x3FEBB2662D13E5E5UL, 8655272369789456UL, -16),
        Vector(0x3FDE418564C20C08UL, 47274908866546683UL, -17),
        Vector(0x3FE7009B07AE3D89UL, 7188239240658031UL, -16),
        Vector(0x3FEC1F3C058CE943UL, 8788128002554817UL, -16),
    ];
    foreach (v; vectors) {
        double d = *cast(double*)&v.bits;
        auto dec = toDecimal(d);
        while (dec.digits % 10 == 0) { dec.digits /= 10; dec.exponent++; }
        assert(dec.digits == v.digits && dec.exponent == v.exponent);
    }
}

// Text layout, and round trip through the parser on random doubles
unittest {
    import std.random : Random, uniform;
    import djson.parser : parseJSONComplete;

    static string fmt(double d) { char[32] buf; return formatDouble(d, buf).idup; }
    assert(fmt(0.1) == "0.1");
    assert(fmt(-0.30000000000000004) == "-0.30000000000000004");
    assert(fmt(123.456) == "123.456");
    assert(fmt(0.0001) == "0.0001");
    assert(fmt(1.5e-5) == "1.5e-5");
    assert(fmt(1e21) == "1e21");
    assert(fmt(1.25e100) == "1.25e100");
    ulong one = 1;
    assert(fmt(*cast(double*)&one) == "5e-324"); // smallest subnormal
    assert(fmt(1.7976931348623157e308) == "1.7976931348623157e308");
    assert(fmt(1234567890123456.5) == "1234567890123456.5");
    assert(fmt(3.0) == "3.0" && fmt(-100.0) == "-100.0" && fmt(1e16) == "10000000000000000.0");
    assert(fmt(1e-300) == "1e-300" && fmt(2e-7) == "2e-7" && fmt(1.5e-10) == "1.5e-10");
    assert(fmt(12345678901234567.0) == "12345678901234568.0");
    assert(fmt(1e17) == "1e17"); // scientific from 10^17 on
    assert(fmt(1.5e17) == "1.5e17");
    assert(fmt(1e18 + 2048) == "1.000000000000002e18");

    auto rng = Random(11);
    foreach (_; 0 .. 100_000) {
        ulong bits = uniform!ulong(rng) & ~(1UL << 63);
        if ((bits >> 52) == 0x7FF || bits == 0) continue; // NaN, infinity, zero
        double d = *cast(double*)&bits;
        foreach (x; [d, -d]) {
            string text = fmt(x);
            assert(parseJSONComplete(text).get!double == x, text);
        }
    }
}
