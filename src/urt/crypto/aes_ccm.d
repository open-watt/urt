// AES-128-CCM with a 13-byte nonce, as 802.15.4, Zigbee, Thread, Bluetooth LE and Matter use it (RFC 3610 with L = 2).
module urt.crypto.aes_ccm;

import urt.crypto.aes : aes_ecb_encrypt;
import urt.endian;

nothrow @nogc:


// Seals or opens a message in place. It holds a header that is only authenticated, below 0xFF00 bytes, then from `text`
// the part that is also encrypted, up to 65535 bytes, then `mic` bytes of tag: an even number from 4 to 16.
// The caller must never seal two messages with the same key and nonce: that exposes both, and lets others be forged.
// False when the tag does not match or the cipher fails. The text is wiped then, and the message is of no further use.
bool aes_ccm(ref const ubyte[16] key, ref const ubyte[13] nonce, ubyte[] message, size_t text, size_t mic, bool open)
{
    if (ccm(key, nonce, message, text, mic, open))
        return true;
    message[text .. $ - mic] = 0;
    return false;
}


private:

bool ccm(ref const ubyte[16] key, ref const ubyte[13] nonce, ubyte[] message, size_t text, size_t mic, bool open)
{
    assert(text < 0xFF00 && mic >= 4 && mic <= 16 && (mic & 1) == 0);
    assert(message.length >= text + mic && message.length - text - mic <= ushort.max);

    const size_t end = message.length - mic;
    align(ushort.alignof) ubyte[16] counter = void;
    ubyte[16] tag = void, stream = void;
    counter[0] = cast(ubyte)((text ? 0x41 : 1) + ((mic - 2) << 2));
    counter[1 .. 14] = nonce[];
    storeBigEndian(cast(ushort*)&counter[14], cast(ushort)(end - text));
    if (!encrypt(key, counter, tag))
        return false;
    tag[0] ^= cast(ubyte)(text >> 8);
    tag[1] ^= cast(ubyte)text;

    counter[0] = 1;
    uint block;
    size_t fill = text ? 2 : 0;
    foreach (i; 0 .. end)
    {
        ubyte b = message[i];
        if (i >= text)
        {
            const size_t at = (i - text) & 15;
            if (at == 0)
            {
                if (fill && !encrypt(key, tag, tag))
                    return false;
                fill = 0;
                storeBigEndian(cast(ushort*)&counter[14], cast(ushort)++block);
                if (!encrypt(key, counter, stream))
                    return false;
            }
            message[i] ^= stream[at];
            if (open)
                b = message[i];
        }
        tag[fill] ^= b;
        fill = (fill + 1) & 15;
        if (fill == 0 && !encrypt(key, tag, tag))
            return false;
    }
    if (fill && !encrypt(key, tag, tag))
        return false;

    counter[14 .. 16] = 0;
    if (!encrypt(key, counter, stream))
        return false;
    uint differ;
    foreach (i, ref b; message[end .. $])
    {
        const ubyte expected = tag[i] ^ stream[i];
        if (open)
            differ |= b ^ expected;
        else
            b = expected;
    }
    return differ == 0;
}

bool encrypt(ref const ubyte[16] key, ref const ubyte[16] input, ref ubyte[16] output)
    => aes_ecb_encrypt(key, input, output).succeeded;


unittest
{
    import urt.encoding : HexDecode;

    // RFC 3610, packet vectors 1 and 2: a message that ends inside a block, and one that ends on a block
    static immutable ubyte[16] key = HexDecode!"C0C1C2C3C4C5C6C7C8C9CACBCCCDCECF";
    static immutable ubyte[13] nonce1 = HexDecode!"00000003020100A0A1A2A3A4A5";
    static immutable ubyte[39] sealed1 = HexDecode!"0001020304050607588C979A61C663D2F066D0C2C0F989806D5F6B61DAC38417E8D12CFDF926E0";
    static immutable ubyte[13] nonce2 = HexDecode!"00000004030201A0A1A2A3A4A5";
    static immutable ubyte[40] sealed2 = HexDecode!"000102030405060772C91A36E135F8CF291CA894085C87E3CC15C439C9E43A3BA091D56E10400916";

    // longer than a one-byte length counts, and with nothing to encrypt or no header; the reference is OpenSSL
    static immutable ubyte[20] long_end = HexDecode!"38C68A2386CC23FD7FF1B979879A51D9266CC188";
    static immutable ubyte[16] empty_tag = HexDecode!"8DAA62949C0C4C5BA1A26230B77CBF12";

    static immutable ubyte[36] headerless = HexDecode!"50849F9269CE6BDAE87EC8DAD8E191986557636965A8BCD2477BD741C06D32EDB760726C";

    ubyte[600] buffer = void;
    ubyte[] seal(ref const ubyte[13] nonce, size_t length, size_t text, size_t mic)
    {
        foreach (i, ref b; buffer[0 .. length])
            b = cast(ubyte)i;
        assert(aes_ccm(key, nonce, buffer[0 .. length + mic], text, mic, false));
        return buffer[0 .. length + mic];
    }
    assert(seal(nonce1, 31, 8, 8) == sealed1);
    assert(seal(nonce2, 32, 8, 8) == sealed2);
    assert(seal(nonce1, 9, 9, 16)[9 .. $] == empty_tag);
    assert(seal(nonce1, 20, 0, 16) == headerless);

    ubyte[] message = seal(nonce1, 596, 21, 4);
    assert(message[$ - 20 .. $] == long_end);
    assert(aes_ccm(key, nonce1, message, 21, 4, true));
    foreach (i, b; message[0 .. 596])
        assert(b == cast(ubyte)i);

    // a changed header, text or tag is refused
    static immutable ubyte[3] places = [0, 8, 38];
    buffer[100 .. 123] = 0;
    foreach (at; places)
    {
        message = seal(nonce1, 31, 8, 8);
        message[at] ^= 1;
        assert(!aes_ccm(key, nonce1, message, 8, 8, true));
        assert(message[8 .. 31] == buffer[100 .. 123]);
    }
}
