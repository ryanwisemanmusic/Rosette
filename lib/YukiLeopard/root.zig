//! Bounded, non-executing PE DLL inspection and PE32 loader admission policy.
//!
//! This module treats a DLL as bytes. It never maps executable pages, invokes
//! entry points, decompresses packed images, or claims to detect malware.
//! Hash approval pins the exact bytes a user chose to run; it does not prove
//! those bytes are benign.

const std = @import("std");
const api_policy = @import("api_policy.zig");

pub const ImportRisks = api_policy.ImportRisks;

pub const max_file_bytes: usize = 128 * 1024 * 1024;
pub const max_image_bytes: u32 = 512 * 1024 * 1024;
pub const max_sections: usize = 96;
pub const max_import_descriptors: usize = 128;
pub const max_imports_per_descriptor: usize = 4096;
pub const max_total_imports: usize = 65_536;
pub const max_name_bytes: usize = 4096;
pub const max_tls_callbacks: usize = 256;
/// The first isolated worker only exercises tiny, dependency-free DLL entry
/// points. Keep its address-space use well below the general image parser cap.
pub const max_isolated_worker_image_bytes: u32 = 32 * 1024 * 1024;

const IMAGE_FILE_DLL: u16 = 0x2000;
const IMAGE_FILE_MACHINE_I386: u16 = 0x014c;
const IMAGE_FILE_MACHINE_AMD64: u16 = 0x8664;
const IMAGE_SCN_MEM_EXECUTE: u32 = 0x2000_0000;
const IMAGE_SCN_MEM_WRITE: u32 = 0x8000_0000;

const DIR_EXPORT: usize = 0;
const DIR_IMPORT: usize = 1;
const DIR_SECURITY: usize = 4;
const DIR_BASERELOC: usize = 5;
const DIR_TLS: usize = 9;
const DIR_DELAY_IMPORT: usize = 13;

pub const AuditError = error{
    FileTooLarge,
    TruncatedImage,
    InvalidDosSignature,
    InvalidPeSignature,
    UnsupportedOptionalHeader,
    UnsupportedSectionCount,
    InvalidImageLayout,
    InvalidSectionLayout,
    InvalidDataDirectory,
    InvalidImportDirectory,
    ImportLimitExceeded,
    InvalidExportDirectory,
    InvalidTlsDirectory,
};

/// Capabilities that have an explicitly guest-only backend may be enabled for
/// a load. Defaults are deny. These switches must never mean direct host API
/// passthrough; the caller is asserting that the relevant operation is
/// serviced inside a virtual guest resource.
pub const CapabilityPolicy = struct {
    guest_filesystem: bool = false,
    guest_registry: bool = false,
    guest_device_io: bool = false,
    guest_network: bool = false,
    guest_process_inspection: bool = false,
    guest_remote_process_access: bool = false,
    guest_process_control: bool = false,
    guest_executable_memory: bool = false,
    guest_dynamic_load: bool = false,
};

pub const Section = struct {
    name: [8]u8,
    virtual_size: u32,
    virtual_address: u32,
    raw_size: u32,
    raw_offset: u32,
    characteristics: u32,

    pub fn mappedSize(self: Section) u32 {
        return @max(self.virtual_size, self.raw_size);
    }

    pub fn isExecutable(self: Section) bool {
        return (self.characteristics & IMAGE_SCN_MEM_EXECUTE) != 0;
    }

    pub fn isWritable(self: Section) bool {
        return (self.characteristics & IMAGE_SCN_MEM_WRITE) != 0;
    }
};

pub const ImageKind = enum(u8) { pe32, pe32_plus };

pub const Report = struct {
    sha256: [32]u8,
    machine: u16,
    kind: ImageKind,
    is_dll: bool,
    preferred_base: u64,
    entry_rva: u32,
    image_size: u32,
    header_size: u32,
    section_count: u16,
    import_library_count: u16 = 0,
    import_count: u32 = 0,
    export_count: u32 = 0,
    has_tls: bool = false,
    tls_callback_count: u16 = 0,
    has_delay_imports: bool = false,
    has_relocations: bool = false,
    has_certificate_table: bool = false,
    certificate_table_bounds_valid: bool = true,
    has_packer_marker: bool = false,
    has_writable_executable_section: bool = false,
    has_overlapping_sections: bool = false,
    entry_is_executable: bool = false,
    noncanonical_tls_directory_size: bool = false,
    import_risks: ImportRisks = .{},
    sections: [max_sections]Section = undefined,
};

pub const LoaderBlocker = enum {
    not_a_dll,
    unsupported_architecture,
    unsupported_packed_image,
    image_too_large,
    preferred_base_mismatch,
    invalid_entrypoint,
    writable_executable_section,
    overlapping_sections,
    tls_not_implemented,
    delay_imports_not_implemented,
    relocations_required,
    remote_code_injection_capability,
    remote_execution_handoff_not_sandboxed,
    ordinal_import_not_sandboxed,
    credential_access_not_sandboxed,
    anti_analysis_api_not_reviewed,
    service_persistence_not_sandboxed,
    filesystem_capability_not_sandboxed,
    registry_capability_not_sandboxed,
    device_io_capability_not_sandboxed,
    network_capability_not_sandboxed,
    process_inspection_capability_not_sandboxed,
    remote_process_access_not_sandboxed,
    process_control_capability_not_sandboxed,
    executable_memory_capability_not_sandboxed,
    dynamic_load_capability_not_sandboxed,
};

