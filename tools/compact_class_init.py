#!/usr/bin/env python3
"""Compact LDC class initializer sections in a little-endian ARM ELF object.

Use on a single object compiled with CompactClassInit and without RTTI, before
linking. The compiler-emitted vtable and default pointer relocations are retained.
"""

import argparse
import re
from pathlib import Path
from struct import Struct


def compact(data):
    if data[:4] != b"\x7fELF" or data[5] != 1 or data[4] not in (1, 2):
        raise ValueError("expected a little-endian ELF object")

    wide = data[4] == 2
    word_size = 8 if wide else 4
    offset_size = 2 if wide else 1
    word = Struct("<Q" if wide else "<I")
    uint = Struct("<I")
    header = Struct("<16sHHIQQQIHHHHHH" if wide else "<16sHHIIIIIHHHHHH")
    section = Struct("<IIQQQQIIQQ" if wide else "<10I")
    symbol = Struct("<IBBHQQ" if wide else "<IIIBBH")
    fields = header.unpack_from(data)
    machine = 183 if wide else 40
    if fields[1:3] != (1, machine) or fields[11] != section.size:
        raise ValueError("expected an ARM or AArch64 relocatable object")

    section_offset = fields[6]
    section_count = fields[12] or section.unpack_from(data, section_offset)[5]
    sections = [list(section.unpack_from(data, section_offset + i * section.size)) for i in range(section_count)]
    sym_index, symtab = next((i, s) for i, s in enumerate(sections) if s[1] == 2)
    strings = sections[symtab[6]]
    names = data[strings[4]:strings[4] + strings[5]]
    extended = next((s for s in sections if s[1] == 18 and s[6] == sym_index), None)
    symbols = []
    for i, offset in enumerate(range(symtab[4], symtab[4] + symtab[5], symbol.size)):
        entry = symbol.unpack_from(data, offset)
        if wide:
            name, info, _, index, value, size = entry
        else:
            name, value, size, info, _, index = entry
        if index == 0xFFFF:
            index = uint.unpack_from(data, extended[4] + i * uint.size)[0]
        symbols.append((names[name:names.index(0, name)], index, value, size, info))

    if not any(name == b"__urt_initialize_compact_class" and 0 < index < section_count
               for name, index, _, _, _ in symbols):
        raise ValueError("object was not compiled with CompactClassInit")

    relocs = {}
    for s in sections:
        if s[1] not in (4, 9) or s[6] != sym_index:
            continue
        target = s[7]
        entries = relocs.setdefault(target, [])
        for pos in range(s[4], s[4] + s[5], s[9]):
            offset = word.unpack_from(data, pos)[0]
            info = word.unpack_from(data, pos + word_size)[0]
            shift = 32 if wide else 8
            entries.append((offset, info >> shift, info & ((1 << shift) - 1), pos))

    candidates = {}
    for i, (name, index, value, size, _) in enumerate(symbols):
        if not name.endswith(b"6__initZ") or not (0 < index < section_count) or sections[index][1] != 1:
            continue
        vtable = next((symbols[target][0] for offset, target, _, _ in relocs.get(index, ()) if offset == 0), b"")
        if vtable != name[:-len(b"__initZ")] + b"__vtblZ":
            continue
        if value or size != sections[index][5] or index in candidates:
            raise ValueError(f"expected a separate section for {name!r}")
        candidates[index] = (i, name, size)
    if not candidates:
        raise ValueError("no class initializers found")

    for source, entries in relocs.items():
        flags = sections[source][2]
        if not (flags & 2) or flags & 4:
            continue
        for _, target, _, _ in entries:
            if symbols[target][1] in candidates:
                raise ValueError(f"class initializer referenced by allocated data: {symbols[target][0]!r}")

    old_total = new_total = 0
    for index, (sym, name, size) in candidates.items():
        s = sections[index]
        initial = data[s[4]:s[4] + size]
        end = size - size % word_size
        entries = relocs[index]
        relocation_offsets = {offset for offset, _, _, _ in entries}
        if any(offset % word_size or offset >= end or kind != (257 if wide else 2)
               for offset, _, kind, _ in entries):
            raise ValueError(f"unsupported initializer relocation: {name!r}")
        offsets = [i // word_size for i in range(word_size, end, word_size)
                   if i in relocation_offsets or any(initial[i:i + word_size])]
        tail = initial[end:] if any(initial[end:]) else b""
        if len(offsets) > 255 or (offsets and offsets[-1] >= 1 << (8 * offset_size)):
            raise ValueError(f"initializer exceeds compact word limits: {name!r}")

        record = initial[:word_size] + bytes([len(offsets), len(tail)])
        record += b"".join(offset.to_bytes(offset_size, "little") for offset in offsets)
        record += bytes(-len(record) % word_size)
        positions = {0: 0}
        for offset in offsets:
            offset *= word_size
            positions[offset] = len(record)
            record += initial[offset:offset + word_size]
        record += tail
        for offset, _, _, pos in entries:
            word.pack_into(data, pos, positions[offset])

        # Keep section indices, groups, alignment and symbol bindings unchanged.
        # Appending only when necessary keeps the intermediate object small.
        if len(record) > size:
            data.extend(bytes(-len(data) % s[8]))
            s[4] = len(data)
            data.extend(record)
        else:
            data[s[4]:s[4] + len(record)] = record
        s[5] = len(record)
        word.pack_into(data, symtab[4] + sym * symbol.size + (16 if wide else 8), len(record))
        section.pack_into(data, section_offset + index * section.size, *s)
        old_total += size
        new_total += len(record)
    section_names = sections[fields[13] if fields[13] != 0xFFFF else sections[0][6]]
    names = data[section_names[4]:section_names[4] + section_names[5]]
    libraries = []
    for name, _, _, _, offset, size, *_ in sections:
        if names[name:names.index(0, name)] != b".deplibs":
            continue
        for library in data[offset:offset + size].split(b"\0"):
            if not library:
                continue
            if not re.fullmatch(rb"[A-Za-z0-9_+.-]+", library):
                raise ValueError(f"unsupported dependent library: {library!r}")
            libraries.append(library.decode('ascii'))
    return len(candidates), old_total, new_total, libraries


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--link-flags", type=Path)
    args = parser.parse_args()
    data = bytearray(args.source.read_bytes())
    try:
        count, before, after, libraries = compact(data)
    except (ValueError, StopIteration) as error:
        parser.exit(1, f"compact_class_init: {error}\n")
    args.output.write_bytes(data)
    if args.link_flags:
        args.link_flags.write_text("\n".join(f"-L-l{library}" for library in libraries))
    print(f"Class initializers: {count}, {before} -> {after} bytes")


if __name__ == "__main__":
    main()
