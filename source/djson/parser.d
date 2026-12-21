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

/++ Internal and public parsing logic for djson.
    This module implements lazy parsing, skipping, and full eager parsing. ++/
module djson.parser;

import djson.value;
import djson.decimal : decimalToDouble;
import std.string;
import std.conv;
import std.array;
import std.exception;


/++ Main entry point to parse a JSON string.
    Returns a JValue that will be parsed lazily as fields are accessed. ++/
JValue parseJSON(string data) pure @safe {
    return JValue.mkUnparsed(data);
}

/++ Same as `parseJSON(string)`, for mutable or const input: the data is copied first,
    because the parsed tree keeps slices of it. ++/
JValue parseJSON(const(char)[] data) pure @safe {
    return parseJSON(data.idup);
}

/++ Helper function to strip leading JSON-standard whitespace.
    Whitespace includes space, tab, newline, and carriage return. ++/
pragma(inline, true)
package string stripJSONWhitespace(string s) @safe pure {
    if (s.length > 0 && s[0] > ' ') return s;
    size_t i = 0;
    while (i < s.length && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r')) {
        i++;
    }
    return s[i..$];
}

package void evaluateNode(JValue* v) @trusted {
    if (v.type != JType.Unparsed) return;
    
    string s = stripJSONWhitespace(v.unparsed.raw);
    if (s.length == 0) throw new JSONPartialException("Unexpected end of JSON");

    char c = s[0];
    if (c == '{') {
        v.type = JType.Object;
        v.obj.pairs = null;
        v.obj.unparsedData = s[1..$];
        v.obj.isFullyParsed = false;
        v.obj.hasPendingTail = false;
    } else if (c == '[') {
        v.type = JType.Array;
        v.arr.elements = null;
        v.arr.unparsedData = s[1..$];
        v.arr.isFullyParsed = false;
        v.arr.hasPendingTail = false;
    } else if (c == '"') {
        string currentS = s[1..$];
        string strVal = consumeString(currentS);
        s = currentS;
        v.type = JType.String;
        v.str = strVal;
    } else if (c == 't' || c == 'f') {
        if (s.startsWith("true")) {
            s = s[4..$];
            v.type = JType.Bool;
            v.boolean = true;
        } else if (s.startsWith("false")) {
            s = s[5..$];
            v.type = JType.Bool;
            v.boolean = false;
        } else {
            throwInvalidLiteral(s, c == 't' ? "true" : "false", "Invalid boolean");
        }
    } else if (c == 'n') {
        if (s.startsWith("null")) {
            s = s[4..$];
            v.type = JType.Null;
        } else {
            throwInvalidLiteral(s, "null", "Invalid null");
        }
    } else if (isDigitChar(c) || c == '-') {
        string currentS = s;
        consumeNumberInto(currentS, v);
        s = currentS;
        v.type = JType.Number;
    } else {
        throw new JSONSyntaxException("Invalid JSON token: " ~ c);
    }

    // Containers keep their tail in unparsedData (which overlaps primitive.tail)
    if (v.type != JType.Object && v.type != JType.Array) v.primitive.tail = s;
}

package bool parseNextPair(JValue* v) @trusted {
    if (v.type != JType.Object || v.obj.isFullyParsed) return false;

    if (v.obj.hasPendingTail) {
        // Last pair already registered: just advance past its (now complete) value
        string tail = v.obj.unparsedData;
        skipValue(tail);
        v.obj.unparsedData = tail;
        v.obj.hasPendingTail = false;
        return true;
    }
    
    string s = stripJSONWhitespace(v.obj.unparsedData);
    if (s.length == 0) {
        throw new JSONPartialException("Unterminated object");
    }
    
    if (s[0] == '}') {
        v.obj.isFullyParsed = true;
        v.obj.unparsedData = s[1..$]; // skip }
        return false;
    }
    
    if (v.obj.pairs.length > 0) {
        if (s[0] == ',') {
            s = stripJSONWhitespace(s[1..$]);
        } else {
            throw new JSONSyntaxException("Expected ',' between object entries");
        }
    }

    if (s.length == 0) {
        throw new JSONPartialException("Expected string as key");
    }
    if (s[0] != '"') {
        throw new JSONSyntaxException("Expected string as key");
    }
    
    s = s[1..$];
    string key = consumeString(s);
    
    s = stripJSONWhitespace(s);
    if (s.length == 0) {
        throw new JSONPartialException("Expected ':' after key");
    }
    if (s[0] != ':') {
        throw new JSONSyntaxException("Expected ':' after key");
    }
    s = stripJSONWhitespace(s[1..$]);
    
    // Now s points to the start of the value.
    // Wrap it as unparsed value.
    JValue child = JValue.mkUnparsed(s);
    
    // Strings, objects and arrays are delimited: register them even if still incomplete,
    // so that their already-received content can be navigated lazily.
    if (s.length > 0 && isDelimitedStart(s[0])) {
        string afterValue = s;
        try {
            skipValue(afterValue);
        } catch (JSONPartialException e) {
            appendChild(v.obj.pairs, JObject.Pair(key, child));
            v.obj.unparsedData = s;
            v.obj.hasPendingTail = true;
            return true;
        }
        s = afterValue;
    } else {
        // Skip to next token to update s for parent
        skipValue(s);
        
        if (stripJSONWhitespace(s).length == 0) {
            throw new JSONPartialException("Pending stream: value might be incomplete");
        }
    }
    
    appendChild(v.obj.pairs, JObject.Pair(key, child));
    v.obj.unparsedData = s;
    return true;
}

