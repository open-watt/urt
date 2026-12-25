// P-256 (secp256r1), as SPAKE2+, ECDSA and ECDH need it.
// Secrets steer no branch or address, so time does not reveal them where the processor multiplies in constant time.
// ARM7, ARM9 and Cortex-M3 do not.
module urt.crypto.p256;

nothrow @nogc:


// Little-endian words.
alias U256 = uint[8];

// SEC1 uncompressed.
alias P256Point = ubyte[65];

immutable P256Point p256_generator = [
    0x04, 0x6b, 0x17, 0xd1, 0xf2, 0xe1, 0x2c, 0x42, 0x47, 0xf8, 0xbc, 0xe6, 0xe5, 0x63, 0xa4, 0x40,
    0xf2, 0x77, 0x03, 0x7d, 0x81, 0x2d, 0xeb, 0x33, 0xa0, 0xf4, 0xa1, 0x39, 0x45, 0xd8, 0x98, 0xc2,
    0x96, 0x4f, 0xe3, 0x42, 0xe2, 0xfe, 0x1a, 0x7f, 0x9b, 0x8e, 0xe7, 0xeb, 0x4a, 0x7c, 0x0f, 0x9e,
    0x16, 0x2b, 0xce, 0x33, 0x57, 0x6b, 0x31, 0x5e, 0xce, 0xcb, 0xb6, 0x40, 0x68, 0x37, 0xbf, 0x51,
    0xf5,
];

// False when the key is zero modulo the group order.
bool p256_public_key(ref const ubyte[32] private_key, ref P256Point public_key)
{
    U256 k = void;
    from_bytes(k, private_key);
    U256 none;
    return p256_mul_add(public_key, k, p256_generator, none, p256_generator);
}

// The shared secret is the X coordinate. False when the peer's key is not a point on the curve.
bool p256_ecdh(ref const ubyte[32] private_key, ref const P256Point peer, ref ubyte[32] secret)
{
    U256 k = void;
    from_bytes(k, private_key);
    U256 none;
    P256Point shared_point = void;
    if (!p256_mul_add(shared_point, k, peer, none, p256_generator))
        return false;
    secret = shared_point[1 .. 33];
    return true;
}


package:

struct Modulus
{
    U256 m;
    U256 r2;    // 2^512 mod m
    uint k;     // -1/m mod 2^32
}

immutable Modulus p256_order = {
    [0xFC632551, 0xF3B9CAC2, 0xA7179E84, 0xBCE6FAAD, 0xFFFFFFFF, 0xFFFFFFFF, 0x00000000, 0xFFFFFFFF],
    [0xBE79EEA2, 0x83244C95, 0x49BD6FA6, 0x4699799C, 0x2B6BEC59, 0x2845B239, 0xF3D95620, 0x66E12D94],
    0xEE00BC4F,
};

