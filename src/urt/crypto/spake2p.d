// SPAKE2+ as Matter uses it: P-256, SHA-256, empty identities, and the key schedule of the drafts before RFC 9383.
module urt.crypto.spake2p;

import urt.crypto.hkdf;
import urt.crypto.p256;
import urt.crypto.random;
import urt.digest.hmac;
import urt.digest.sha;

nothrow @nogc:


struct Spake2pVerifier
{
    U256 w0;
    P256Point l;
}

// `password_hash` is w0s || w1s from the password hash function.
void spake2p_verifier(ref const ubyte[80] password_hash, ref Spake2pVerifier verifier)
{
    U256 w1 = void, none;
    p256_scalar(verifier.w0, password_hash[0 .. 40]);
    p256_scalar(w1, password_hash[40 .. 80]);
    p256_mul_add(verifier.l, w1, p256_generator, none, p256_generator);
}

struct Spake2p
{
nothrow @nogc:
    // Both fail only without random numbers.
    bool begin_prover(ref const ubyte[80] password_hash, const(ubyte)[] context)
    {
        _prover = true;
        p256_scalar(_w0, password_hash[0 .. 40]);
        p256_scalar(_w1, password_hash[40 .. 80]);
        return begin(context);
    }

    bool begin_verifier(ref const Spake2pVerifier verifier, const(ubyte)[] context)
    {
        _prover = false;
        _w0 = verifier.w0;
        _l = verifier.l;
        return begin(context);
    }

    ref const(P256Point) share() const pure
        => _share;

    // Takes the peer's share and derives the keys. False when no honest peer sent it.
    bool finish(ref const P256Point peer)
    {
        _finished = false;
        P256Point z = void, v = void;
        const mask = _prover ? &mask_n : &mask_m;
        if (!unmask(z, _scalar, peer, *mask))
            return false;
        U256 none;
        if (!(_prover ? unmask(v, _w1, peer, *mask) : p256_mul_add(v, _scalar, _l, none, p256_generator)))
            return false;

        ubyte[32] w0 = void;
        to_bytes(_w0, w0);
        absorb(null);
        absorb(null);
        absorb(mask_m);
        absorb(mask_n);
        absorb(_prover ? _share : peer);
        absorb(_prover ? peer : _share);
        absorb(z);
        absorb(v);
        absorb(w0);
        const ubyte[32] k = sha_finalise(_transcript);
        key = k[16 .. 32];

        ubyte[32] kc = void;
        hkdf_sha256(null, k[0 .. 16], "ConfirmationKeys", kc);
        const size_t own = _prover ? 0 : 16;
        _confirm = hmac!SHA256Context(kc[own .. own + 16], peer);
        _expected = hmac!SHA256Context(kc[16 - own .. 32 - own], _share);
        _finished = true;
        return true;
    }

    // This and `key` are valid after finish(), and verify() refuses everything before it.
    ref const(ubyte[32]) confirm() const pure
        => _confirm;

    bool verify(ref const ubyte[32] peer_confirm) const pure
    {
        uint differ = !_finished;
        foreach (i; 0 .. 32)
            differ |= peer_confirm[i] ^ _expected[i];
        return differ == 0;
    }

    ubyte[16] key;

private:
    bool _prover;
    bool _finished;
    U256 _w0;
    U256 _scalar;
    union
    {
        U256 _w1;       // prover
        P256Point _l;   // verifier
    }
    P256Point _share;
    ubyte[32] _confirm;
    ubyte[32] _expected;
    SHA256Context _transcript;

    bool begin(const(ubyte)[] context)
    {
        _finished = false;
        sha_init(_transcript);
        absorb(context);

        ubyte[40] random = void;
        if (!crypto_random_bytes(random))
            return false;
        p256_scalar(_scalar, random);
        return p256_mul_add(_share, _scalar, p256_generator, _w0, _prover ? mask_m : mask_n);
    }

    void absorb(const(ubyte)[] data)
    {
        ubyte[8] length = 0;
        length[0] = cast(ubyte)data.length;
        assert(data.length < 256);
        sha_update(_transcript, length);
        sha_update(_transcript, data);
    }

