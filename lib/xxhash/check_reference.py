#!/usr/bin/env python3
"""Build independent Zig and vendored C libraries in a temporary directory."""
import ctypes as c
import pathlib
import platform
import random
import subprocess
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]


class Hash128(c.Structure):
    _fields_ = [("low64", c.c_uint64), ("high64", c.c_uint64)]


def main():
    with tempfile.TemporaryDirectory(prefix="rosette-xxhash-") as tmp:
        tmp = pathlib.Path(tmp)
        arch = {"arm64": "aarch64", "x86_64": "x86_64"}[platform.machine()]
        subprocess.run(["cc", "-arch", platform.machine(), "-O3", "-shared", "-fPIC",
                        str(ROOT / "pkg/vendor/sources/xxhash/xxhash.c"), "-o", str(tmp / "c.dylib")], check=True)
        subprocess.run(["zig", "build-lib", str(ROOT / "lib/xxhash/oracle_exports.zig"),
                        "-target", arch + "-macos", "-dynamic", "-O", "ReleaseFast",
                        "-femit-bin=" + str(tmp / "zig.dylib")], check=True)
        ref, zig = c.CDLL(str(tmp / "c.dylib")), c.CDLL(str(tmp / "zig.dylib"))
        for lib, name, seed, result in (
            (ref, "XXH32", c.c_uint32, c.c_uint32),
            (ref, "XXH64", c.c_uint64, c.c_uint64),
            (ref, "XXH3_64bits_withSeed", c.c_uint64, c.c_uint64),
            (ref, "XXH3_128bits_withSeed", c.c_uint64, Hash128),
            (zig, "zig_xxh32", c.c_uint32, c.c_uint32),
            (zig, "zig_xxh64", c.c_uint64, c.c_uint64),
            (zig, "zig_xxh3_64", c.c_uint64, c.c_uint64),
            (zig, "zig_xxh3_128", c.c_uint64, None),
        ):
            fn = getattr(lib, name)
            fn.argtypes = [c.c_void_p, c.c_size_t, seed]
            if name == "zig_xxh3_128":
                fn.argtypes = [*fn.argtypes, c.POINTER(Hash128)]
            fn.restype = result
        zig.zig_xxh3_64_unseeded.argtypes = [c.c_void_p, c.c_size_t]
        zig.zig_xxh3_64_unseeded.restype = c.c_uint64
        ref.XXH3_64bits.argtypes = [c.c_void_p, c.c_size_t]
        ref.XXH3_64bits.restype = c.c_uint64
        rng = random.Random(32)
        data = c.create_string_buffer(rng.randbytes(100016))
        cases = 0
        for n in list(range(4098)) + [8191, 8192, 8193, 16384, 65536, 100000]:
            for seed in (0, 1, 0xffffffffffffffff, rng.getrandbits(64)):
                ptr = c.addressof(data) + rng.randrange(16)
                assert ref.XXH32(ptr, n, seed & 0xffffffff) == zig.zig_xxh32(ptr, n, seed & 0xffffffff), ("32", n, seed)
                assert ref.XXH64(ptr, n, seed) == zig.zig_xxh64(ptr, n, seed), ("64", n, seed)
                assert ref.XXH3_64bits_withSeed(ptr, n, seed) == zig.zig_xxh3_64(ptr, n, seed), ("3-64", n, seed)
                expected = ref.XXH3_128bits_withSeed(ptr, n, seed)
                actual = Hash128()
                zig.zig_xxh3_128(ptr, n, seed, c.byref(actual))
                assert (expected.low64, expected.high64) == (actual.low64, actual.high64), ("3-128", n, seed)
                if seed == 0:
                    assert ref.XXH3_64bits(ptr, n) == zig.zig_xxh3_64_unseeded(ptr, n), ("3-64-unseeded", n)
                cases += 1
        print(f"PASS {cases} lengths/seeds/alignments, all four hash variants")


if __name__ == "__main__":
    main()