/// Execution is unavailable until DLL guest code runs in a dedicated OS
/// sandbox. Static admission checks and a digest allow-list do not isolate
/// code that is translated inside Rosette's process.
pub const ExecutionBlocker = enum { in_process_execution_forbidden };

/// The normal PE32 runner shares Rosette's address space and must never execute
/// an arbitrary DLL. Isolated worker runs use a separate entry point and never
/// clear this host-process gate.
pub fn executionBlocker() ?ExecutionBlocker {
    return .in_process_execution_forbidden;
}

/// Additional limits for the first isolated execution worker. That worker is
/// deliberately a DllMain smoke-test harness, not a Windows compatibility
/// layer: imports, TLS callbacks, and loader features that require external
/// behavior are denied before mapping the image.
pub const IsolatedWorkerBlocker = enum {
    image_over_worker_limit,
    imports_not_allowed,
    tls_not_allowed,
    delay_imports_not_allowed,
    invalid_certificate_table_bounds,
};

pub fn firstIsolatedWorkerBlocker(report: Report) ?IsolatedWorkerBlocker {
    if (report.image_size > max_isolated_worker_image_bytes) return .image_over_worker_limit;
    if (report.import_count != 0 or report.import_library_count != 0) return .imports_not_allowed;
    if (report.has_tls) return .tls_not_allowed;
    if (report.has_delay_imports) return .delay_imports_not_allowed;
    if (!report.certificate_table_bounds_valid) return .invalid_certificate_table_bounds;
    return null;
}

/// Inspect a PE image without loading or executing it. Counts and RVA walks
/// have hard limits so malformed files cannot make this tool loop forever.
pub fn inspect(bytes: []const u8) AuditError!Report {
    if (bytes.len > max_file_bytes) return error.FileTooLarge;
    if (bytes.len < 0x40) return error.TruncatedImage;
    if (try readU16(bytes, 0) != 0x5a4d) return error.InvalidDosSignature;

    const pe_offset: usize = @intCast(try readU32(bytes, 0x3c));
    if (pe_offset > bytes.len or bytes.len - pe_offset < 24) return error.TruncatedImage;
    if (try readU32(bytes, pe_offset) != 0x0000_4550) return error.InvalidPeSignature;

    const coff = pe_offset + 4;
    const machine = try readU16(bytes, coff);
    const section_count = try readU16(bytes, coff + 2);
    const optional_size = try readU16(bytes, coff + 16);
    const coff_characteristics = try readU16(bytes, coff + 18);
    if (section_count == 0 or section_count > max_sections) return error.UnsupportedSectionCount;

    const optional = coff + 20;
    if (optional > bytes.len or optional_size > bytes.len - optional or optional_size < 2) return error.TruncatedImage;
    const magic = try readU16(bytes, optional);
    const kind: ImageKind = switch (magic) {
        0x10b => .pe32,
        0x20b => .pe32_plus,
        else => return error.UnsupportedOptionalHeader,
    };
    const min_optional_size: usize = if (kind == .pe32) 96 else 112;
    if (optional_size < min_optional_size) return error.TruncatedImage;

    const entry_rva = try readU32(bytes, optional + 16);
    const preferred_base: u64 = if (kind == .pe32)
        try readU32(bytes, optional + 28)
    else
        try readU64(bytes, optional + 24);
    const image_size = try readU32(bytes, optional + 56);
    const header_size = try readU32(bytes, optional + 60);
    const number_of_directories = try readU32(bytes, optional + (if (kind == .pe32) @as(usize, 92) else 108));
    const directories_offset = optional + (if (kind == .pe32) @as(usize, 96) else 112);
    const available_directories = @min(number_of_directories, 16);
    const optional_end = optional + optional_size;
    const dir_bytes: usize = @as(usize, @intCast(available_directories)) * 8;
    if (directories_offset > optional_end or dir_bytes > optional_end - directories_offset) return error.TruncatedImage;
    if (image_size == 0 or image_size > max_image_bytes or header_size == 0 or header_size > image_size or header_size > bytes.len) {
        return error.InvalidImageLayout;
    }

    var directories = [_]DataDirectory{.{}} ** 16;
    for (0..@intCast(available_directories)) |index| {
        directories[index] = .{
            .rva = try readU32(bytes, directories_offset + index * 8),
            .size = try readU32(bytes, directories_offset + index * 8 + 4),
        };
        const directory = directories[index];
        if ((directory.rva == 0) != (directory.size == 0)) {
            if (index == DIR_SECURITY) return error.InvalidDataDirectory;
            // A few linkers emit an RVA with a zero size for optional tables.
            // Record it as absent instead of using a zero-sized range.
            directories[index] = .{};
        } else if (directory.rva != 0 and index != DIR_SECURITY) {
            const end = std.math.add(u64, directory.rva, directory.size) catch return error.InvalidDataDirectory;
            if (end > image_size) return error.InvalidDataDirectory;
        }
    }

    const section_table = optional_end;
    const section_table_size: usize = @as(usize, section_count) * 40;
    if (section_table > bytes.len or section_table_size > bytes.len - section_table) return error.TruncatedImage;
    var sections: [max_sections]Section = undefined;
    var report = Report{
        .sha256 = undefined,
        .machine = machine,
        .kind = kind,
        .is_dll = (coff_characteristics & IMAGE_FILE_DLL) != 0,
        .preferred_base = preferred_base,
        .entry_rva = entry_rva,
        .image_size = image_size,
        .header_size = header_size,
        .section_count = section_count,
    };

    for (0..section_count) |index| {
        const off = section_table + index * 40;
        var section: Section = undefined;
        @memcpy(&section.name, bytes[off .. off + 8]);
        section.virtual_size = try readU32(bytes, off + 8);
        section.virtual_address = try readU32(bytes, off + 12);
        section.raw_size = try readU32(bytes, off + 16);
        section.raw_offset = try readU32(bytes, off + 20);
        section.characteristics = try readU32(bytes, off + 36);

        const mapped_size = section.mappedSize();
        const virtual_end = std.math.add(u64, section.virtual_address, mapped_size) catch return error.InvalidSectionLayout;
        if (section.virtual_address < header_size or virtual_end > image_size) return error.InvalidSectionLayout;
        if (section.raw_size != 0) {
            const raw_start: usize = @intCast(section.raw_offset);
            const raw_size: usize = @intCast(section.raw_size);
            if (raw_start < header_size or raw_start > bytes.len or raw_size > bytes.len - raw_start) return error.InvalidSectionLayout;
        }
        if (section.isExecutable() and section.isWritable()) report.has_writable_executable_section = true;
        if (entry_rva >= section.virtual_address and entry_rva < virtual_end and section.isExecutable()) report.entry_is_executable = true;
        if (sectionNameLooksPacked(section.name)) report.has_packer_marker = true;
        sections[index] = section;
        report.sections[index] = section;
    }
    for (0..section_count) |left| {
        const a = sections[left];
        const a_end = @as(u64, a.virtual_address) + a.mappedSize();
        for (left + 1..section_count) |right| {
            const b = sections[right];
            const b_end = @as(u64, b.virtual_address) + b.mappedSize();
            if (a.virtual_address < b_end and b.virtual_address < a_end) report.has_overlapping_sections = true;
        }
    }

    if (std.mem.indexOf(u8, bytes, "PECompact") != null or std.mem.indexOf(u8, bytes, "PECompact2") != null) {
        report.has_packer_marker = true;
    }
    report.has_relocations = directories[DIR_BASERELOC].rva != 0;
    report.has_delay_imports = directories[DIR_DELAY_IMPORT].rva != 0;
    const certificate = directories[DIR_SECURITY];
    report.has_certificate_table = certificate.rva != 0;
    if (report.has_certificate_table) {
        const start: usize = @intCast(certificate.rva);
        const size: usize = @intCast(certificate.size);
        report.certificate_table_bounds_valid = start <= bytes.len and size <= bytes.len - start;
    }

    report.import_risks = try inspectImports(bytes, directories[DIR_IMPORT], &report);
    report.export_count = try inspectExports(bytes, directories[DIR_EXPORT], &report);
    try inspectTls(bytes, directories[DIR_TLS], kind, preferred_base, &report);
    std.crypto.hash.sha2.Sha256.hash(bytes, &report.sha256, .{});
    return report;
}

