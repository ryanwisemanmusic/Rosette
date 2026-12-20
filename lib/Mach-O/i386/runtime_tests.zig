//! Tests for the i386 Mach-O runtime facade and import contract.
const parent = @import("runtime.zig");
const std = parent.std;
const loader = parent.loader;
const Executor = parent.Executor;
const execution_engine = parent.execution_engine;
const DylibModule = parent.DylibModule;
const isI386MachO = parent.isI386MachO;
const Runtime = parent.Runtime;
const checkedStringCopy = parent.checkedStringCopy;
const isPublicExport = parent.isPublicExport;
const isDylibDependencyOf = parent.isDylibDependencyOf;
const findCallableSymbol = parent.findCallableSymbol;
const resolveInitializerTarget = parent.resolveInitializerTarget;
const appendLibrarySearchPathCandidates = parent.appendLibrarySearchPathCandidates;
const canonicalImportName = parent.canonicalImportName;
const isAllocationImport = parent.isAllocationImport;
const acquireCxaGuard = parent.acquireCxaGuard;
const releaseCxaGuard = parent.releaseCxaGuard;
const abortCxaGuard = parent.abortCxaGuard;
const _shared = .{ std, loader, Executor, execution_engine, DylibModule, isI386MachO, Runtime, checkedStringCopy, isPublicExport, isDylibDependencyOf, findCallableSymbol, resolveInitializerTarget, appendLibrarySearchPathCandidates, canonicalImportName, isAllocationImport, acquireCxaGuard, releaseCxaGuard, abortCxaGuard };

test "Mach-O private externals do not satisfy cross-image imports" {
    const public_function = loader.Symbol{
        .name = @constCast("_operator_new"[0..]),
        .kind = loader.n_ext | 0x0E,
        .section = 1,
        .description = 0,
        .value = 0x1000,
    };
    const private_function = loader.Symbol{
        .name = @constCast("_operator_new"[0..]),
        .kind = loader.n_ext | loader.n_pext | 0x0E,
        .section = 1,
        .description = 0,
        .value = 0x2000,
    };
    try std.testing.expect(isPublicExport(public_function));
    try std.testing.expect(!isPublicExport(private_function));
    try std.testing.expect(!isPublicExport(.{
        .name = @constCast("_operator_new"[0..]),
        .kind = loader.n_ext | loader.n_undef,
        .section = 0,
        .description = 0,
        .value = 0,
    }));
}

test "handle-based dlsym dependency search excludes unrelated dylibs" {
    const modules = [_]DylibModule{
        .{ .path = &.{}, .bytes = &.{}, .image = undefined, .slide = 0, .handle = 1 },
        .{ .path = &.{}, .bytes = &.{}, .image = undefined, .slide = 0, .handle = 2, .owner_index = 0 },
        .{ .path = &.{}, .bytes = &.{}, .image = undefined, .slide = 0, .handle = 3, .owner_index = 1 },
        .{ .path = &.{}, .bytes = &.{}, .image = undefined, .slide = 0, .handle = 4, .owner_index = null },
    };
    try std.testing.expect(isDylibDependencyOf(&modules, 0, 1));
    try std.testing.expect(isDylibDependencyOf(&modules, 0, 2));
    try std.testing.expect(!isDylibDependencyOf(&modules, 0, 3));
    try std.testing.expect(!isDylibDependencyOf(&modules, 0, 0));
}

test "private defined guest functions remain callable for runtime-owned ABI setup" {
    const private_setter = loader.Symbol{
        .name = @constCast("__Z14vgui_setMallocPFPvmE"[0..]),
        .kind = loader.n_pext | 0x0E,
        .section = 1,
        .description = 0,
        .value = 0x1B4C0,
    };
    const undefined_setter = loader.Symbol{
        .name = @constCast("__Z14vgui_setMallocPFPvmE"[0..]),
        .kind = loader.n_ext | loader.n_undef,
        .section = 0,
        .description = 0,
        .value = 0,
    };

    try std.testing.expectEqual(
        @as(?u32, 0x033C_B4C0),
        findCallableSymbol(&.{private_setter}, 0x033B_0000, "__Z14vgui_setMallocPFPvmE"),
    );
    try std.testing.expectEqual(
        @as(?u32, null),
        findCallableSymbol(&.{undefined_setter}, 0x033B_0000, "__Z14vgui_setMallocPFPvmE"),
    );
}

