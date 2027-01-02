// AES-128-CMAC (RFC 4493), as Bluetooth LE pairing uses it.
module urt.crypto.aes_cmac;

import urt.crypto.aes : aes_ecb_encrypt;

nothrow @nogc:


// False when the cipher fails, and then the tag is left as it was. The tag may overlap the key or the message.
bool aes_cmac(alias encrypt = aes_ecb_encrypt)(ref const ubyte[16] key, const(ubyte)[] message, ref ubyte[16] tag)
{
    const size_t fill = message.length & 15;
    const bool whole = message.length && !fill;

    ubyte[16] last;
    if (!encrypt(key, last, last))
        return false;
    double_block(last);
    if (!whole)
    {
        double_block(last);
        last[fill] ^= 0x80;
    }

    ubyte[16] state;
    foreach (i, b; message)
    {
        if (i && !(i & 15) && !encrypt(key, state, state))
            return false;
        state[i & 15] ^= b;
    }
    state[] ^= last[];
    if (!encrypt(key, state, state))
        return false;
    tag = state;
    return true;
}


private:

// Multiplies by x in GF(2^128), big-endian.
void double_block(ref ubyte[16] block) pure
{
    const uint carry = block[0] >> 7;
    foreach (i; 0 .. 15)
        block[i] = cast(ubyte)(block[i] << 1 | block[i + 1] >> 7);
    block[15] = cast(ubyte)(block[15] << 1 ^ carry * 0x87);
}


unittest
{
    import urt.crypto.aes : AesSw;
    import urt.encoding : HexDecode;
    import urt.result;

    static Result software(const(ubyte)[] key, ref const ubyte[16] input, ref ubyte[16] output) nothrow @nogc
    {
        AesSw aes;
        if (!aes.expand(key))
            return InternalResult.invalid_parameter;
        aes.encrypt(input, output);
        return Result.success;
    }

    static uint calls;
    static Result fails_second(const(ubyte)[] key, ref const ubyte[16] input, ref ubyte[16] output) nothrow @nogc
    {
        if (++calls == 2)
            return InternalResult.failed;
        return software(key, input, output);
    }

    // RFC 4493, section 4
    static immutable ubyte[16] key = HexDecode!"2b7e151628aed2a6abf7158809cf4f3c";
    static immutable ubyte[64] message = HexDecode!"6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e5130c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710";
    static immutable size_t[4] lengths = [0, 16, 40, 64];
    static immutable ubyte[16][4] tags = [
        HexDecode!"bb1d6929e95937287fa37d129b756746",
        HexDecode!"070a16b46b4d4144f79bdd9dd04a287c",
        HexDecode!"dfa66747de9ae63030ca32611497c827",
        HexDecode!"51f0bebf7e3b9d92fc49741779363cfe",
    ];

    foreach (i, length; lengths)
    {
        ubyte[16] tag = void, software_tag = void;
        assert(aes_cmac(key, message[0 .. length], tag) && tag == tags[i]);
        assert(aes_cmac!software(key, message[0 .. length], software_tag) && software_tag == tags[i]);
    }

    ubyte[16][4] blocks = void;
    blocks[0].ptr[0 .. 64] = message[];
    assert(aes_cmac(key, blocks[0].ptr[0 .. 64], blocks[0]) && blocks[0] == tags[3]);

    ubyte[16] shared_key = key;
    assert(aes_cmac(shared_key, message[], shared_key) && shared_key == tags[3]);

    // one block takes two cipher calls
    ubyte[16] kept = key;
    assert(!aes_cmac!fails_second(key, message[0 .. 16], kept) && calls == 2 && kept == key);
}
