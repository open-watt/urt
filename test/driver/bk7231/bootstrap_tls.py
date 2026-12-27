"""Link synthetic TLS on every shared Beken layout with an unaligned BSS tail."""
import runpy
import subprocess
import tempfile
import zlib
from pathlib import Path


def tool(name, *args):
    return subprocess.check_output(['arm-none-eabi-' + name, *args], text=True)


root = Path(__file__).resolve().parents[3]
layouts = root / 'platforms/bk7231'
pack = runpy.run_path(str(root / 'tools/pack_ram_image.py'))['pack']
with tempfile.TemporaryDirectory() as tmp:
    base = Path(tmp)
    # Both image formats converge on the same zero loop. Check its actual
    # assembly references as well as the linker symbols below.
    startup = root / 'src/urt/driver/bk7231/start.S'
    for flags in ([], ['-DBK7238'], ['-DBK7238', '-DURT_FREERTOS']):
        reset = base / 'reset.o'
        tool('gcc', '-mcpu=arm968e-s', '-marm', *flags, '-c', startup, '-o', reset)
        refs = set(tool('nm', '-u', reset).split())
        assert {'_bootstrap_zero_start', '_bss_end'} <= refs and '_bss_start' not in refs
    for alignment in (4, 8, 16):
        source = base / 'input.s'
        source.write_text(f"""
.section .text.vectors,"ax"
.global Reset_Handler, _ram_image_deflated
Reset_Handler: b .
_ram_image_deflated: .word 0
.section .data,"aw"
.fill 257,4,0xdeadbeef
.section .tdata,"awT",%progbits
.balign {alignment}
.fill 64,4,0xabcd0123
.section .tbss,"awT",%nobits
.space 259
.section .bss,"aw",%nobits
.space 11
""")
        obj, elf, raw = (base / name for name in ('input.o', 'app', 'app.bin'))
        tool('as', '-mcpu=arm968e-s', source, '-o', obj)
        for chip in ('bk7231n', 'bk7231t', 'bk7238'):
            tool('ld', '-L', layouts, '-T', layouts / (chip + '.ld'), obj, '-o', elf)
            tool('objcopy', '-O', 'binary', elf, raw)
            rows = tool('nm', '-P', '--defined-only', elf).splitlines()
            s = {f[0]: int(f[2], 16) for line in rows if len(f := line.split()) >= 3}
            start, end = s['_bootstrap_zero_start'], s['_bss_end']
            assert s['_data_end'] <= s['_tdata_start'] < s['_tdata_end'] <= start
            assert start == s['_tbss_start'] and s['_tbss_end'] == start + 259
            assert s['_tbss_end'] <= s['_bss_start'] <= end - 11
            assert end <= s['_persist_start'] and (start | end) % 4 == 0
            offset = s['_ram_image_load'] - s['_image_start']
            for mode in ('raw', 'deflate'):
                image = bytearray(raw.read_bytes())
                pack(image, s, mode)
                data = image[offset:]
                if mode == 'deflate':
                    data = zlib.decompress(data, -15)
                assert len(data) == s['_tdata_end'] - s['_data_start']
                assert data.endswith(bytes.fromhex('2301cdab') * 64)
                print(chip, alignment, mode, hex(start), hex(end), 'PASS')