test "i386 Mach-O runtime recognizes only thin little or big endian i386 images" {
    var bytes = [_]u8{0} ** 8;
    std.mem.writeInt(u32, bytes[0..4], loader.mh_magic, .little);
    std.mem.writeInt(u32, bytes[4..8], loader.cpu_type_i386, .little);
    try std.testing.expect(isI386MachO(&bytes));
    std.mem.writeInt(u32, bytes[4..8], 0x0100_0007, .little);
    try std.testing.expect(!isI386MachO(&bytes));
    try std.testing.expect(!isI386MachO(bytes[0..7]));
}

test "i386 DYLD_LIBRARY_PATH searches fallback roots for tokenized dylib dependencies" {
    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |path| std.testing.allocator.free(path);
        paths.deinit(std.testing.allocator);
    }

    try appendLibrarySearchPathCandidates(
        std.testing.allocator,
        &paths,
        "/app:/extra::/app",
        "libSDL2-2.0.0.dylib",
    );
    try std.testing.expectEqual(@as(usize, 2), paths.items.len);
    try std.testing.expectEqualStrings("/app/libSDL2-2.0.0.dylib", paths.items[0]);
    try std.testing.expectEqualStrings("/extra/libSDL2-2.0.0.dylib", paths.items[1]);
}

test "i386 guest import names normalize Darwin suffixes" {
    try std.testing.expectEqualStrings("setenv", canonicalImportName("_setenv$UNIX2003"));
    try std.testing.expectEqualStrings("malloc", canonicalImportName("_malloc"));
    try std.testing.expectEqualStrings("Znam", canonicalImportName("__Znam"));
    try std.testing.expect(isAllocationImport(canonicalImportName("__Znwm")));
    try std.testing.expect(isAllocationImport(canonicalImportName("__Znaj")));
}

test "C++ local static guards acquire once and release or abort" {
    var guard = [_]u8{0} ** 8;
    try std.testing.expect(acquireCxaGuard(&guard));
    try std.testing.expect(!acquireCxaGuard(&guard));
    releaseCxaGuard(&guard);
    try std.testing.expectEqual(@as(u8, 1), guard[0]);
    try std.testing.expect(!acquireCxaGuard(&guard));

    guard[0] = 0;
    try std.testing.expect(acquireCxaGuard(&guard));
    abortCxaGuard(&guard);
    try std.testing.expect(acquireCxaGuard(&guard));
}

test "legacy Mach-O initializer pointers receive the image slide once" {
    const segments = [_]loader.Segment{
        .{
            .name = @constCast("__TEXT"[0..]),
            .vmaddr = 0,
            .vmsize = 0x75000,
            .fileoff = 0,
            .filesize = 0x75000,
            .maxprot = 7,
            .initprot = 5,
        },
    };
    const slide: u32 = 0x03780000;
    try std.testing.expectEqual(@as(?u32, 0x037F4F60), try resolveInitializerTarget(&segments, slide, 0x00074F60));
    try std.testing.expectEqual(@as(?u32, 0x037F4F60), try resolveInitializerTarget(&segments, slide, 0x037F4F60));
    try std.testing.expectEqual(@as(?u32, null), try resolveInitializerTarget(&segments, slide, 0x037F5000));
}

test "i386 raw XADD updates both operands and commits locked memory operations" {
    var registers = Executor.init(std.testing.allocator, 0x10000);
    defer registers.deinit();
    registers.setRawX86PeMode();
    registers.mem.base = 0x0040_0000;
    registers.regs.eip = 0x0040_0100;
    registers.regs.eax = 10;
    registers.regs.ecx = 3;
    const register_code_offset = registers.regs.eip - registers.mem.base;
    @memcpy(registers.mem.data[register_code_offset .. register_code_offset + 3], &[_]u8{ 0x0F, 0xC1, 0xC8 });

    var thunks = execution_engine.ThunkTable{};
    try std.testing.expect(execution_engine.execNext(&registers, &thunks));
    try std.testing.expectEqual(@as(u32, 13), registers.regs.eax);
    try std.testing.expectEqual(@as(u32, 10), registers.regs.ecx);
    try std.testing.expectEqual(@as(u32, 0x0040_0103), registers.regs.eip);

    registers.regs.eip = 0x0040_0200;
    registers.regs.eax = 0x0040_0300;
    registers.regs.ecx = 3;
    registers.mem.write32(registers.regs.eax, 10);
    const memory_code_offset = registers.regs.eip - registers.mem.base;
    @memcpy(registers.mem.data[memory_code_offset .. memory_code_offset + 4], &[_]u8{ 0xF0, 0x0F, 0xC1, 0x08 });

    try std.testing.expect(execution_engine.execNext(&registers, &thunks));
    try std.testing.expectEqual(@as(u32, 13), registers.mem.read32(registers.regs.eax));
    try std.testing.expectEqual(@as(u32, 10), registers.regs.ecx);
    try std.testing.expectEqual(@as(u32, 0x0040_0204), registers.regs.eip);
}