package bool parseNextElement(JValue* v) @trusted {
    if (v.type != JType.Array || v.arr.isFullyParsed) return false;

    if (v.arr.hasPendingTail) {
        // Last element already registered: just advance past it (now complete)
        string tail = v.arr.unparsedData;
        skipValue(tail);
        v.arr.unparsedData = tail;
        v.arr.hasPendingTail = false;
        return true;
    }
    
    string s = stripJSONWhitespace(v.arr.unparsedData);
    if (s.length == 0) {
        throw new JSONPartialException("Unterminated array");
    }
    
    if (s[0] == ']') {
        v.arr.isFullyParsed = true;
        v.arr.unparsedData = s[1..$]; // skip ]
        return false;
    }
    
    if (v.arr.elements.length > 0) {
        if (s[0] == ',') {
            s = stripJSONWhitespace(s[1..$]);
        } else {
            throw new JSONSyntaxException("Expected ',' between array entries");
        }
    }
    
    // s points to the start of the value.
    JValue child = JValue.mkUnparsed(s);
    
    // Strings, objects and arrays are delimited: register them even if still incomplete
    if (s.length > 0 && isDelimitedStart(s[0])) {
        string afterValue = s;
        try {
            skipValue(afterValue);
        } catch (JSONPartialException e) {
            appendChild(v.arr.elements, child);
            v.arr.unparsedData = s;
            v.arr.hasPendingTail = true;
            return true;
        }
        s = afterValue;
    } else {
        // Skip to next token to update s
        skipValue(s);
        
        if (stripJSONWhitespace(s).length == 0) {
            throw new JSONPartialException("Pending stream: value might be incomplete");
        }
    }
    
    appendChild(v.arr.elements, child);
    v.arr.unparsedData = s;
    
    return true;
}

/++ Throws JSONPartialException if `s` is a truncated prefix of `literal`, JSONSyntaxException otherwise. ++/
private void throwInvalidLiteral(string s, string literal, string msg) @safe {
    if (s.length < literal.length && literal.startsWith(s)) throw new JSONPartialException("Unterminated " ~ literal);
    throw new JSONSyntaxException(msg);
}

/++ Appends a child, reserving room for a few more on the first append to skip the early reallocations. ++/
pragma(inline, true)
private void appendChild(T)(ref T[] list, T child) @safe pure nothrow {
    if (list.length == 0) list.reserve(4);
    list ~= child;
}

/++ ASCII digit check on a `char` (std.ascii.isDigit takes a dchar and is not inlined across modules). ++/
pragma(inline, true)
package bool isDigitChar(char c) @safe pure nothrow @nogc {
    return c >= '0' && c <= '9';
}

/++ True if `c` opens a value whose end is explicitly delimited (string, object, array). ++/
pragma(inline, true)
private bool isDelimitedStart(char c) @safe pure nothrow @nogc {
    return c == '{' || c == '[' || c == '"';
}

/++  Skips the current JSON value and updates `s` to point after it.
     It works iteratively by maintaining depth. ++/
package void skipValue(ref string s) @trusted {
    skipValueImpl!swarSupported(s);
}

/++ Skips a value scanning eight bytes at a time within a 64-bit word ("SIMD within a register")
    where supported, or one byte at a time. Both variants accept and reject exactly the same
    inputs; the byte-by-byte one is package-visible so the tests can compare them. ++/
package void skipValueImpl(bool swar)(ref string s) @trusted {
    s = stripJSONWhitespace(s);
    if (s.length == 0) return;
    
    char c = s[0];
    if (c == '{' || c == '[') {
        static if (swar) {
            s = s[skipBlockSWAR(s) .. $];
            return;
        } else {
        // block skipping
        int depth = 0;
        size_t i = 0;
        bool inString = false;
        
        while(i < s.length) {
            char chr = s[i];
            if (inString) {
                if (chr == '\\') i++; // skip escaped char
                else if (chr == '"') inString = false;
            } else {
                if (chr == '"') inString = true;
                else if (chr == '{' || chr == '[') depth++;
                else if (chr == '}' || chr == ']') {
                    depth--;
                    if (depth == 0) {
                        s = s[i+1..$];
                        return;
                    }
                }
            }
            i++;
        }
        throw new JSONPartialException("Unterminated block during skip");
        }
    } else if (c == '"') {
        s = s[1..$];
        static if (swar) {
            immutable end = findStringEndSWAR!true(s, 0);
            if (end >= s.length) throw new JSONPartialException("Unterminated string");
            s = s[end + 1 .. $];
        } else {
            consumeStringImpl!false(s, false); // skips the string safely
        }
    } else if (c == 't') { // true
        if (s.length < 4) throw new JSONPartialException("Unterminated true");
        s = s[4..$];
    } else if (c == 'f') { // false
        if (s.length < 5) throw new JSONPartialException("Unterminated false");
        s = s[5..$];
    } else if (c == 'n') { // null
        if (s.length < 4) throw new JSONPartialException("Unterminated null");
        s = s[4..$];
    } else if (isDigitChar(c) || c == '-') { // number
        size_t i = scanNumber(s);
        s = s[i..$];
    } else {
        throw new JSONSyntaxException("Invalid character during skip: " ~ c);
    }
}