/// Return the first reason this PE32 loader cannot correctly admit the image.
/// This is a compatibility check, not a malware verdict.
pub fn firstLoaderBlocker(report: Report, requested_base: u32) ?LoaderBlocker {
    return firstLoaderBlockerWithPolicy(report, requested_base, .{});
}

/// Apply image-format blockers, followed by the caller's explicit capability
/// policy. The ordinary loader path should use `firstLoaderBlocker`, whose
/// policy denies all host-facing capabilities by default.
pub fn firstLoaderBlockerWithPolicy(report: Report, requested_base: u32, policy: CapabilityPolicy) ?LoaderBlocker {
    if (!report.is_dll) return .not_a_dll;
    if (report.machine != IMAGE_FILE_MACHINE_I386 or report.kind != .pe32) return .unsupported_architecture;
    if (report.has_packer_marker) return .unsupported_packed_image;
    if (report.image_size > max_image_bytes) return .image_too_large;
    if (report.preferred_base != requested_base and !report.has_relocations) return .preferred_base_mismatch;
    if (report.entry_rva == 0 or !report.entry_is_executable) return .invalid_entrypoint;
    if (report.has_writable_executable_section) return .writable_executable_section;
    if (report.has_overlapping_sections) return .overlapping_sections;
    if (report.import_risks.hasRemoteCodeInjectionCapability()) return .remote_code_injection_capability;
    if (report.import_risks.remote_execution_handoff) return .remote_execution_handoff_not_sandboxed;
    if (report.import_risks.ordinal_import) return .ordinal_import_not_sandboxed;
    if (report.import_risks.credential_access) return .credential_access_not_sandboxed;
    if (report.import_risks.anti_analysis) return .anti_analysis_api_not_reviewed;
    if (report.import_risks.service_persistence) return .service_persistence_not_sandboxed;
    if (report.has_tls) return .tls_not_implemented;
    if (report.has_delay_imports) return .delay_imports_not_implemented;
    if ((report.import_risks.filesystem_access or report.import_risks.filesystem_write) and !policy.guest_filesystem) return .filesystem_capability_not_sandboxed;
    if (report.import_risks.registry and !policy.guest_registry) return .registry_capability_not_sandboxed;
    if (report.import_risks.device_io and !policy.guest_device_io) return .device_io_capability_not_sandboxed;
    if (report.import_risks.network and !policy.guest_network) return .network_capability_not_sandboxed;
    if (report.import_risks.process_inspection and !policy.guest_process_inspection) return .process_inspection_capability_not_sandboxed;
    if (report.import_risks.remote_process_open and !policy.guest_remote_process_access) return .remote_process_access_not_sandboxed;
    if (report.import_risks.process_control and !policy.guest_process_control) return .process_control_capability_not_sandboxed;
    if (report.import_risks.executable_memory and !policy.guest_executable_memory) return .executable_memory_capability_not_sandboxed;
    if (report.import_risks.dynamic_load and !policy.guest_dynamic_load) return .dynamic_load_capability_not_sandboxed;
    return null;
}

