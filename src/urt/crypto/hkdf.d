module urt.crypto.hkdf;

import urt.digest.hmac;
import urt.digest.sha;

nothrow @nogc:


// RFC 5869. `output` may be up to 255 * 32 bytes.
void hkdf_sha256(const(ubyte)[] salt, const(ubyte)[] secret, const(void)[] info, ubyte[] output)
{
    assert(output.length <= 255 * 32);

    const ubyte[32] key = hmac!SHA256Context(salt, secret);
    ubyte[32] block = void;
    ubyte count = 0;
    foreach (i, ref b; output)
    {
        if (i % 32 == 0)
        {
            HMACContext!SHA256Context h;
            hmac_init(h, key);
            if (count++)
                hmac_update(h, block);
            hmac_update(h, info);
            hmac_update(h, (&count)[0 .. 1]);
            block = hmac_finalise(h);
        }
        b = block[i % 32];
    }
}


unittest
{
    import urt.encoding : HexDecode;

    // RFC 5869 test cases 1 and 3
    static immutable ubyte[22] secret = 0x0b;
    ubyte[42] output = void;
    immutable salt = HexDecode!"000102030405060708090a0b0c";
    immutable info = HexDecode!"f0f1f2f3f4f5f6f7f8f9";
    hkdf_sha256(salt, secret, info, output);
    assert(output == HexDecode!"3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865");
    hkdf_sha256(null, secret, null, output);
    assert(output == HexDecode!"8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8");
}