// result = a*p + b*q. False when p or q is not on the curve, or the sum is the point at infinity.
bool p256_mul_add(ref P256Point result, ref const U256 a, ref const P256Point p, ref const U256 b, ref const P256Point q)
{
    U256[Reg.max + 1] r = void;
    U256[3][4] table = void;
    r[Reg.b] = curve_b;

    table[0] = [zero, one, zero];
    foreach (i; 1 .. 3)
    {
        const sec1 = i == 1 ? &p : &q;
        foreach (j; 0 .. 2)
        {
            from_bytes(r[j], (*sec1)[1 + 32*j .. 33 + 32*j]);
            U256 t = void;
            if (!mod_sub(t, r[j], field.m, 0, field))
                return false;
            mont_mul(r[j], r[j], field.r2, field);
        }
        mont_mul(r[Reg.z1], one, field.r2, field);
        run(r, on_curve);
        if ((*sec1)[0] != 4 || !is_zero(r[Reg.t0]))
            return false;
        table[i] = r[Reg.x1 .. Reg.z1 + 1];
    }
    r[Reg.x2 .. Reg.z2 + 1] = table[1];
    run(r, add);
    table[3] = r[Reg.x3 .. Reg.z3 + 1];

    r[Reg.x3 .. Reg.z3 + 1] = table[0];
    foreach_reverse (i; 0 .. 512)
    {
        r[Reg.x1 .. Reg.z1 + 1] = r[Reg.x3 .. Reg.z3 + 1];
        r[Reg.x2 .. Reg.z2 + 1] = r[Reg.x3 .. Reg.z3 + 1];
        if (!(i & 1))
        {
            const uint which = (a[i / 64] >> (i / 2 & 31) & 1) | (b[i / 64] >> (i / 2 & 31) & 1) << 1;
            foreach (w; 0 .. 24)
            {
                uint v = 0;
                foreach (uint e; 0 .. 4)
                    v |= table[e][w / 8][w & 7] & (((e ^ which) - 1) >> 31) * uint.max;
                r[Reg.x2 + w / 8][w & 7] = v;
            }
        }
        run(r, add);
    }

    if (is_zero(r[Reg.z3]))
        return false;
    invert(r[Reg.t0], r[Reg.z3], field);
    result[0] = 4;
    foreach (j; 0 .. 2)
    {
        mont_mul(r[Reg.x3 + j], r[Reg.x3 + j], r[Reg.t0], field);
        mont_mul(r[Reg.x3 + j], r[Reg.x3 + j], one, field);
        to_bytes(r[Reg.x3 + j], result[1 + 32*j .. 33 + 32*j]);
    }
    return true;
}

// Reduces a big-endian number of 32 to 64 bytes modulo the group order.
void p256_scalar(ref U256 r, const(ubyte)[] be) pure
{
    from_bytes(r, be[$ - 32 .. $]);
    mod_sub(r, r, p256_order.m, 0, p256_order);
    if (be.length > 32)
    {
        U256 high = void;
        from_bytes(high, be[0 .. $ - 32]);
        mont_mul(high, high, p256_order.r2, p256_order);
        mod_add(r, r, high, p256_order);
    }
}

bool is_zero(ref const U256 a) pure
{
    uint any = 0;
    foreach (w; a)
        any |= w;
    return any == 0;
}

void from_bytes(ref U256 r, const(ubyte)[] be) pure
{
    r[] = 0;
    foreach (i; 0 .. be.length)
        r[i / 4] |= uint(be[$ - 1 - i]) << (i & 3) * 8;
}

void to_bytes(ref const U256 a, ubyte[] be) pure
{
    foreach (i; 0 .. 32)
        be[31 - i] = cast(ubyte)(a[i / 4] >> (i & 3) * 8);
}

void mod_add(ref U256 r, ref const U256 a, ref const U256 b, ref const Modulus m) pure
{
    ulong carry = 0;
    foreach (i; 0 .. 8)
    {
        carry += ulong(a[i]) + b[i];
        r[i] = cast(uint)carry;
        carry >>= 32;
    }
    mod_sub(r, r, m.m, cast(uint)carry, m);
}

// r = a - b, plus m when that goes below zero. `carry` is bit 256 of a. Returns whether the low 256 bits borrowed.
uint mod_sub(ref U256 r, ref const U256 a, ref const U256 b, uint carry, ref const Modulus m) pure
{
    uint borrow = 0;
    foreach (i; 0 .. 8)
    {
        const ulong d = ulong(a[i]) - b[i] - borrow;
        r[i] = cast(uint)d;
        borrow = cast(uint)(d >> 32) & 1;
    }
    const uint mask = carry - borrow;
    ulong sum = 0;
    foreach (i; 0 .. 8)
    {
        sum += ulong(r[i]) + (m.m[i] & mask);
        r[i] = cast(uint)sum;
        sum >>= 32;
    }
    return borrow;
}

// r = a*b / 2^256 mod m, for any a below 2^256 and b below m.
void mont_mul(ref U256 r, ref const U256 a, ref const U256 b, ref const Modulus m) pure
{
    uint[10] t = 0;
    foreach (i; 0 .. 8)
    {
        const uint q = (t[1] + a[0] * b[i]) * m.k;
        ulong c = 0, d = 0;
        foreach (j; 0 .. 8)
        {
            c += ulong(a[j]) * b[i] + t[j + 1];
            d += ulong(q) * m.m[j] + cast(uint)c;
            t[j] = cast(uint)d;
            c >>= 32;
            d >>= 32;
        }
        c += d + t[9];
        t[8] = cast(uint)c;
        t[9] = cast(uint)(c >> 32);
    }
    mod_sub(r, t[1 .. 9], m.m, t[9], m);
}