test "i386 raw SSE loads execute through the Mach-O guest path" {
    var guest = Executor.init(std.testing.allocator, 0x10000);
    defer guest.deinit();
    guest.setRawX86PeMode();
    guest.mem.base = 0x0040_0000;
    guest.regs.eip = 0x0040_0100;
    guest.regs.eax = 0x0040_0300;
    guest.regs.ecx = 0xDEAD_BEEF;
    guest.mem.write32(0x0040_0300, 0x1020_3040);
    guest.mem.write32(0x0040_0304, 0x5060_7080);
    guest.mem.write32(0x0040_0308, 0x90A0_B0C0);
    guest.mem.write32(0x0040_030C, 0xD0E0_F001);

    const aligned_code_offset = guest.regs.eip - guest.mem.base;
    @memcpy(guest.mem.data[aligned_code_offset .. aligned_code_offset + 3], &[_]u8{ 0x0F, 0x28, 0x00 }); // movaps xmm0, [eax]
    var thunks = execution_engine.ThunkTable{};
    try std.testing.expect(execution_engine.execNext(&guest, &thunks));
    try std.testing.expectEqual(@as(u32, 0x1020_3040), std.mem.readInt(u32, guest.regs.fpu.xmm[0][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xD0E0_F001), std.mem.readInt(u32, guest.regs.fpu.xmm[0][12..16], .little));

    guest.regs.fpu.xmm[1] = [_]u8{0xA5} ** 16;
    guest.regs.eip = 0x0040_0110;
    const scalar_code_offset = guest.regs.eip - guest.mem.base;
    @memcpy(guest.mem.data[scalar_code_offset .. scalar_code_offset + 4], &[_]u8{ 0xF3, 0x0F, 0x10, 0x08 }); // movss xmm1, [eax]
    try std.testing.expect(execution_engine.execNext(&guest, &thunks));
    try std.testing.expectEqual(@as(u32, 0x1020_3040), std.mem.readInt(u32, guest.regs.fpu.xmm[1][0..4], .little));
    try std.testing.expectEqual([_]u8{0} ** 12, guest.regs.fpu.xmm[1][4..16].*);

    guest.regs.eip = 0x0040_0120;
    const movd_code_offset = guest.regs.eip - guest.mem.base;
    @memcpy(guest.mem.data[movd_code_offset .. movd_code_offset + 4], &[_]u8{ 0x66, 0x0F, 0x6E, 0xD1 }); // movd xmm2, ecx
    try std.testing.expect(execution_engine.execNext(&guest, &thunks));
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), std.mem.readInt(u32, guest.regs.fpu.xmm[2][0..4], .little));
    try std.testing.expectEqual([_]u8{0} ** 12, guest.regs.fpu.xmm[2][4..16].*);
}

test "ldexp import result uses the i386 x87 floating return register" {
    var guest = Executor.init(std.testing.allocator, 0x10000);
    defer guest.deinit();

    const result = std.math.ldexp(@as(f64, 1.5), 4);
    Runtime.pushX87Value(&guest.regs.fpu, result);

    try std.testing.expectEqual(@as(u8, 7), guest.regs.fpu.x87_top);
    try std.testing.expectEqual(@as(f64, 24.0), guest.regs.fpu.x87_stack[7]);
    try std.testing.expectEqual(@as(u16, 0), guest.regs.fpu.tag & 0xC000);
    try std.testing.expectEqual(@as(u16, 0x3800), guest.regs.fpu.status & 0x3800);
}

test "ldexp scaling preserves zero, sign, infinities and subnormal results" {
    try std.testing.expectEqual(@as(f64, 24.0), std.math.ldexp(@as(f64, 1.5), 4));
    try std.testing.expectEqual(@as(f64, -24.0), std.math.ldexp(@as(f64, -1.5), 4));
    try std.testing.expectEqual(@as(f64, -0.0), std.math.ldexp(@as(f64, -0.0), 200));
    try std.testing.expect(std.math.isInf(std.math.ldexp(std.math.inf(f64), -100)));
    try std.testing.expectEqual(@as(f64, 0x0.0000000000001p-1022), std.math.ldexp(@as(f64, 0.5), -1073));
}