    // result = k * (peer - w0*mask)
    bool unmask(ref P256Point result, ref const U256 k, ref const P256Point peer, ref const P256Point mask) const
    {
        U256 t = void, none;
        mont_mul(t, k, p256_order.r2, p256_order);
        mont_mul(t, t, _w0, p256_order);
        mod_sub(t, none, t, 0, p256_order);
        return p256_mul_add(result, k, peer, t, mask);
    }
}


private:

immutable P256Point mask_m = [
    0x04, 0x88, 0x6e, 0x2f, 0x97, 0xac, 0xe4, 0x6e, 0x55, 0xba, 0x9d, 0xd7, 0x24, 0x25, 0x79, 0xf2,
    0x99, 0x3b, 0x64, 0xe1, 0x6e, 0xf3, 0xdc, 0xab, 0x95, 0xaf, 0xd4, 0x97, 0x33, 0x3d, 0x8f, 0xa1,
    0x2f, 0x5f, 0xf3, 0x55, 0x16, 0x3e, 0x43, 0xce, 0x22, 0x4e, 0x0b, 0x0e, 0x65, 0xff, 0x02, 0xac,
    0x8e, 0x5c, 0x7b, 0xe0, 0x94, 0x19, 0xc7, 0x85, 0xe0, 0xca, 0x54, 0x7d, 0x55, 0xa1, 0x2e, 0x2d,
    0x20,
];

immutable P256Point mask_n = [
    0x04, 0xd8, 0xbb, 0xd6, 0xc6, 0x39, 0xc6, 0x29, 0x37, 0xb0, 0x4d, 0x99, 0x7f, 0x38, 0xc3, 0x77,
    0x07, 0x19, 0xc6, 0x29, 0xd7, 0x01, 0x4d, 0x49, 0xa2, 0x4b, 0x4f, 0x98, 0xba, 0xa1, 0x29, 0x2b,
    0x49, 0x07, 0xd6, 0x0a, 0xa6, 0xbf, 0xad, 0xe4, 0x50, 0x08, 0xa6, 0x36, 0x33, 0x7f, 0x51, 0x68,
    0xc6, 0x4d, 0x9b, 0xd3, 0x60, 0x34, 0x80, 0x8c, 0xd5, 0x64, 0x49, 0x0b, 0x1e, 0x65, 0x6e, 0xdb,
    0xe7,
];


unittest
{
    import urt.crypto.pbkdf2;
    import urt.encoding : HexDecode;

    // the Matter project's verifier for passcode 20202021 with this salt and 1000 iterations
    immutable ubyte[4] passcode = [0x25, 0x42, 0x34, 0x01];
    ubyte[80] hash = void;
    assert(pbkdf2_hmac_sha256(passcode, cast(const(ubyte)[])"SPAKE2P Key Salt", 1000, hash));
    Spake2pVerifier verifier;
    spake2p_verifier(hash, verifier);
    ubyte[32] w0 = void;
    to_bytes(verifier.w0, w0);
    assert(w0 == HexDecode!"b96170aae803346884724fe9a3b287c30330c2a660375d17bb205a8cf1aecb35");
    assert(verifier.l == HexDecode!"0457f8ab79ee253ab6a8e46bb09e543ae422736de501e3db37d441fe344920d09548e4c18240630c4ff4913c53513839b7c07fcc0627a1b8573a149fcd1fa466cf");

    static immutable ubyte[8] context = [1, 2, 3, 4, 5, 6, 7, 8];
    static immutable ubyte[32] zeros;
    Spake2p prover, device;
    assert(!prover.verify(zeros));
    if (!prover.begin_prover(hash, context))
        return; // no random numbers here
    assert(device.begin_verifier(verifier, context));
    assert(device.finish(prover.share) && prover.finish(device.share));
    assert(prover.key == device.key);
    assert(device.verify(prover.confirm) && prover.verify(device.confirm));
    assert(!prover.verify(prover.confirm));

    // a wrong passcode
    hash[79] ^= 1;
    const ubyte[32] old = device.confirm;
    assert(prover.begin_prover(hash, context) && device.begin_verifier(verifier, context));
    assert(!prover.verify(old));
    assert(device.finish(prover.share) && prover.finish(device.share));
    assert(!device.verify(prover.confirm) && !prover.verify(device.confirm));

    // a share that is not on the curve
    P256Point bad = device.share;
    bad[64] ^= 1;
    const ubyte[32] stale = prover._expected;
    assert(!prover.finish(bad) && !prover.verify(stale));
}
