//! Offline PE DLL auditor. It reads headers and tables only; it never loads a
//! DLL into the process or calls its entry point.
const std = @import("std");
const yuki = @import("root.zig");

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--stdin")) {
        // This mode lets the separately sandboxed app helper receive bytes
        // through an inherited pipe without granting it file access.
        var stdin_buffer: [4096]u8 = undefined;
        var stdin_reader = std.Io.File.stdin().readerStreaming(init.io, &stdin_buffer);
        const bytes = stdin_reader.interface.allocRemaining(allocator, .limited(yuki.max_file_bytes)) catch |err| {
            std.debug.print("<stdin>: read failed: {s}\n", .{@errorName(err)});
            return err;
        };
        auditBytes("<stdin>", bytes);
        return;
    }
    if (args.len < 2) {
        std.debug.print("Usage: rosette-dll-audit <dll> [dll ...] | --stdin\n", .{});
        return error.MissingDllPath;
    }

    for (args[1..]) |path| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(init.io, path, allocator, .limited(yuki.max_file_bytes)) catch |err| {
            std.debug.print("{s}: read failed: {s}\n", .{ path, @errorName(err) });
            continue;
        };
        auditBytes(path, bytes);
    }
}

fn auditBytes(path: []const u8, bytes: []const u8) void {
    const report = yuki.inspect(bytes) catch |err| {
        std.debug.print("{s}: rejected during static parse: {s}\n", .{ path, @errorName(err) });
        return;
    };
    var digest_text: [64]u8 = undefined;
    yuki.hexDigest(report.sha256, &digest_text);
    std.debug.print(
        "{s}\n  format={s} machine=0x{X:0>4} dll={any} base=0x{X} entry_rva=0x{X} image_size={d} sections={d}\n  imports={d} libraries={d} exports={d} tls={any} tls_callbacks={d} delay_imports={any} relocations={any}\n  certificate_table={s} packer_marker={any} wx_section={any} overlapping_sections={any}\n",
        .{
            path,
            @tagName(report.kind),
            report.machine,
            report.is_dll,
            report.preferred_base,
            report.entry_rva,
            report.image_size,
            report.section_count,
            report.import_count,
            report.import_library_count,
            report.export_count,
            report.has_tls,
            report.tls_callback_count,
            report.has_delay_imports,
            report.has_relocations,
            if (report.has_certificate_table)
                (if (report.certificate_table_bounds_valid) "present-unverified" else "invalid-bounds")
            else
                "absent",
            report.has_packer_marker,
            report.has_writable_executable_section,
            report.has_overlapping_sections,
        },
    );
    std.debug.print(
        "  import_risks: filesystem_access={any} filesystem_write={any} process_control={any} executable_memory={any} device_io={any} network={any} registry={any} dynamic_load={any} process_inspection={any} remote_process_open={any} remote_memory_write={any} remote_execution_handoff={any} ordinal_import={any} credential_access={any} anti_analysis={any} service_persistence={any} remote_injection_pattern={any}\n",
        .{
            report.import_risks.filesystem_access,
            report.import_risks.filesystem_write,
            report.import_risks.process_control,
            report.import_risks.executable_memory,
            report.import_risks.device_io,
            report.import_risks.network,
            report.import_risks.registry,
            report.import_risks.dynamic_load,
            report.import_risks.process_inspection,
            report.import_risks.remote_process_open,
            report.import_risks.remote_memory_write,
            report.import_risks.remote_execution_handoff,
            report.import_risks.ordinal_import,
            report.import_risks.credential_access,
            report.import_risks.anti_analysis,
            report.import_risks.service_persistence,
            report.import_risks.hasRemoteCodeInjectionCapability(),
        },
    );
    std.debug.print(
        "  sha256={s}\n  pe32_static_admission={s}\n",
        .{
            digest_text,
            if (yuki.firstLoaderBlocker(report, 0x1000_0000)) |blocker|
                @tagName(blocker)
            else
                "no_format_or_import_blocker (not runtime approval)",
        },
    );
    if (yuki.executionBlocker()) |blocker| {
        std.debug.print("  runtime_dll_execution=blocked:{s}\n", .{@tagName(blocker)});
    } else {
        std.debug.print("  runtime_dll_execution=not-blocked-by-isolation-gate\n", .{});
    }
}