// Takes a*2^256 and gives 1/a * 2^256, by raising to the power m - 2.
void invert(ref U256 r, ref const U256 a, ref const Modulus m) pure
{
    U256 e = m.m;
    e[0] -= 2;
    r = a;
    foreach_reverse (i; 0 .. 255)
    {
        mont_mul(r, r, r, m);
        if (e[i / 32] >> (i & 31) & 1)
            mont_mul(r, r, a, m);
    }
}


private:

immutable U256 zero;
immutable U256 one = [1, 0, 0, 0, 0, 0, 0, 0];

immutable Modulus field = {
    [0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0x00000000, 0x00000000, 0x00000000, 0x00000001, 0xFFFFFFFF],
    [0x00000003, 0x00000000, 0xFFFFFFFF, 0xFFFFFFFB, 0xFFFFFFFE, 0xFFFFFFFF, 0xFFFFFFFD, 0x00000004],
    1,
};

// b * 2^256 mod p
immutable U256 curve_b = [0x29C4BDDF, 0xD89CDF62, 0x78843090, 0xACF005CD, 0xF7212ED6, 0xE5A220AB, 0x04874834, 0xDC30061D];

enum Reg : ubyte
{
    x1, y1, z1,
    x2, y2, z2,
    x3, y3, z3,
    t0, t1, t2, t3, t4,
    b,
}

ushort op(Reg r, Reg a, char what, Reg b) pure
    => cast(ushort)(r | a << 4 | b << 8 | (what == '*' ? 0 : what == '+' ? 1 : 2) << 12);

void run(ref U256[Reg.max + 1] r, const(ushort)[] program) pure
{
    foreach (o; program)
    {
        U256* d = &r[o & 15];
        const U256* a = &r[o >> 4 & 15], b = &r[o >> 8 & 15];
        if (o >> 12 == 0)
            mont_mul(*d, *a, *b, field);
        else if (o >> 12 == 1)
            mod_add(*d, *a, *b, field);
        else
            mod_sub(*d, *a, *b, 0, field);
    }
}

// t0 = x^3 - 3x + b - y^2, for z = 1
immutable ushort[8] on_curve = () { with (Reg) return [
    op(t0, x1, '*', x1), op(t0, t0, '-', z1), op(t0, t0, '-', z1), op(t0, t0, '-', z1),
    op(t0, t0, '*', x1), op(t0, t0, '+', b), op(t1, y1, '*', y1), op(t0, t0, '-', t1),
]; }();

// Renes, Costello and Batina, "Complete addition formulas for prime order elliptic curves", algorithm 4.
// It has no special cases, so it also doubles and takes the point at infinity (0, 1, 0).
immutable ushort[43] add = () { with (Reg) return [
    op(t0, x1, '*', x2), op(t1, y1, '*', y2), op(t2, z1, '*', z2), op(t3, x1, '+', y1),
    op(t4, x2, '+', y2), op(t3, t3, '*', t4), op(t4, t0, '+', t1), op(t3, t3, '-', t4),
    op(t4, y1, '+', z1), op(x3, y2, '+', z2), op(t4, t4, '*', x3), op(x3, t1, '+', t2),
    op(t4, t4, '-', x3), op(x3, x1, '+', z1), op(y3, x2, '+', z2), op(x3, x3, '*', y3),
    op(y3, t0, '+', t2), op(y3, x3, '-', y3), op(z3, b, '*', t2), op(x3, y3, '-', z3),
    op(z3, x3, '+', x3), op(x3, x3, '+', z3), op(z3, t1, '-', x3), op(x3, t1, '+', x3),
    op(y3, b, '*', y3), op(t1, t2, '+', t2), op(t2, t1, '+', t2), op(y3, y3, '-', t2),
    op(y3, y3, '-', t0), op(t1, y3, '+', y3), op(y3, t1, '+', y3), op(t1, t0, '+', t0),
    op(t0, t1, '+', t0), op(t0, t0, '-', t2), op(t1, t4, '*', y3), op(t2, t0, '*', y3),
    op(y3, x3, '*', z3), op(y3, y3, '+', t2), op(x3, t3, '*', x3), op(x3, x3, '-', t1),
    op(z3, z3, '*', t4), op(t1, t3, '*', t0), op(z3, z3, '+', t1),
]; }();