// SWAR helpers: bytes are tested eight at a time in a ulong. The lowest flagged byte of
// `(x - ones) & ~x & highs` is exactly the first zero byte of `x` (bytes above it may be false
// positives because of the borrow), so only the first match of a word is ever used.
version (LittleEndian) package enum swarSupported = true;
else package enum swarSupported = false;

private enum ulong swarOnes = 0x0101_0101_0101_0101UL;
private enum ulong swarHighs = 0x8080_8080_8080_8080UL;

pragma(inline, true)
private ulong swarLoad(const(char)* p) @system pure nothrow @nogc {
    import core.stdc.string : memcpy;
    ulong w;
    memcpy(&w, p, 8); // compiles to a single unaligned load
    return w;
}

/++ High bit set in the bytes of `w` equal to `c` (exact up to the first match). ++/
pragma(inline, true)
private ulong swarEq(ulong w, char c) @safe pure nothrow @nogc {
    immutable x = w ^ (swarOnes * c);
    return (x - swarOnes) & ~x & swarHighs;
}

/++ Index of the first byte from `s[i]` on that needs escaping in JSON output (`"`, `\\` or
    a control character), or `s.length` if there is none. ++/
package size_t findEscapeNeeded(string s, size_t i) @trusted pure nothrow @nogc {
    immutable n = s.length;
    static if (swarSupported) {
        import core.bitop : bsf;
        const p = s.ptr;
        while (i + 8 <= n) {
            immutable w = swarLoad(p + i);
            immutable m = swarEq(w, '"') | swarEq(w, '\\') | ((w - swarOnes * 0x20) & ~w & swarHighs);
            if (m) return i + (bsf(m) >> 3);
            i += 8;
        }
    }
    while (i < n && s[i] != '"' && s[i] != '\\' && s[i] >= 0x20) i++;
    return i;
}

/++ Index of the closing quote of the string starting at `s[i]` (just after the opening quote),
    or `s.length` if it is missing. Escapes are skipped; with `checkControl` an unescaped
    control character throws, like `consumeStringImpl`. ++/
private size_t findStringEndSWAR(bool checkControl)(string s, size_t i) @trusted {
    import core.bitop : bsf;
    immutable n = s.length;
    const p = s.ptr;
    while (true) {
        ulong m;
        while (i + 8 <= n) {
            immutable w = swarLoad(p + i);
            m = swarEq(w, '"') | swarEq(w, '\\');
            static if (checkControl) m |= (w - swarOnes * 0x20) & ~w & swarHighs;
            if (m) break;
            i += 8;
        }
        if (m) {
            i += bsf(m) >> 3;
        } else {
            while (i < n && s[i] != '"' && s[i] != '\\' && (!checkControl || s[i] >= 0x20)) i++;
            if (i >= n) return n;
        }
        char c = s[i];
        if (c == '"') return i;
        if (c == '\\') {
            i += 2;
            if (i >= n) return n;
            continue;
        }
        throw new JSONSyntaxException("Unescaped control character in string");
    }
}

/++ Length of the object or array at the start of `s`, closing bracket included. ++/
private size_t skipBlockSWAR(string s) @trusted {
    import core.bitop : bsf;
    immutable n = s.length;
    const p = s.ptr;
    size_t depth = 0;
    size_t i = 0;
    while (true) {
        // Next structural byte: '"', or a bracket ('[' and ']' become '{' and '}' with bit 5 set)
        ulong m;
        while (i + 8 <= n) {
            immutable w = swarLoad(p + i);
            immutable folded = w | (swarOnes * 0x20);
            m = swarEq(w, '"') | swarEq(folded, '{') | swarEq(folded, '}');
            if (m) break;
            i += 8;
        }
        if (m) {
            i += bsf(m) >> 3;
        } else {
            while (i < n && (s[i] | 0x20) != '{' && (s[i] | 0x20) != '}' && s[i] != '"') i++;
            if (i >= n) break;
        }
        char c = s[i];
        if (c == '"') {
            i = findStringEndSWAR!false(s, i + 1);
            if (i >= n) break;
        } else if ((c | 0x20) == '{') {
            depth++;
        } else if (--depth == 0) {
            return i + 1;
        }
        i++;
    }
    throw new JSONPartialException("Unterminated block during skip");
}

private size_t scanNumber(string s) @safe {
    size_t i = 0;
    if (i < s.length && s[i] == '-') i++;
    if (i < s.length && s[i] == '0') {
        i++;
    } else if (i < s.length && s[i] >= '1' && s[i] <= '9') {
        i++;
        while(i < s.length && isDigitChar(s[i])) i++;
    } else if (i >= s.length) {
        throw new JSONPartialException("Unterminated number");
    } else {
        throw new JSONSyntaxException("Invalid number format");
    }
    
    if (i < s.length && s[i] == '.') {
        i++;
        if (i >= s.length) throw new JSONPartialException("Unterminated number");
        if (!isDigitChar(s[i])) throw new JSONSyntaxException("Invalid number format: expected digit after .");
        while(i < s.length && isDigitChar(s[i])) i++;
    }
    if (i < s.length && (s[i] == 'e' || s[i] == 'E')) {
        i++;
        if (i < s.length && (s[i] == '+' || s[i] == '-')) i++;
        if (i >= s.length) throw new JSONPartialException("Unterminated number");
        if (!isDigitChar(s[i])) throw new JSONSyntaxException("Invalid number format: expected digit after e/E");
        while(i < s.length && isDigitChar(s[i])) i++;
    }
    return i;
}