/// Match one exact file digest against a comma, semicolon, or whitespace
/// separated SHA-256 allow-list. Invalid tokens are ignored, never widened.
pub fn hashIsApproved(digest: [32]u8, allowlist: []const u8) bool {
    var start: usize = 0;
    while (start < allowlist.len) {
        while (start < allowlist.len and isSeparator(allowlist[start])) : (start += 1) {}
        if (start == allowlist.len) break;
        var end = start;
        while (end < allowlist.len and !isSeparator(allowlist[end])) : (end += 1) {}
        const token = allowlist[start..end];
        if (token.len == 64 and tokenMatchesDigest(token, digest)) return true;
        start = end;
    }
    return false;
}

pub fn hexDigest(digest: [32]u8, out: *[64]u8) void {
    const alphabet = "0123456789abcdef";
    for (digest, 0..) |byte, index| {
        out[index * 2] = alphabet[byte >> 4];
        out[index * 2 + 1] = alphabet[byte & 0x0f];
    }
}

/// Check a strict directory boundary after both paths have been canonicalized
/// by the host (including symlink resolution). The target must be a child of
/// the parent directory; a sibling sharing only its textual prefix is not.
pub fn canonicalPathIsWithin(parent: []const u8, target: []const u8) bool {
    if (std.mem.eql(u8, parent, "/")) return target.len > 1 and target[0] == '/';
    if (target.len <= parent.len or !std.mem.startsWith(u8, target, parent)) return false;
    return target[parent.len] == '/';
}

const DataDirectory = struct { rva: u32 = 0, size: u32 = 0 };

fn inspectImports(bytes: []const u8, directory: DataDirectory, report: *Report) AuditError!ImportRisks {
    if (directory.rva == 0) return .{};
    if (directory.size < 20) return error.InvalidImportDirectory;
    var risks: ImportRisks = .{};
    const directory_end = std.math.add(u64, directory.rva, directory.size) catch return error.InvalidImportDirectory;
    var terminated = false;
    var descriptors: usize = 0;
    while (@as(u64, directory.rva) + @as(u64, @intCast(descriptors * 20)) + 20 <= directory_end) : (descriptors += 1) {
        if (descriptors >= max_import_descriptors) return error.ImportLimitExceeded;
        const descriptor_rva = std.math.add(u32, directory.rva, @as(u32, @intCast(descriptors * 20))) catch return error.InvalidImportDirectory;
        const offset = try rvaToFileOffset(bytes, report, descriptor_rva, 20);
        const descriptor = bytes[offset .. offset + 20];
        const original_thunk = readU32Unchecked(descriptor, 0);
        const name_rva = readU32Unchecked(descriptor, 12);
        const first_thunk = readU32Unchecked(descriptor, 16);
        if (original_thunk == 0 and name_rva == 0 and first_thunk == 0) {
            terminated = true;
            break;
        }
        if (name_rva == 0 or first_thunk == 0) return error.InvalidImportDirectory;
        _ = try readCStringAtRva(bytes, report, name_rva);
        report.import_library_count +|= 1;
        const thunk_rva = if (original_thunk != 0) original_thunk else first_thunk;
        var thunk_index: usize = 0;
        var thunk_terminated = false;
        while (thunk_index < max_imports_per_descriptor) : (thunk_index += 1) {
            const thunk_offset_rva = std.math.add(u32, thunk_rva, @as(u32, @intCast(thunk_index * 4))) catch return error.InvalidImportDirectory;
            const thunk_file_offset = try rvaToFileOffset(bytes, report, thunk_offset_rva, 4);
            const thunk = readU32Unchecked(bytes[thunk_file_offset..][0..4], 0);
            if (thunk == 0) {
                thunk_terminated = true;
                break;
            }
            report.import_count += 1;
            if (report.import_count > max_total_imports) return error.ImportLimitExceeded;
            if ((thunk & 0x8000_0000) == 0) {
                const by_name_rva = thunk & 0x7fff_ffff;
                const symbol = try readCStringAtRva(bytes, report, std.math.add(u32, by_name_rva, 2) catch return error.InvalidImportDirectory);
                api_policy.classifyImport(symbol, &risks);
            } else {
                // An ordinal cannot be checked against named capability
                // rules without resolving the importing DLL's export table.
                // The current child loader does not have that proof, so fail
                // closed rather than treating the ordinal as harmless.
                risks.ordinal_import = true;
            }
        }
        if (!thunk_terminated) return error.ImportLimitExceeded;
    }
    if (!terminated) return error.InvalidImportDirectory;
    return risks;
}