unittest
{
    import urt.encoding : HexDecode;

    // RFC 5903 section 8.1
    immutable i_priv = HexDecode!"c88f01f510d9ac3f70a292daa2316de544e9aab8afe84049c62a9c57862d1433";
    immutable i_pub = HexDecode!"04dad0b65394221cf9b051e1feca5787d098dfe637fc90b9ef945d0c37725811805271a0461cdb8252d61f1c456fa3e59ab1f45b33accf5f58389e0577b8990bb3";
    P256Point r_pub = HexDecode!"04d12dfb5289c8d4f81208b70270398c342296970a0bccb74c736fc7554494bf6356fbf3ca366cc23e8157854c13c58d6aac23f046ada30f8353e74f33039872ab";
    immutable z = HexDecode!"d6840f6b42f6edafd13116e0e12565202fef8e9ece7dce03812464d04b9442de";
    P256Point pub;
    assert(p256_public_key(i_priv, pub) && pub == i_pub);
    ubyte[32] secret;
    assert(p256_ecdh(i_priv, r_pub, secret) && secret == z);

    r_pub[64] ^= 1;
    assert(!p256_ecdh(i_priv, r_pub, secret));
    r_pub[64] ^= 1;
    r_pub[0] = 2;
    assert(!p256_ecdh(i_priv, r_pub, secret));

    // a coordinate that is only valid once reduced
    r_pub[] = 0xff;
    r_pub[0] = 4;
    assert(!p256_ecdh(i_priv, r_pub, secret));

    // computed with an independent implementation
    U256 a = void, b = void;
    immutable a_bytes = HexDecode!"ca978112ca1bbdcafac231b39a23dc4da786eff8147c4e72b9807785afee48bb";
    immutable b_bytes = HexDecode!"3e23e8160039594a33894f6564e1b1348bbd7a0088d42c4acb73eeaed59c009d";
    from_bytes(a, a_bytes);
    from_bytes(b, b_bytes);
    immutable P256Point q = HexDecode!"040b334411b7778d1912abf57832773782bc47598dfeda3e06917b0ff4b739d9767e78bba67b7ae136ce265a228c81a65fe40b35b7a33a791eb4e5e4c96e22051e";
    assert(p256_mul_add(pub, a, p256_generator, b, q) && pub == HexDecode!"04975092cb42d544ef0697d9c92b97dfb6382bf0dc4b99a679f9148fd2338d6e0d5eed361a27abfd3532ce13a70400368b8ab183e3f4c2e2f203f30608358ed9cc");

    // both scalars multiply the same point: (n - 1)G + 2G = G, and (n - 1)G + G is the point at infinity
    a = p256_order.m;
    a[0] -= 1;
    b = one;
    assert(!p256_mul_add(pub, a, p256_generator, b, p256_generator));
    b[0] = 2;
    assert(p256_mul_add(pub, a, p256_generator, b, p256_generator) && pub == p256_generator);

    // 320-bit and unreduced 256-bit scalars
    ubyte[40] wide = 0xff;
    ubyte[32] be;
    p256_scalar(a, wide);
    to_bytes(a, be);
    assert(be == HexDecode!"fffffffe00000001431905529c0166cd22159165b6faae70f756a571fc632550");
    p256_scalar(a, wide[0 .. 32]);
    to_bytes(a, be);
    assert(be == HexDecode!"00000000ffffffff00000000000000004319055258e8617b0c46353d039cdaae");
}