private static immutable double[23] exactPowersOf10 = [
    1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11,
    1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22
];

/++ Full 64x64 -> 128 bit product, as [low, high]. ++/
pragma(inline, true)
package ulong[2] mul128(ulong a, ulong b) @trusted pure nothrow @nogc {
    version (LDC) {
        import ldc.llvmasm : __ir_pure;
        return __ir_pure!(`%a = zext i64 %0 to i128
            %b = zext i64 %1 to i128
            %m = mul i128 %a, %b
            %lo = trunc i128 %m to i64
            %s = lshr i128 %m, 64
            %hi = trunc i128 %s to i64
            %r0 = insertvalue [2 x i64] undef, i64 %lo, 0
            %r1 = insertvalue [2 x i64] %r0, i64 %hi, 1
            ret [2 x i64] %r1`, ulong[2])(a, b);
    } else {
        immutable ulong aLo = a & 0xFFFF_FFFF, aHi = a >> 32;
        immutable ulong bLo = b & 0xFFFF_FFFF, bHi = b >> 32;
        immutable ulong ll = aLo * bLo, lh = aLo * bHi, hl = aHi * bLo, hh = aHi * bHi;
        immutable ulong mid = (ll >> 32) + (lh & 0xFFFF_FFFF) + (hl & 0xFFFF_FFFF);
        return [(mid << 32) | (ll & 0xFFFF_FFFF), hh + (lh >> 32) + (hl >> 32) + (mid >> 32)];
    }
}

/++ Eisel-Lemire: correctly rounded w * 10^q for a nonzero exact decimal mantissa `w`.
    Follows the fast_float implementation; returns false (slow path) for results that would be
    subnormal or overflow, and for the rare products too close to call. ++/
private bool eiselLemire(ulong w, int q, out double result) @trusted pure nothrow @nogc {
    import core.bitop : bsr;
    import djson.pow5 : pow5Table, pow5MinExponent, pow5MaxExponent;

    if (q < pow5MinExponent || q > pow5MaxExponent) return false;

    immutable lz = 63 - bsr(w);
    w <<= lz;

    // 128-bit approximation of w * 5^q, refined with the low half of the table entry when the
    // bits that decide the rounding are all ones
    immutable pow5 = pow5Table[q - pow5MinExponent];
    ulong[2] product = mul128(w, pow5[0]);
    enum ulong precisionMask = ulong.max >> 55; // 52 mantissa bits + 3
    if ((product[1] & precisionMask) == precisionMask) {
        immutable second = mul128(w, pow5[1]);
        product[0] += second[1];
        if (second[1] > product[0]) product[1]++;
    }
    if (product[0] == ulong.max && (q < -27 || q > 55)) return false;

    immutable upperBit = cast(int)(product[1] >> 63);
    ulong mantissa = product[1] >> (upperBit + 64 - 52 - 3);
    int power2 = (((152_170 + 65_536) * q) >> 16) + 63 + upperBit - lz + 1023;
    if (power2 <= 0) return false; // subnormal

    // Exact halfway case: round to even
    if (product[0] <= 1 && q >= -4 && q <= 23 && (mantissa & 3) == 1
            && (mantissa << (upperBit + 64 - 52 - 3)) == product[1])
        mantissa &= ~1UL;

    mantissa += mantissa & 1;
    mantissa >>= 1;
    if (mantissa >= (2UL << 52)) {
        mantissa = 1UL << 52;
        power2++;
    }
    mantissa &= ~(1UL << 52);
    if (power2 >= 0x7FF) return false; // overflow

    ulong bits = mantissa | (cast(ulong)power2 << 52);
    result = *cast(double*)&bits;
    return true;
}

/++ Consumes a number from string into `*dest` (number, and the exact integer for integer
    literals that fit in a long; the caller sets the type), mutating s.
    Validates the number and accumulates its decimal mantissa in a single pass, then converts it
    exactly with doubles (Clinger) for up to 15 digits and a decimal exponent within ±22, with
    Eisel-Lemire for up to 19 digits, and with an exact big-decimal conversion for the remaining
    cases (djson.decimal). ++/