fn inspectExports(bytes: []const u8, directory: DataDirectory, report: *const Report) AuditError!u32 {
    if (directory.rva == 0) return 0;
    if (directory.size < 40) return error.InvalidExportDirectory;
    const offset = try rvaToFileOffset(bytes, report, directory.rva, 40);
    const number_of_functions = readU32Unchecked(bytes[offset .. offset + 40], 20);
    const number_of_names = readU32Unchecked(bytes[offset .. offset + 40], 24);
    if (number_of_names > number_of_functions or number_of_names > max_total_imports) return error.InvalidExportDirectory;
    const names_rva = readU32Unchecked(bytes[offset .. offset + 40], 32);
    const ordinals_rva = readU32Unchecked(bytes[offset .. offset + 40], 36);
    const functions_rva = readU32Unchecked(bytes[offset .. offset + 40], 28);
    if (number_of_functions != 0) _ = try rvaToFileOffset(bytes, report, functions_rva, @as(usize, number_of_functions) * 4);
    if (number_of_names != 0) {
        _ = try rvaToFileOffset(bytes, report, names_rva, @as(usize, number_of_names) * 4);
        _ = try rvaToFileOffset(bytes, report, ordinals_rva, @as(usize, number_of_names) * 2);
    }
    return number_of_functions;
}

fn inspectTls(bytes: []const u8, directory: DataDirectory, kind: ImageKind, preferred_base: u64, report: *Report) AuditError!void {
    if (directory.rva == 0) return;
    report.has_tls = true;
    const required_size: u32 = if (kind == .pe32) 24 else 40;
    if (directory.size < required_size) return error.InvalidTlsDirectory;
    report.noncanonical_tls_directory_size = directory.size != required_size;
    const offset = try rvaToFileOffset(bytes, report, directory.rva, required_size);
    const callbacks_va: u64 = if (kind == .pe32)
        readU32Unchecked(bytes[offset .. offset + required_size], 12)
    else
        try readU64(bytes, offset + 24);
    if (callbacks_va == 0) return;
    if (callbacks_va < preferred_base or callbacks_va - preferred_base > std.math.maxInt(u32)) return error.InvalidTlsDirectory;
    const callbacks_rva: u32 = @intCast(callbacks_va - preferred_base);
    const callback_width: u32 = if (kind == .pe32) 4 else 8;
    for (0..max_tls_callbacks) |index| {
        const item_delta = std.math.mul(u32, @intCast(index), callback_width) catch return error.InvalidTlsDirectory;
        const item_rva = std.math.add(u32, callbacks_rva, item_delta) catch return error.InvalidTlsDirectory;
        const item_offset = try rvaToFileOffset(bytes, report, item_rva, callback_width);
        const callback_va: u64 = if (kind == .pe32)
            readU32Unchecked(bytes[item_offset..][0..4], 0)
        else
            try readU64(bytes, item_offset);
        if (callback_va == 0) return;
        if (callback_va < preferred_base or callback_va - preferred_base >= report.image_size) return error.InvalidTlsDirectory;
        report.tls_callback_count +|= 1;
    }
    return error.InvalidTlsDirectory;
}

fn rvaToFileOffset(bytes: []const u8, report: *const Report, rva: u32, size: usize) AuditError!usize {
    return rvaToFileOffsetRaw(bytes, rva, size, report.header_size, report.image_size, report.sections[0..report.section_count]);
}

fn rvaToFileOffsetRaw(bytes: []const u8, rva: u32, size: usize, header_size: u32, image_size: u32, sections: []const Section) AuditError!usize {
    if (rva >= image_size and image_size != 0) return error.InvalidDataDirectory;
    if (header_size != 0 and rva < header_size) {
        const start: usize = @intCast(rva);
        if (start > bytes.len or size > bytes.len - start or @as(u64, rva) + size > header_size) return error.InvalidDataDirectory;
        return start;
    }
    for (sections) |section| {
        if (rva < section.virtual_address) continue;
        const delta = rva - section.virtual_address;
        if (@as(u64, delta) + size > section.raw_size) continue;
        const start = std.math.add(usize, section.raw_offset, delta) catch return error.InvalidDataDirectory;
        if (start > bytes.len or size > bytes.len - start) return error.InvalidDataDirectory;
        return start;
    }
    return error.InvalidDataDirectory;
}

fn readCStringAtRva(bytes: []const u8, report: *const Report, rva: u32) AuditError![]const u8 {
    const offset = try rvaToFileOffset(bytes, report, rva, 1);
    var end = offset;
    const limit = @min(bytes.len, offset + max_name_bytes);
    while (end < limit and bytes[end] != 0) : (end += 1) {}
    if (end == limit) return error.InvalidDataDirectory;
    return bytes[offset..end];
}

