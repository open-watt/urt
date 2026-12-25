// ECDSA with P-256 and SHA-256. A signature is r || s.
module urt.crypto.ecdsa;

import urt.crypto.p256;
import urt.digest.hmac;
import urt.digest.sha;

nothrow @nogc:


bool ecdsa_p256_verify(ref const P256Point public_key, ref const ubyte[32] hash, ref const ubyte[64] signature)
{
    U256 r = void, s = void, e = void, t = void;
    from_bytes(r, signature[0 .. 32]);
    from_bytes(s, signature[32 .. 64]);
    if (is_zero(r) || is_zero(s) || !mod_sub(t, r, p256_order.m, 0, p256_order) || !mod_sub(t, s, p256_order.m, 0, p256_order))
        return false;
    from_bytes(e, hash);

    mont_mul(s, s, p256_order.r2, p256_order);
    invert(t, s, p256_order);
    mont_mul(e, e, t, p256_order);
    mont_mul(s, r, t, p256_order);
    P256Point p = void;
    if (!p256_mul_add(p, e, p256_generator, s, public_key))
        return false;
    p256_scalar(t, p[1 .. 33]);
    return t == r;
}

// RFC 6979 section 3.2, with the key and digest reduced to P-256 scalars.
bool ecdsa_p256_sign(ref const ubyte[32] private_key, ref const ubyte[32] hash, ref ubyte[64] signature)
{
    U256 secret = void, e = void;
    p256_scalar(secret, private_key);
    if (is_zero(secret))
        return false;
    p256_scalar(e, hash);

    ubyte[32] k;
    ubyte[97] seed = void;
    ubyte[] v = seed[0 .. 32];
    v[] = 1;
    to_bytes(secret, seed[33 .. 65]);
    to_bytes(e, seed[65 .. 97]);
    foreach (ubyte i; 0 .. 2)
    {
        seed[32] = i;
        k = hmac!SHA256Context(k, seed);
        v[] = hmac!SHA256Context(k, v);
    }

    mont_mul(secret, secret, p256_order.r2, p256_order);
    while (true)
    {
        v[] = hmac!SHA256Context(k, v);
        U256 nonce = void, t = void;
        from_bytes(nonce, v);
        if (!is_zero(nonce) && mod_sub(t, nonce, p256_order.m, 0, p256_order))
        {
            P256Point p = void;
            if (!p256_public_key(v[0 .. 32], p))
                return false;
            U256 r = void, s = void;
            p256_scalar(r, p[1 .. 33]);
            mont_mul(s, r, secret, p256_order);
            mod_add(s, s, e, p256_order);
            if (!is_zero(r) && !is_zero(s))
            {
                mont_mul(nonce, nonce, p256_order.r2, p256_order);
                invert(t, nonce, p256_order);
                mont_mul(s, s, t, p256_order);
                to_bytes(r, signature[0 .. 32]);
                to_bytes(s, signature[32 .. 64]);
                return true;
            }
        }
        seed[32] = 0;
        k = hmac!SHA256Context(k, seed[0 .. 33]);
        v[] = hmac!SHA256Context(k, v);
    }
}


unittest
{
    import urt.encoding : HexDecode;

    // RFC 6979 A.2.5, message "sample"
    immutable key = HexDecode!"c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721";
    immutable ubyte[64] expected = HexDecode!"efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8";
    ubyte[64] signature = expected;
    SHA256Context ctx;
    sha_init(ctx);
    sha_update(ctx, "sample");
    ubyte[32] hash = sha_finalise(ctx);
    P256Point pub = void;
    assert(p256_public_key(key, pub));
    assert(ecdsa_p256_verify(pub, hash, signature));
    signature[10] ^= 1;
    assert(!ecdsa_p256_verify(pub, hash, signature));

    assert(ecdsa_p256_sign(key, hash, signature) && ecdsa_p256_verify(pub, hash, signature));
    assert(signature == expected);
    hash[0] ^= 1;
    assert(!ecdsa_p256_verify(pub, hash, signature));
    hash[] = 0xff;
    assert(ecdsa_p256_sign(key, hash, signature) && ecdsa_p256_verify(pub, hash, signature));

    signature[32 .. 64] = 0;
    assert(!ecdsa_p256_verify(pub, hash, signature));
    signature[] = 0xff;
    assert(!ecdsa_p256_verify(pub, hash, signature));
    immutable ubyte[32] none;
    assert(!ecdsa_p256_sign(none, hash, signature));
}