private void consumeNumberInto(ref string s, JValue* dest) @trusted {
    size_t i = 0;
    immutable n = s.length;
    bool neg = false;
    if (i < n && s[i] == '-') { neg = true; i++; }
    if (i >= n) throw new JSONPartialException("Unterminated number");

    ulong mantissa = 0;
    int digits = 0;     // significant digits accumulated (leading zeros excluded)
    int exp10 = 0;
    bool truncated = false;

    if (s[i] == '0') {
        i++;
    } else if (s[i] >= '1' && s[i] <= '9') {
        do {
            if (digits < 19) { mantissa = mantissa * 10 + (s[i] - '0'); digits++; }
            else truncated = true;
            i++;
        } while (i < n && isDigitChar(s[i]));
    } else {
        throw new JSONSyntaxException("Invalid number format");
    }

    // Integer literal that fits in a long: kept exact. "-0" stays a double (negative zero)
    if ((i >= n || (s[i] != '.' && s[i] != 'e' && s[i] != 'E')) && !truncated) {
        if (neg ? (mantissa != 0 && mantissa <= (1UL << 63)) : mantissa <= long.max) {
            immutable long value = neg ? -cast(long)mantissa : cast(long)mantissa;
            s = s[i .. $];
            dest.number = cast(double)value;
            dest.integer = value;
            dest.hasInteger = true;
            return;
        }
    }
    dest.hasInteger = false;

    if (i < n && s[i] == '.') {
        i++;
        if (i >= n) throw new JSONPartialException("Unterminated number");
        if (!isDigitChar(s[i])) throw new JSONSyntaxException("Invalid number format: expected digit after .");
        do {
            if (mantissa == 0 && s[i] == '0') exp10--;
            else if (digits < 19) { mantissa = mantissa * 10 + (s[i] - '0'); digits++; exp10--; }
            else truncated = true;
            i++;
        } while (i < n && isDigitChar(s[i]));
    }

    if (i < n && (s[i] == 'e' || s[i] == 'E')) {
        i++;
        bool expNeg = false;
        if (i < n && (s[i] == '+' || s[i] == '-')) { expNeg = s[i] == '-'; i++; }
        if (i >= n) throw new JSONPartialException("Unterminated number");
        if (!isDigitChar(s[i])) throw new JSONSyntaxException("Invalid number format: expected digit after e/E");
        int e = 0;
        do {
            if (e < 100_000) e = e * 10 + (s[i] - '0');
            i++;
        } while (i < n && isDigitChar(s[i]));
        exp10 += expNeg ? -e : e;
    }

    string numStr = s[0 .. i];
    s = s[i .. $];

    if (!truncated) {
        double result;
        bool ok = true;
        if (mantissa == 0) result = 0.0;
        else if (digits <= 15 && exp10 >= 0 && exp10 <= 22) result = cast(double)mantissa * exactPowersOf10[exp10];
        else if (digits <= 15 && exp10 < 0 && exp10 >= -22) result = cast(double)mantissa / exactPowersOf10[-exp10];
        else ok = eiselLemire(mantissa, exp10, result);
        if (ok) { dest.number = neg ? -result : result; return; }
    }

    // Slow path, exact: many digits, subnormals, huge exponents
    dest.number = decimalToDouble(numStr);
}

package string consumeString(ref string s) @trusted {
    return consumeStringImpl!swarSupported(s, true);
}

/++  Helper that reads a string. Mutates s to point past the closing quote.
     If `extract` is true, returns the decoded string: a slice of `s` if it has no escapes,
     a new string otherwise. If `extract` is false, just performs skipping.
     With `swar` the closing quote is searched eight bytes at a time (see `findStringEndSWAR`);
     both variants accept and reject exactly the same inputs. ++/
private string consumeStringImpl(bool swar)(ref string s, bool extract) @trusted {
    size_t i = 0;
    size_t firstEscape = size_t.max;
    immutable n = s.length;

    static if (swar) {
        import core.bitop : bsf;
        const p = s.ptr;
        while (true) {
            ulong m;
            while (i + 8 <= n) {
                immutable w = swarLoad(p + i);
                m = swarEq(w, '"') | swarEq(w, '\\') | ((w - swarOnes * 0x20) & ~w & swarHighs);
                if (m) break;
                i += 8;
            }
            if (m) {
                i += bsf(m) >> 3;
            } else {
                while (i < n && s[i] != '"' && s[i] != '\\' && s[i] >= 0x20) i++;
                if (i >= n) break;
            }
            immutable c = s[i];
            if (c == '"') break;
            if (c != '\\') throw new JSONSyntaxException("Unescaped control character in string");
            if (firstEscape == size_t.max) firstEscape = i;
            i += 2; // skip escape
        }
    } else {
        while (i < n) {
            if (s[i] < 0x20) throw new JSONSyntaxException("Unescaped control character in string");
            if (s[i] == '\\') {
                if (firstEscape == size_t.max) firstEscape = i;
                i += 2; // skip escape
                continue;
            }
            if (s[i] == '"') break;
            i++;
        }
    }
    if (i >= n) throw new JSONPartialException("Unterminated string");

    string rawSlice = s[0..i];
    s = s[i+1..$]; // skip quote

    if (!extract) return null;
    if (firstEscape == size_t.max) return rawSlice; // Zero-allocation slice!
    return decodeEscapes(rawSlice, firstEscape);
}

/++ Decodes the escapes of a string body (quotes excluded); `j` is the index of the first `\\`.
    The result is never longer than the input, so it is written into a single allocation. ++/