test "i386 raw register BT handles register modulo and signed memory bit-string offsets" {
    var guest = Executor.init(std.testing.allocator, 0x10000);
    defer guest.deinit();
    guest.setRawX86PeMode();
    guest.mem.base = 0x0040_0000;
    guest.regs.eip = 0x0040_0100;
    guest.regs.eax = 1 << 3;
    guest.regs.ecx = 35;
    const register_code_offset = guest.regs.eip - guest.mem.base;
    @memcpy(guest.mem.data[register_code_offset .. register_code_offset + 3], &[_]u8{ 0x0F, 0xA3, 0xC8 }); // bt eax, ecx
    var thunks = execution_engine.ThunkTable{};
    try std.testing.expect(execution_engine.execNext(&guest, &thunks));
    try std.testing.expectEqual(@as(u1, 1), guest.regs.flags.cf);
    try std.testing.expectEqual(@as(u32, 1 << 3), guest.regs.eax);

    guest.regs.eip = 0x0040_0110;
    guest.regs.eax = 0x0040_0300;
    guest.regs.ecx = 0xFFFF_FFFF; // Signed bit offset -1 selects bit 31 in the prior dword.
    guest.mem.write32(0x0040_02FC, 0x8000_0000);
    const memory_code_offset = guest.regs.eip - guest.mem.base;
    @memcpy(guest.mem.data[memory_code_offset .. memory_code_offset + 3], &[_]u8{ 0x0F, 0xA3, 0x08 }); // bt [eax], ecx
    guest.regs.flags.cf = 0;
    try std.testing.expect(execution_engine.execNext(&guest, &thunks));
    try std.testing.expectEqual(@as(u1, 1), guest.regs.flags.cf);
    try std.testing.expectEqual(@as(u32, 0x8000_0000), guest.mem.read32(0x0040_02FC));
}

test "i386 raw BSWAP, CBW, and CWDE update only their defined register bits" {
    var guest = Executor.init(std.testing.allocator, 0x10000);
    defer guest.deinit();
    guest.setRawX86PeMode();
    guest.mem.base = 0x0040_0000;
    guest.regs.eip = 0x0040_0100;
    guest.regs.eax = 0x1122_3344;
    const bswap_code_offset = guest.regs.eip - guest.mem.base;
    @memcpy(guest.mem.data[bswap_code_offset .. bswap_code_offset + 2], &[_]u8{ 0x0F, 0xC8 }); // bswap eax
    var thunks = execution_engine.ThunkTable{};
    try std.testing.expect(execution_engine.execNext(&guest, &thunks));
    try std.testing.expectEqual(@as(u32, 0x4433_2211), guest.regs.eax);

    guest.regs.eip = 0x0040_0110;
    guest.regs.eax = 0x1234_0080;
    const cbw_code_offset = guest.regs.eip - guest.mem.base;
    @memcpy(guest.mem.data[cbw_code_offset .. cbw_code_offset + 2], &[_]u8{ 0x66, 0x98 }); // cbw
    try std.testing.expect(execution_engine.execNext(&guest, &thunks));
    try std.testing.expectEqual(@as(u32, 0x1234_FF80), guest.regs.eax);

    guest.regs.eip = 0x0040_0120;
    guest.regs.eax = 0x0000_8001;
    const cwde_code_offset = guest.regs.eip - guest.mem.base;
    guest.mem.data[cwde_code_offset] = 0x98; // cwde
    try std.testing.expect(execution_engine.execNext(&guest, &thunks));
    try std.testing.expectEqual(@as(u32, 0xFFFF_8001), guest.regs.eax);
}

test "fortified i386 string copies and appends honor object bounds" {
    var destination = [_]u8{0} ** 24;
    try checkedStringCopy(&destination, "client.dylib", .copy, null);
    try std.testing.expectEqualStrings("client.dylib", std.mem.sliceTo(&destination, 0));

    destination = [_]u8{0} ** 24;
    @memcpy(destination[0..4], "tfc/");
    try checkedStringCopy(&destination, "cl_dlls/client.dylib", .append, null);
    try std.testing.expectEqualStrings("tfc/cl_dlls/client.dylib", std.mem.sliceTo(&destination, 0));

    destination = [_]u8{0} ** 24;
    try checkedStringCopy(&destination, "client", .copy_n, 9);
    try std.testing.expectEqualStrings("client", std.mem.sliceTo(&destination, 0));
    try checkedStringCopy(&destination, ".dylib", .append_n, 4);
    try std.testing.expectEqualStrings("client.dyl", std.mem.sliceTo(&destination, 0));

    var too_small = [_]u8{0xA5} ** 8;
    try std.testing.expectError(error.BufferTooSmall, checkedStringCopy(&too_small, "client.dylib", .copy, null));
    try std.testing.expectEqual([_]u8{0xA5} ** 8, too_small);
    try std.testing.expectError(error.DestinationNotTerminated, checkedStringCopy(&too_small, "x", .append, null));
}