fn sectionNameLooksPacked(name: [8]u8) bool {
    const visible = std.mem.sliceTo(&name, 0);
    return std.ascii.eqlIgnoreCase(visible, ".pec") or
        std.ascii.eqlIgnoreCase(visible, ".pec1") or
        std.ascii.eqlIgnoreCase(visible, ".pec2") or
        std.ascii.eqlIgnoreCase(visible, "pec2");
}

fn isSeparator(byte: u8) bool {
    return byte == ',' or byte == ';' or std.ascii.isWhitespace(byte);
}

fn tokenMatchesDigest(token: []const u8, digest: [32]u8) bool {
    for (digest, 0..) |byte, index| {
        const high = hexValue(token[index * 2]) orelse return false;
        const low = hexValue(token[index * 2 + 1]) orelse return false;
        if ((high << 4 | low) != byte) return false;
    }
    return true;
}

fn hexValue(byte: u8) ?u8 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => null,
    };
}

fn readU16(bytes: []const u8, offset: usize) AuditError!u16 {
    if (offset > bytes.len or bytes.len - offset < 2) return error.TruncatedImage;
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn readU32(bytes: []const u8, offset: usize) AuditError!u32 {
    if (offset > bytes.len or bytes.len - offset < 4) return error.TruncatedImage;
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn readU64(bytes: []const u8, offset: usize) AuditError!u64 {
    if (offset > bytes.len or bytes.len - offset < 8) return error.TruncatedImage;
    return std.mem.readInt(u64, bytes[offset..][0..8], .little);
}

fn readU32Unchecked(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

test "SHA-256 allow-list is exact, case-insensitive, and token bounded" {
    const digest = [_]u8{0xab} ** 32;
    try std.testing.expect(hashIsApproved(digest, "00; ABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABAB,ff"));
    try std.testing.expect(!hashIsApproved(digest, "xABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABAB"));
    try std.testing.expect(!hashIsApproved(digest, "ABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABAB00"));
}

test "minimal PE32 image is inspected as data and classified as an executable" {
    const bytes = try minimalPe32Dll(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    const report = try inspect(bytes);
    try std.testing.expect(report.is_dll);
    try std.testing.expectEqual(IMAGE_FILE_MACHINE_I386, report.machine);
    try std.testing.expect(report.entry_is_executable);
    try std.testing.expectEqual(@as(?LoaderBlocker, null), firstLoaderBlocker(report, 0x1000_0000));
}

test "ordinary PE32 process path always blocks DLL execution" {
    try std.testing.expectEqual(@as(?ExecutionBlocker, .in_process_execution_forbidden), executionBlocker());
}

test "isolated worker policy admits only bounded import-free images" {
    const clean = Report{
        .sha256 = [_]u8{0} ** 32,
        .machine = IMAGE_FILE_MACHINE_I386,
        .kind = .pe32,
        .is_dll = true,
        .preferred_base = 0x1000_0000,
        .entry_rva = 0x1000,
        .image_size = 0x2000,
        .header_size = 0x400,
        .section_count = 1,
        .entry_is_executable = true,
    };
    try std.testing.expectEqual(@as(?IsolatedWorkerBlocker, null), firstIsolatedWorkerBlocker(clean));

    var report = clean;
    report.import_count = 1;
    try std.testing.expectEqual(IsolatedWorkerBlocker.imports_not_allowed, firstIsolatedWorkerBlocker(report).?);
    report = clean;
    report.has_tls = true;
    try std.testing.expectEqual(IsolatedWorkerBlocker.tls_not_allowed, firstIsolatedWorkerBlocker(report).?);
    report = clean;
    report.image_size = max_isolated_worker_image_bytes + 1;
    try std.testing.expectEqual(IsolatedWorkerBlocker.image_over_worker_limit, firstIsolatedWorkerBlocker(report).?);
}

test "loader policy rejects TLS, packer markers and unapproved preferred bases" {
    var report = Report{
        .sha256 = [_]u8{0} ** 32,
        .machine = IMAGE_FILE_MACHINE_I386,
        .kind = .pe32,
        .is_dll = true,
        .preferred_base = 0x1000_0000,
        .entry_rva = 0x1000,
        .image_size = 0x2000,
        .header_size = 0x200,
        .section_count = 1,
        .entry_is_executable = true,
    };
    try std.testing.expectEqual(@as(?LoaderBlocker, null), firstLoaderBlocker(report, 0x1000_0000));
    report.has_tls = true;
    try std.testing.expectEqual(LoaderBlocker.tls_not_implemented, firstLoaderBlocker(report, 0x1000_0000).?);
    report.has_tls = false;
    report.has_packer_marker = true;
    try std.testing.expectEqual(LoaderBlocker.unsupported_packed_image, firstLoaderBlocker(report, 0x1000_0000).?);
    report.has_packer_marker = false;
    try std.testing.expectEqual(LoaderBlocker.preferred_base_mismatch, firstLoaderBlocker(report, 0x2000_0000).?);
}

test "loader denies host-facing imported capabilities by default" {
    var report = Report{
        .sha256 = [_]u8{0} ** 32,
        .machine = IMAGE_FILE_MACHINE_I386,
        .kind = .pe32,
        .is_dll = true,
        .preferred_base = 0x1000_0000,
        .entry_rva = 0x1000,
        .image_size = 0x2000,
        .header_size = 0x200,
        .section_count = 1,
        .entry_is_executable = true,
    };
    const cases = [_]struct { risks: ImportRisks, blocker: LoaderBlocker }{
        .{ .risks = .{ .filesystem_access = true }, .blocker = .filesystem_capability_not_sandboxed },
        .{ .risks = .{ .filesystem_write = true }, .blocker = .filesystem_capability_not_sandboxed },
        .{ .risks = .{ .registry = true }, .blocker = .registry_capability_not_sandboxed },
        .{ .risks = .{ .device_io = true }, .blocker = .device_io_capability_not_sandboxed },
        .{ .risks = .{ .network = true }, .blocker = .network_capability_not_sandboxed },
        .{ .risks = .{ .process_inspection = true }, .blocker = .process_inspection_capability_not_sandboxed },
        .{ .risks = .{ .remote_process_open = true }, .blocker = .remote_process_access_not_sandboxed },
        .{ .risks = .{ .remote_execution_handoff = true }, .blocker = .remote_execution_handoff_not_sandboxed },
        .{ .risks = .{ .ordinal_import = true }, .blocker = .ordinal_import_not_sandboxed },
        .{ .risks = .{ .credential_access = true }, .blocker = .credential_access_not_sandboxed },
        .{ .risks = .{ .anti_analysis = true }, .blocker = .anti_analysis_api_not_reviewed },
        .{ .risks = .{ .service_persistence = true }, .blocker = .service_persistence_not_sandboxed },
        .{ .risks = .{ .process_control = true }, .blocker = .process_control_capability_not_sandboxed },
        .{ .risks = .{ .executable_memory = true }, .blocker = .executable_memory_capability_not_sandboxed },
        .{ .risks = .{ .dynamic_load = true }, .blocker = .dynamic_load_capability_not_sandboxed },
    };

    for (cases) |case| {
        report.import_risks = case.risks;
        try std.testing.expectEqual(case.blocker, firstLoaderBlocker(report, 0x1000_0000).?);
    }
}

test "guest capability opt-in is explicit and never permits the injection trio" {
    var report = Report{
        .sha256 = [_]u8{0} ** 32,
        .machine = IMAGE_FILE_MACHINE_I386,
        .kind = .pe32,
        .is_dll = true,
        .preferred_base = 0x1000_0000,
        .entry_rva = 0x1000,
        .image_size = 0x2000,
        .header_size = 0x200,
        .section_count = 1,
        .entry_is_executable = true,
    };
    const guest_only = CapabilityPolicy{
        .guest_filesystem = true,
        .guest_registry = true,
        .guest_device_io = true,
        .guest_network = true,
        .guest_process_inspection = true,
        .guest_remote_process_access = true,
        .guest_process_control = true,
        .guest_executable_memory = true,
        .guest_dynamic_load = true,
    };
    report.import_risks = .{
        .filesystem_access = true,
        .filesystem_write = true,
        .registry = true,
        .device_io = true,
        .network = true,
        .process_inspection = true,
        .remote_process_open = true,
        .process_control = true,
        .executable_memory = true,
        .dynamic_load = true,
    };
    try std.testing.expectEqual(@as(?LoaderBlocker, null), firstLoaderBlockerWithPolicy(report, 0x1000_0000, guest_only));

    report.import_risks.remote_memory_write = true;
    report.import_risks.remote_execution_handoff = true;
    try std.testing.expectEqual(
        LoaderBlocker.remote_code_injection_capability,
        firstLoaderBlockerWithPolicy(report, 0x1000_0000, guest_only).?,
    );
}

test "filesystem and device imports are classified as separate capabilities" {
    var risks: ImportRisks = .{};
    api_policy.classifyImport("CreateFileA", &risks);
    try std.testing.expect(risks.filesystem_access);
    try std.testing.expect(risks.filesystem_write);
    try std.testing.expect(!risks.device_io);

    risks = .{};
    api_policy.classifyImport("DeviceIoControl", &risks);
    try std.testing.expect(risks.device_io);
    try std.testing.expect(!risks.filesystem_access);

    risks = .{};
    api_policy.classifyImport("fopen", &risks);
    try std.testing.expect(risks.filesystem_access);
    risks = .{};
    api_policy.classifyImport("NtQueryValueKey", &risks);
    try std.testing.expect(risks.registry);
    risks = .{};
    api_policy.classifyImport("RegisterClassA", &risks);
    try std.testing.expect(!risks.registry);
    api_policy.classifyImport("RegSetValueExA", &risks);
    try std.testing.expect(risks.registry);
    risks = .{};
    api_policy.classifyImport("NtAllocateVirtualMemory", &risks);
    try std.testing.expect(risks.executable_memory);
}

test "network, credential, evasion and persistence names are classified" {
    const cases = .{
        .{ .name = "HttpOpenRequestW", .field = "network" },
        .{ .name = "sendto", .field = "network" },
        .{ .name = "gethostbyname", .field = "network" },
        .{ .name = "RasDialW", .field = "network" },
        .{ .name = "NetShareEnumW", .field = "network" },
        .{ .name = "CredReadW", .field = "credential_access" },
        .{ .name = "CryptUnprotectData", .field = "credential_access" },
        .{ .name = "LsaRetrievePrivateData", .field = "credential_access" },
        .{ .name = "VaultEnumerateItems", .field = "credential_access" },
        .{ .name = "IsDebuggerPresent", .field = "anti_analysis" },
        .{ .name = "CheckRemoteDebuggerPresent", .field = "anti_analysis" },
        .{ .name = "CreateServiceW", .field = "service_persistence" },
        .{ .name = "ChangeServiceConfigW", .field = "service_persistence" },
        .{ .name = "StartServiceW", .field = "service_persistence" },
        .{ .name = "NtMapViewOfSection", .field = "executable_memory" },
        .{ .name = "SetWindowsHookExW", .field = "remote_execution_handoff" },
    };

    inline for (cases) |case| {
        var risks: ImportRisks = .{};
        api_policy.classifyImport(case.name, &risks);
        try std.testing.expect(@field(risks, case.field));
    }
    var benign: ImportRisks = .{};
    api_policy.classifyImport("RegisterClassW", &benign);
    try std.testing.expect(!benign.registry);
    try std.testing.expect(!benign.network);
}

test "high-risk credential, service and code-handoff imports stay denied under guest grants" {
    var report = Report{
        .sha256 = [_]u8{0} ** 32,
        .machine = IMAGE_FILE_MACHINE_I386,
        .kind = .pe32,
        .is_dll = true,
        .preferred_base = 0x1000_0000,
        .entry_rva = 0x1000,
        .image_size = 0x2000,
        .header_size = 0x200,
        .section_count = 1,
        .entry_is_executable = true,
    };
    const allow_guest_capabilities = CapabilityPolicy{
        .guest_filesystem = true,
        .guest_registry = true,
        .guest_device_io = true,
        .guest_network = true,
        .guest_process_inspection = true,
        .guest_remote_process_access = true,
        .guest_process_control = true,
        .guest_executable_memory = true,
        .guest_dynamic_load = true,
    };
    const cases = .{
        .{ .risks = ImportRisks{ .credential_access = true }, .blocker = LoaderBlocker.credential_access_not_sandboxed },
        .{ .risks = ImportRisks{ .anti_analysis = true }, .blocker = LoaderBlocker.anti_analysis_api_not_reviewed },
        .{ .risks = ImportRisks{ .service_persistence = true }, .blocker = LoaderBlocker.service_persistence_not_sandboxed },
        .{ .risks = ImportRisks{ .remote_execution_handoff = true }, .blocker = LoaderBlocker.remote_execution_handoff_not_sandboxed },
    };
    inline for (cases) |case| {
        report.import_risks = case.risks;
        try std.testing.expectEqual(case.blocker, firstLoaderBlockerWithPolicy(report, 0x1000_0000, allow_guest_capabilities).?);
    }
}

test "canonical path containment checks directory boundaries" {
    try std.testing.expect(canonicalPathIsWithin("/sandbox/game", "/sandbox/game/child.exe"));
    try std.testing.expect(!canonicalPathIsWithin("/sandbox/game", "/sandbox/game-escape/child.exe"));
    try std.testing.expect(!canonicalPathIsWithin("/sandbox/game", "/sandbox/other.exe"));
    try std.testing.expect(!canonicalPathIsWithin("/sandbox/game", "/outside/child.exe"));
    try std.testing.expect(canonicalPathIsWithin("/", "/sandbox/child.exe"));
    try std.testing.expect(!canonicalPathIsWithin("/", "/"));
}

fn minimalPe32Dll(allocator: std.mem.Allocator) ![]u8 {
    const bytes = try allocator.alloc(u8, 0x600);
    @memset(bytes, 0);
    writeU16(bytes, 0, 0x5a4d);
    writeU32(bytes, 0x3c, 0x80);
    writeU32(bytes, 0x80, 0x0000_4550);
    writeU16(bytes, 0x84, IMAGE_FILE_MACHINE_I386);
    writeU16(bytes, 0x86, 1);
    writeU16(bytes, 0x94, 0xe0);
    writeU16(bytes, 0x96, IMAGE_FILE_DLL);
    writeU16(bytes, 0x98, 0x10b);
    writeU32(bytes, 0xa8, 0x1000);
    writeU32(bytes, 0xb4, 0x1000_0000);
    writeU32(bytes, 0xb8, 0x1000);
    writeU32(bytes, 0xbc, 0x200);
    writeU32(bytes, 0xd0, 0x2000);
    writeU32(bytes, 0xd4, 0x200);
    writeU32(bytes, 0xf4, 16);
    @memcpy(bytes[0x178..0x180], ".text\x00\x00\x00");
    writeU32(bytes, 0x180, 0x100);
    writeU32(bytes, 0x184, 0x1000);
    writeU32(bytes, 0x188, 0x200);
    writeU32(bytes, 0x18c, 0x400);
    writeU32(bytes, 0x19c, 0x6000_0020);
    bytes[0x400] = 0xc3;
    return bytes;
}

fn writeU16(bytes: []u8, offset: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[offset..][0..2], value, .little);
}

fn writeU32(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}