private string decodeEscapes(string raw, size_t j) @trusted {
    char[] buf = new char[](raw.length);
    buf[0 .. j] = raw[0 .. j];
    size_t o = j;
    immutable n = raw.length;
    while (j < n) {
        if (raw[j] != '\\') {
            // Copy the run up to the next escape in one go
            size_t k = j + 1;
            while (k < n && raw[k] != '\\') k++;
            buf[o .. o + (k - j)] = raw[j .. k];
            o += k - j;
            j = k;
            continue;
        }
        j++;
        if (j >= n) throw new JSONSyntaxException("Invalid escape sequence");
        char ec = raw[j];
        switch(ec) {
            case '"': buf[o++] = '"'; break;
            case '\\': buf[o++] = '\\'; break;
            case '/': buf[o++] = '/'; break;
            case 'b': buf[o++] = '\b'; break;
            case 'f': buf[o++] = '\f'; break;
            case 'n': buf[o++] = '\n'; break;
            case 'r': buf[o++] = '\r'; break;
            case 't': buf[o++] = '\t'; break;
            case 'u':
                if (j + 4 >= n) throw new JSONSyntaxException("Invalid unicode escape");
                uint val = parseHex4(raw[j+1 .. j+5]);
                j += 4;

                if (val >= 0xD800 && val <= 0xDBFF) {
                    // High surrogate, expect low surrogate
                    if (j + 6 < n && raw[j+1] == '\\' && raw[j+2] == 'u') {
                        uint val2 = parseHex4(raw[j+3 .. j+7]);
                        if (val2 >= 0xDC00 && val2 <= 0xDFFF) {
                            val = 0x10000 + ((val - 0xD800) << 10) + (val2 - 0xDC00);
                            j += 6;
                        } else {
                            throw new JSONSyntaxException("Invalid low surrogate");
                        }
                    } else {
                        throw new JSONSyntaxException("Expected low surrogate after high surrogate");
                    }
                } else if (val >= 0xDC00 && val <= 0xDFFF) {
                    throw new JSONSyntaxException("Unexpected low surrogate");
                }

                // UTF-8: at most 3 bytes for the 6 of \uXXXX, 4 for the 12 of a surrogate pair
                if (val < 0x80) {
                    buf[o++] = cast(char)val;
                } else if (val < 0x800) {
                    buf[o++] = cast(char)(0xC0 | (val >> 6));
                    buf[o++] = cast(char)(0x80 | (val & 0x3F));
                } else if (val < 0x10000) {
                    buf[o++] = cast(char)(0xE0 | (val >> 12));
                    buf[o++] = cast(char)(0x80 | ((val >> 6) & 0x3F));
                    buf[o++] = cast(char)(0x80 | (val & 0x3F));
                } else {
                    buf[o++] = cast(char)(0xF0 | (val >> 18));
                    buf[o++] = cast(char)(0x80 | ((val >> 12) & 0x3F));
                    buf[o++] = cast(char)(0x80 | ((val >> 6) & 0x3F));
                    buf[o++] = cast(char)(0x80 | (val & 0x3F));
                }
                break;
            default: throw new JSONSyntaxException("Invalid escape character: " ~ ec);
        }
        j++;
    }
    return cast(string)buf[0 .. o];
}

/++ Decodes exactly 4 hex digits of a \u escape. ++/
private uint parseHex4(string hex) @safe pure {
    uint val = 0;
    foreach (h; hex) {
        uint d;
        if (h >= '0' && h <= '9') d = h - '0';
        else if (h >= 'a' && h <= 'f') d = h - 'a' + 10;
        else if (h >= 'A' && h <= 'F') d = h - 'A' + 10;
        else throw new JSONSyntaxException("Invalid unicode escape: \\u" ~ hex);
        val = (val << 4) | d;
    }
    return val;
}

/++  Fully parse JSON string eagerly (no lazy evaluation).
     Returns a completely parsed JValue in a single pass — faster than parseJSON + parseAll(). ++/
JValue parseJSONComplete(string data) @trusted {
    string s = data;
    s = stripJSONWhitespace(s);
    if (s.length == 0) throw new JSONException("Empty JSON input");
    JValue result = parseDocumentFull(s, s.length);
    if (stripJSONWhitespace(s).length > 0) throw new JSONSyntaxException("Unexpected data after end of JSON");
    return result;
}

/++ Same as `parseJSONComplete(string)`, for mutable or const input: the data is copied first,
    because the parsed tree keeps slices of it. ++/
JValue parseJSONComplete(const(char)[] data) @trusted {
    return parseJSONComplete(data.idup);
}

/++ Maximum nesting depth accepted by the eager parser (guards against stack overflow). ++/
enum maxNestingDepth = 1000;

/++ Parses a whole value eagerly, within an arena (see `ArenaScope`). `sizeHint` is the length
    of its text if known, 0 otherwise. ++/
package JValue parseDocumentFull(ref string s, size_t sizeHint = 0) @trusted {
    auto arena = ArenaScope(sizeHint);
    return parseValueFull(s);
}

package JValue parseValueFull(ref string s, uint depth = 0) @trusted {
    s = stripJSONWhitespace(s);
    if (s.length == 0) throw new JSONPartialException("Unexpected end of JSON");

    char c = s[0];
    if (c == '{' || c == '[') {
        if (depth >= maxNestingDepth) throw new JSONSyntaxException("Nesting too deep");
        return c == '{' ? parseObjectFull(s, depth + 1) : parseArrayFull(s, depth + 1);
    }
    JValue v;
    parseScalarInto(s, &v);
    return v;
}

/++ Parses the non-container value at the start of `s` (already stripped and non-empty) straight
    into `*dest`, which must be zero-initialized. Writing in place instead of returning a JValue
    avoids a store-forwarding stall when the caller copies the result into its scratch slot. ++/
pragma(inline, true)
private void parseScalarInto(ref string s, JValue* dest) @trusted {
    char c = s[0];
    if (c == '"') {
        s = s[1..$];
        dest.str = consumeString(s);
        dest.type = JType.String;
    } else if (isDigitChar(c) || c == '-') {
        consumeNumberInto(s, dest);
        dest.type = JType.Number;
    } else if (c == 't') {
        if (s.length < 4 || s[0..4] != "true") throw new JSONSyntaxException("Invalid boolean");
        s = s[4..$];
        dest.boolean = true;
        dest.type = JType.Bool;
    } else if (c == 'f') {
        if (s.length < 5 || s[0..5] != "false") throw new JSONSyntaxException("Invalid boolean");
        s = s[5..$];
        dest.boolean = false;
        dest.type = JType.Bool;
    } else if (c == 'n') {
        if (s.length < 4 || s[0..4] != "null") throw new JSONSyntaxException("Invalid null");
        s = s[4..$];
        dest.type = JType.Null;
    } else {
        throw new JSONSyntaxException("Invalid JSON token: " ~ c);
    }
}

/++ Per-thread scratch stacks used by the eager parser to collect the children of the containers
    being parsed, so that each container gets a single exact-size allocation instead of growing
    its array one append at a time. Nested containers use the slice above their parent's. ++/
private JValue[] valueScratch;
private size_t valueTop;  /// ditto
private JObject.Pair[] pairScratch; /// ditto
private size_t pairTop;   /// ditto

/++ Claims the next (zeroed) scratch slot and returns a pointer to it. The pointer is only valid
    until the next claim, which may move the stack. ++/
pragma(inline, true)
private T* claimScratch(T)(ref T[] stack, ref size_t top) @trusted {
    if (top == stack.length) {
        auto grown = new T[](stack.length ? stack.length * 2 : 256);
        grown[0 .. top] = stack[0 .. top];
        stack = grown;
    }
    return &stack[top++];
}

pragma(inline, true)
private void pushScratch(T)(ref T[] stack, ref size_t top, T item) @trusted {
    *claimScratch(stack, top) = item;
}

/++ Releases the scratch entries above `base`, clearing them so they don't keep GC memory alive. ++/
pragma(inline, true)
private void popScratch(T)(T[] stack, ref size_t top, size_t base) @trusted {
    stack[base .. top] = T.init;
    top = base;
}

/++ Bump allocator for the children arrays of eagerly parsed containers: small arrays are carved
    out of shared GC chunks, avoiding one GC allocation (and lock) per container.
    The chunks are plain GC memory, so they live as long as any array sliced from them.
    The arena belongs to a single document: `ArenaScope` starts it and drops the current chunk
    when the parse ends. A chunk kept across documents would be shared by two trees, and since
    each tree's root array sits in its last chunk, every discarded document would keep the
    previous one alive. Outside an `ArenaScope` the arrays are allocated one by one. ++/
private void[] arenaChunk;
private size_t arenaUsed;     /// ditto
private size_t arenaNextSize; /// ditto: size of the next chunk, 0 if no arena is active
private enum arenaChunkSize = 64 * 1024;
private enum arenaMinChunkSize = 1024;
private enum arenaMaxItemSize = 2 * 1024;

/++ Activates the arena for one parse operation, dropping its last chunk on destruction.
    Scopes nest: an inner one shares the arena of the outer one. Chunks start small (or sized
    on `sizeHint`, the length of the text when known) and double up to 64 KB, so that small
    documents don't allocate a whole chunk. ++/
package struct ArenaScope {
    private bool owner;

    @disable this(this);

    this(size_t sizeHint) @trusted nothrow @nogc {
        if (arenaNextSize != 0) return; // nested: the outer scope owns the arena
        owner = true;
        arenaChunk = null;
        arenaUsed = 0;
        immutable hint = sizeHint * 4; // the tree takes a few times the size of its text
        arenaNextSize = hint < arenaMinChunkSize ? arenaMinChunkSize : hint > arenaChunkSize ? arenaChunkSize : hint;
    }

    ~this() @trusted nothrow @nogc {
        if (!owner) return;
        arenaChunk = null;
        arenaUsed = 0;
        arenaNextSize = 0;
    }
}

private T[] arenaCopy(T)(T[] items) @trusted {
    import core.memory : GC;
    import core.stdc.string : memcpy;

    if (items.length == 0) return null;
    immutable bytes = items.length * T.sizeof;
    if (bytes > arenaMaxItemSize || arenaNextSize == 0) return items.dup;

    immutable offset = (arenaUsed + 15) & ~cast(size_t)15;
    if (offset + bytes > arenaChunk.length) {
        immutable size = bytes > arenaNextSize ? bytes : arenaNextSize;
        arenaChunk = GC.calloc(size)[0 .. size];
        arenaUsed = 0;
        if (arenaNextSize < arenaChunkSize) arenaNextSize *= 2;
        return arenaCopy(items);
    }
    arenaUsed = offset + bytes;
    auto dest = arenaChunk.ptr + offset;
    memcpy(dest, items.ptr, bytes);
    return (cast(T*)dest)[0 .. items.length];
}

private JValue parseObjectFull(ref string s, uint depth) @trusted {
    s = s[1..$]; // skip '{'
    JValue v;
    v.type = JType.Object;
    v.obj.isFullyParsed = true;

    s = stripJSONWhitespace(s);
    if (s.length == 0) throw new JSONPartialException("Unterminated object");
    if (s[0] == '}') {
        s = s[1..$];
        return v;
    }

    immutable base = pairTop;
    scope(failure) popScratch(pairScratch, pairTop, base);

    while (true) {
        s = stripJSONWhitespace(s);
        if (s.length == 0 || s[0] != '"')
            throw new JSONSyntaxException("Expected string as key");
        s = s[1..$]; // skip opening quote
        string key = consumeString(s);

        s = stripJSONWhitespace(s);
        if (s.length == 0 || s[0] != ':')
            throw new JSONSyntaxException("Expected ':' after key");
        s = s[1..$]; // skip ':'

        s = stripJSONWhitespace(s);
        if (s.length == 0) throw new JSONPartialException("Unexpected end of JSON");
        if (s[0] == '{' || s[0] == '[') {
            pushScratch(pairScratch, pairTop, JObject.Pair(key, parseValueFull(s, depth)));
        } else {
            // The slot is claimed before parsing so that a failure clears it too
            auto slot = claimScratch(pairScratch, pairTop);
            slot.key = key;
            parseScalarInto(s, &slot.value);
        }

        s = stripJSONWhitespace(s);
        if (s.length == 0) throw new JSONPartialException("Unterminated object");
        if (s[0] == '}') {
            s = s[1..$];
            break;
        }
        if (s[0] != ',') throw new JSONSyntaxException("Expected ',' between object entries");
        s = s[1..$]; // skip ','
    }
    v.obj.pairs = arenaCopy(pairScratch[base .. pairTop]);
    popScratch(pairScratch, pairTop, base);
    return v;
}

private JValue parseArrayFull(ref string s, uint depth) @trusted {
    s = s[1..$]; // skip '['
    JValue v;
    v.type = JType.Array;
    v.arr.isFullyParsed = true;

    s = stripJSONWhitespace(s);
    if (s.length == 0) throw new JSONPartialException("Unterminated array");
    if (s[0] == ']') {
        s = s[1..$];
        return v;
    }

    immutable base = valueTop;
    scope(failure) popScratch(valueScratch, valueTop, base);

    while (true) {
        s = stripJSONWhitespace(s);
        if (s.length == 0) throw new JSONPartialException("Unexpected end of JSON");
        if (s[0] == '{' || s[0] == '[') pushScratch(valueScratch, valueTop, parseValueFull(s, depth));
        else parseScalarInto(s, claimScratch(valueScratch, valueTop));

        s = stripJSONWhitespace(s);
        if (s.length == 0) throw new JSONPartialException("Unterminated array");
        if (s[0] == ']') {
            s = s[1..$];
            break;
        }
        if (s[0] != ',') throw new JSONSyntaxException("Expected ',' between array entries");
        s = s[1..$]; // skip ','
    }
    v.arr.elements = arenaCopy(valueScratch[base .. valueTop]);
    popScratch(valueScratch, valueTop, base);
    return v;
}

// The SWAR and byte-by-byte string scanners agree on every input, and decoding is exact
unittest {
    import std.random : Random, uniform;

    // Result of reading a string body: the decoded value and what follows, or the exception class
    static string outcome(bool swar)(string body) {
        string s = body;
        try {
            auto v = consumeStringImpl!swar(s, true);
            return "ok:" ~ v ~ "|" ~ s;
        } catch (JSONPartialException e) {
            return "partial";
        } catch (JSONSyntaxException e) {
            return "syntax";
        }
    }

    static immutable string[] pieces = ["a", "b", "xyz", "é", "€", "😀", `"`, `\`, `\"`, `\\`, `\/`, `\n`,
        `\t`, `\b`, `\f`, `\r`, `A`, `é`, `€`, `😀`, `\uD83D`, `\uDE00`, `\u12`,
        `\x`, "\x01", "\x1f", " ", "0123456789abcdef"];
    auto rng = Random(42);
    foreach (_; 0 .. 20_000) {
        string body;
        foreach (k; 0 .. uniform(0, 12, rng)) body ~= pieces[uniform(0, pieces.length, rng)];
        if (uniform(0, 4, rng) != 0) body ~= `"` ~ "tail";
        assert(outcome!true(body) == outcome!false(body), body);
    }

    static string decode(string body) { string s = body ~ `"`; return consumeStringImpl!swarSupported(s, true); }
    assert(decode(`plain text longer than eight bytes`) == "plain text longer than eight bytes");
    assert(decode(`0123456789\n0123456789`) == "0123456789\n0123456789");
    assert(decode(`\"\\\/\b\f\n\r\t`) == "\"\\/\b\f\n\r\t");
    assert(decode(`AAé€😀Z`) == "AAé€😀Z");
    assert(decode(`long prefix before the escape ... é and a long suffix after it`)
        == "long prefix before the escape ... é and a long suffix after it");
    foreach (bad; [`\uD83D`, `\uD83Dx`, `\uDE00`, `\uD83DA`, `\q`, `\u12G4`, `\u12`])
        assertThrown!JSONSyntaxException(decode(bad), bad);
    string unterminated = "0123456789abcdef";
    assertThrown!JSONPartialException(consumeString(unterminated));
    string control = "0123456789\x01abcdef\"";
    assertThrown!JSONSyntaxException(consumeString(control));
}
