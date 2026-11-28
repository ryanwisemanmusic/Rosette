//! Bounded structural validation for GoldSrc studio-model v10 files.
//!
//! Record layouts follow Valve's published `engine/studio.h`. This validates
//! offsets, references, geometry command streams, embedded texture pixels and
//! local compressed animation streams. It does not prove rendering, external
//! sequence-group discovery, or runtime model-consumer behavior.

const std = @import("std");

const main_header_bytes: usize = 244;
const seq_header_bytes: usize = 76;
const bone_stride: usize = 112;
const bone_controller_stride: usize = 24;
const hitbox_stride: usize = 32;
const sequence_stride: usize = 176;
const sequence_group_stride: usize = 104;
const texture_stride: usize = 80;
const bodypart_stride: usize = 76;
const attachment_stride: usize = 88;
const model_stride: usize = 112;
const mesh_stride: usize = 20;
const event_stride: usize = 76;
const pivot_stride: usize = 20;

pub const Summary = struct {
    error_detail: ?[]const u8 = null,
    is_sequence_group: bool = false,
    external_animation_sequences: u64 = 0,
    opaque_deformation_groups: u64 = 0,
    trailing_bytes: usize = 0,
};

pub const ExternalGroup = struct {
    group_index: usize,
    target_path: []const u8,
};

pub const ExternalAnimation = struct {
    group_index: usize,
    sequence_index: usize,
    target_path: []const u8,
    animation_offset: usize,
    descriptor_count: usize,
    frame_count: usize,
};

pub const ExternalReferences = struct {
    groups: []ExternalGroup,
    animations: []ExternalAnimation,
};

const Table = struct { count: usize, offset: usize };

/// Returns structural findings for IDST/IDSQ version 10. The caller should
/// keep unknown model versions opaque rather than passing them here.
pub fn inspect(bytes: []const u8) Summary {
    var summary = Summary{};
    if (bytes.len < 8) return fail(summary, "studio-model signature/version prefix is truncated");
    const is_idst = std.mem.eql(u8, bytes[0..4], "IDST");
    summary.is_sequence_group = std.mem.eql(u8, bytes[0..4], "IDSQ");
    if (!is_idst and !summary.is_sequence_group) return fail(summary, "IDST/IDSQ signature is absent");
    if (readI32(bytes, 4) != 10) return fail(summary, "studio-model version is not 10");

    if (summary.is_sequence_group) {
        if (bytes.len < seq_header_bytes) return fail(summary, "IDSQ sequence-group header is truncated");
        const length = readI32(bytes, 72) orelse return fail(summary, "IDSQ declared length is truncated");
        if (length < seq_header_bytes or @as(usize, @intCast(length)) > bytes.len) {
            return fail(summary, "IDSQ declared length is outside the file");
        }
        summary.trailing_bytes = bytes.len - @as(usize, @intCast(length));
        return summary;
    }

    if (bytes.len < main_header_bytes) return fail(summary, "IDST v10 header is truncated");
    const declared_raw = readI32(bytes, 72) orelse return fail(summary, "IDST declared length is truncated");
    if (declared_raw < main_header_bytes or @as(usize, @intCast(declared_raw)) > bytes.len) {
        return fail(summary, "IDST declared length is outside the file");
    }
    const length: usize = @intCast(declared_raw);
    summary.trailing_bytes = bytes.len - length;

    if (!finiteFloats(bytes, 76, 15)) return fail(summary, "IDST eye, movement, or clipping bounds contain a non-finite float");

    var bones: Table = undefined;
    var controllers: Table = undefined;
    var hitboxes: Table = undefined;
    var sequences: Table = undefined;
    var groups: Table = undefined;
    var textures: Table = undefined;
    var bodyparts: Table = undefined;
    var attachments: Table = undefined;
    if (readTable(bytes, length, 140, 144, bone_stride, &bones)) |detail| return fail(summary, detail);
    if (readTable(bytes, length, 148, 152, bone_controller_stride, &controllers)) |detail| return fail(summary, detail);
    if (readTable(bytes, length, 156, 160, hitbox_stride, &hitboxes)) |detail| return fail(summary, detail);
    if (readTable(bytes, length, 164, 168, sequence_stride, &sequences)) |detail| return fail(summary, detail);
    if (readTable(bytes, length, 172, 176, sequence_group_stride, &groups)) |detail| return fail(summary, detail);
    if (readTable(bytes, length, 180, 184, texture_stride, &textures)) |detail| return fail(summary, detail);
    if (readTable(bytes, length, 204, 208, bodypart_stride, &bodyparts)) |detail| return fail(summary, detail);
    if (readTable(bytes, length, 212, 216, attachment_stride, &attachments)) |detail| return fail(summary, detail);

    if (validateBones(bytes, bones, controllers)) |detail| return fail(summary, detail);
    if (validateControllers(bytes, controllers, bones)) |detail| return fail(summary, detail);
    if (validateHitboxes(bytes, hitboxes, bones)) |detail| return fail(summary, detail);
    if (validateSequences(bytes, length, sequences, groups, bones, &summary)) |detail| return fail(summary, detail);
    if (validateTextures(bytes, length, textures)) |detail| return fail(summary, detail);
    if (validateSkins(bytes, length, bones, textures)) |detail| return fail(summary, detail);
    if (validateBodyparts(bytes, length, bodyparts, bones, textures, &summary)) |detail| return fail(summary, detail);
    if (validateAttachments(bytes, attachments, bones)) |detail| return fail(summary, detail);
    if (validateTransitions(bytes, length)) |detail| return fail(summary, detail);
    return summary;
}

fn fail(summary: Summary, detail: []const u8) Summary {
    var failed = summary;
    failed.error_detail = detail;
    return failed;
}

fn readTable(bytes: []const u8, length: usize, count_offset: usize, offset_offset: usize, stride: usize, out: *Table) ?[]const u8 {
    const count_raw = readI32(bytes, count_offset) orelse return "IDST table count is truncated";
    const offset_raw = readI32(bytes, offset_offset) orelse return "IDST table offset is truncated";
    if (count_raw < 0) return "IDST table count is negative";
    const count: usize = @intCast(count_raw);
    const offset: usize = if (offset_raw < 0) return "IDST table offset is negative" else @intCast(offset_raw);
    if (count > 1_000_000) return "IDST table count exceeds the bounded validator limit";
    if (count != 0) {
        const byte_count = std.math.mul(usize, count, stride) catch return "IDST table byte length overflows";
        if (offset < main_header_bytes or !rangeFits(length, offset, byte_count)) return "IDST table escapes the declared file length";
    }
    out.* = .{ .count = count, .offset = offset };
    return null;
}

fn validateBones(bytes: []const u8, bones: Table, controllers: Table) ?[]const u8 {
    for (0..bones.count) |index| {
        const base = bones.offset + index * bone_stride;
        const parent = readI32(bytes, base + 32) orelse return "IDST bone record is truncated";
        if (parent < -1 or parent >= @as(i32, @intCast(bones.count)) or parent == @as(i32, @intCast(index))) {
            return "IDST bone parent reference is invalid or self-referential";
        }
        for (0..6) |channel| {
            const controller = readI32(bytes, base + 40 + channel * 4) orelse return "IDST bone controller array is truncated";
            if (controller < -1 or controller >= @as(i32, @intCast(controllers.count))) return "IDST bone references a missing controller";
        }
        if (!finiteFloats(bytes, base + 64, 12)) return "IDST bone values or scales contain a non-finite float";
    }
    return null;
}

fn validateControllers(bytes: []const u8, controllers: Table, bones: Table) ?[]const u8 {
    for (0..controllers.count) |index| {
        const base = controllers.offset + index * bone_controller_stride;
        const bone = readI32(bytes, base) orelse return "IDST bone-controller record is truncated";
        const controller_index = readI32(bytes, base + 20) orelse return "IDST bone-controller record is truncated";
        if (bone < -1 or bone >= @as(i32, @intCast(bones.count))) return "IDST bone controller references a missing bone";
        if (controller_index < 0 or controller_index > 4) return "IDST bone-controller user index is outside the engine range";
        if (!finiteFloats(bytes, base + 8, 2)) return "IDST bone-controller endpoints contain a non-finite float";
    }
    return null;
}

fn validateHitboxes(bytes: []const u8, hitboxes: Table, bones: Table) ?[]const u8 {
    for (0..hitboxes.count) |index| {
        const base = hitboxes.offset + index * hitbox_stride;
        const bone = readI32(bytes, base) orelse return "IDST hitbox record is truncated";
        if (bone < 0 or bone >= @as(i32, @intCast(bones.count))) return "IDST hitbox references a missing bone";
        if (!finiteFloats(bytes, base + 8, 6)) return "IDST hitbox bounds contain a non-finite float";
    }
    return null;
}

fn validateSequences(bytes: []const u8, length: usize, sequences: Table, groups: Table, bones: Table, summary: *Summary) ?[]const u8 {
    for (0..sequences.count) |index| {
        const base = sequences.offset + index * sequence_stride;
        const fps = readF32(bytes, base + 32) orelse return "IDST sequence record is truncated";
        const event_count = readI32(bytes, base + 48) orelse return "IDST sequence record is truncated";
        const event_offset = readI32(bytes, base + 52) orelse return "IDST sequence record is truncated";
        const frames = readI32(bytes, base + 56) orelse return "IDST sequence record is truncated";
        const pivot_count = readI32(bytes, base + 60) orelse return "IDST sequence record is truncated";
        const pivot_offset = readI32(bytes, base + 64) orelse return "IDST sequence record is truncated";
        const blends = readI32(bytes, base + 120) orelse return "IDST sequence record is truncated";
        const animation_offset = readI32(bytes, base + 124) orelse return "IDST sequence record is truncated";
        const group_index = readI32(bytes, base + 156) orelse return "IDST sequence record is truncated";
        const next_sequence = readI32(bytes, base + 172) orelse return "IDST sequence record is truncated";
        if (!std.math.isFinite(fps) or frames < 0 or blends < 0) return "IDST sequence timing, frame, or blend value is invalid";
        if (group_index < 0 or group_index >= @as(i32, @intCast(groups.count))) return "IDST sequence references a missing sequence group";
        if (next_sequence < -1 or next_sequence >= @as(i32, @intCast(sequences.count))) return "IDST sequence next-sequence reference is invalid";
        if (event_count < 0 or pivot_count < 0) return "IDST sequence event or pivot count is negative";
        if (event_count != 0) {
            const count: usize = @intCast(event_count);
            const offset: usize = if (event_offset < 0) return "IDST sequence event offset is negative" else @intCast(event_offset);
            const size = std.math.mul(usize, count, event_stride) catch return "IDST sequence event table size overflows";
            if (offset < main_header_bytes or !rangeFits(length, offset, size)) return "IDST sequence event table escapes the declared file";
            for (0..count) |event_index| {
                const event_base = offset + event_index * event_stride;
                const frame = readI32(bytes, event_base) orelse return "IDST sequence event is truncated";
                if (frame < 0 or frame > frames) return "IDST sequence event frame is outside its sequence";
            }
        }
        if (pivot_count != 0) {
            const count: usize = @intCast(pivot_count);
            const offset: usize = if (pivot_offset < 0) return "IDST sequence pivot offset is negative" else @intCast(pivot_offset);
            const size = std.math.mul(usize, count, pivot_stride) catch return "IDST sequence pivot table size overflows";
            if (offset < main_header_bytes or !rangeFits(length, offset, size)) return "IDST sequence pivot table escapes the declared file";
            for (0..count) |pivot_index| {
                const pivot_base = offset + pivot_index * pivot_stride;
                const start = readI32(bytes, pivot_base + 12) orelse return "IDST sequence pivot is truncated";
                const end = readI32(bytes, pivot_base + 16) orelse return "IDST sequence pivot is truncated";
                if (!finiteFloats(bytes, pivot_base, 3) or start < 0 or end < start or end > frames) return "IDST sequence pivot coordinates or frame range is invalid";
            }
        }
        if (!finiteFloats(bytes, base + 76, 12) or !finiteFloats(bytes, base + 136, 4)) return "IDST sequence movement, bounds, or blend parameters contain a non-finite float";

        if (group_index != 0) {
            summary.external_animation_sequences += 1;
            if (blends != 0 and bones.count != 0 and frames != 0 and animation_offset < @as(i32, @intCast(seq_header_bytes))) {
                return "IDST external animation descriptor offset precedes the sequence-group header";
            }
            continue;
        }
        if (blends == 0 or bones.count == 0 or frames == 0) continue;
        const descriptor_count = std.math.mul(usize, @intCast(blends), bones.count) catch return "IDST local animation descriptor count overflows";
        const descriptor_bytes = std.math.mul(usize, descriptor_count, 12) catch return "IDST local animation descriptor table overflows";
        if (animation_offset < @as(i32, @intCast(main_header_bytes))) return "IDST local animation descriptor offset precedes its header";
        const animation_start: usize = @intCast(animation_offset);
        if (!rangeFits(length, animation_start, descriptor_bytes)) return "IDST local animation descriptor table escapes the declared file";
        for (0..descriptor_count) |descriptor_index| {
            const descriptor = animation_start + descriptor_index * 12;
            for (0..6) |channel| {
                const relative = readU16(bytes, descriptor + channel * 2) orelse return "IDST local animation channel directory is truncated";
                if (relative == 0) continue;
                const data_start = std.math.add(usize, descriptor, relative) catch return "IDST local animation channel offset overflows";
                if (!validateAnimationRuns(bytes, length, data_start, @intCast(frames))) return "IDST local compressed animation channel is truncated or has invalid run counts";
            }
        }
    }
    return null;
}

/// Extracts bundle-relative IDSQ relationships from a structurally valid
/// IDST v10 image. GoldSrc stores sequence-group names relative to the game
/// root (for example `models\\scientist01.mdl`), while this audit scans
/// separate `valve` / `valve_hd` trees. The caller supplies that tree-relative
/// source path so this routine can produce a deterministic in-bundle target.
pub fn collectExternalReferences(allocator: std.mem.Allocator, source_path: []const u8, bytes: []const u8) !ExternalReferences {
    var groups: std.ArrayList(ExternalGroup) = .empty;
    var animations: std.ArrayList(ExternalAnimation) = .empty;
    if (inspect(bytes).error_detail != null or bytes.len < main_header_bytes or
        !std.mem.eql(u8, bytes[0..4], "IDST") or readI32(bytes, 4) != 10)
    {
        return .{ .groups = &.{}, .animations = &.{} };
    }

    const group_count_raw = readI32(bytes, 172) orelse return .{ .groups = &.{}, .animations = &.{} };
    const group_offset_raw = readI32(bytes, 176) orelse return .{ .groups = &.{}, .animations = &.{} };
    const sequence_count_raw = readI32(bytes, 164) orelse return .{ .groups = &.{}, .animations = &.{} };
    const sequence_offset_raw = readI32(bytes, 168) orelse return .{ .groups = &.{}, .animations = &.{} };
    const bone_count_raw = readI32(bytes, 140) orelse return .{ .groups = &.{}, .animations = &.{} };
    if (group_count_raw < 0 or group_offset_raw < 0 or sequence_count_raw < 0 or sequence_offset_raw < 0 or bone_count_raw < 0) {
        return error.InvalidExternalReferenceTable;
    }

    const root_end = std.mem.indexOfScalar(u8, source_path, '/') orelse return error.SourcePathHasNoGameRoot;
    if (root_end == 0) return error.SourcePathHasNoGameRoot;
    const root_name = source_path[0..root_end];
    const group_count: usize = @intCast(group_count_raw);
    const group_offset: usize = @intCast(group_offset_raw);
    const sequence_count: usize = @intCast(sequence_count_raw);
    const sequence_offset: usize = @intCast(sequence_offset_raw);
    const bone_count: usize = @intCast(bone_count_raw);
    const targets = try allocator.alloc([]const u8, group_count);
    @memset(targets, "");

    if (group_count > 1) {
        for (1..group_count) |group_index| {
            const record = group_offset + group_index * sequence_group_stride;
            const raw = bytes[record + 32 .. record + 96];
            const name_end = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
            const name = raw[0..name_end];
            const target = try makeGroupTarget(allocator, root_name, name);
            targets[group_index] = target;
            try groups.append(allocator, .{ .group_index = group_index, .target_path = target });
        }
    }

    for (0..sequence_count) |sequence_index| {
        const record = sequence_offset + sequence_index * sequence_stride;
        const frames_raw = readI32(bytes, record + 56) orelse return error.InvalidExternalSequenceRecord;
        const blends_raw = readI32(bytes, record + 120) orelse return error.InvalidExternalSequenceRecord;
        const animation_offset_raw = readI32(bytes, record + 124) orelse return error.InvalidExternalSequenceRecord;
        const group_index_raw = readI32(bytes, record + 156) orelse return error.InvalidExternalSequenceRecord;
        if (group_index_raw <= 0) continue;
        const group_index: usize = @intCast(group_index_raw);
        if (group_index >= targets.len or targets[group_index].len == 0 or frames_raw < 0 or blends_raw < 0 or animation_offset_raw < 0) {
            return error.InvalidExternalSequenceReference;
        }
        if (frames_raw == 0 or blends_raw == 0 or bone_count == 0) continue;
        const descriptor_count = try std.math.mul(usize, @intCast(blends_raw), bone_count);
        try animations.append(allocator, .{
            .group_index = group_index,
            .sequence_index = sequence_index,
            .target_path = targets[group_index],
            .animation_offset = @intCast(animation_offset_raw),
            .descriptor_count = descriptor_count,
            .frame_count = @intCast(frames_raw),
        });
    }
    return .{ .groups = try groups.toOwnedSlice(allocator), .animations = try animations.toOwnedSlice(allocator) };
}

/// Checks external sequence-group descriptor arrays and each compressed
/// animation channel using the parent IDST sequence's frame count.
pub fn validateExternalAnimation(bytes: []const u8, animation_offset: usize, descriptor_count: usize, frame_count: usize) ?[]const u8 {
    if (bytes.len < seq_header_bytes or !std.mem.eql(u8, bytes[0..4], "IDSQ") or readI32(bytes, 4) != 10) {
        return "external sequence-group file is not IDSQ version 10";
    }
    const declared_raw = readI32(bytes, 72) orelse return "external sequence-group declared length is truncated";
    if (declared_raw < @as(i32, @intCast(seq_header_bytes)) or @as(usize, @intCast(declared_raw)) > bytes.len) {
        return "external sequence-group declared length is outside the file";
    }
    const length: usize = @intCast(declared_raw);
    const descriptor_bytes = std.math.mul(usize, descriptor_count, 12) catch return "external animation descriptor table size overflows";
    if (frame_count == 0 or animation_offset < seq_header_bytes or !rangeFits(length, animation_offset, descriptor_bytes)) {
        return "external animation descriptor table escapes the sequence-group payload";
    }
    for (0..descriptor_count) |descriptor_index| {
        const descriptor = animation_offset + descriptor_index * 12;
        for (0..6) |channel| {
            const relative = readU16(bytes, descriptor + channel * 2) orelse return "external animation channel directory is truncated";
            if (relative == 0) continue;
            const data_start = std.math.add(usize, descriptor, relative) catch return "external animation channel offset overflows";
            if (!validateAnimationRuns(bytes, length, data_start, frame_count)) return "external compressed animation channel is truncated or has invalid run counts";
        }
    }
    return null;
}

fn makeGroupTarget(allocator: std.mem.Allocator, root_name: []const u8, group_name: []const u8) ![]const u8 {
    if (group_name.len == 0 or group_name[0] == '/' or std.mem.indexOfScalar(u8, group_name, ':') != null) return error.InvalidExternalSequenceGroupName;
    var normalized: std.ArrayList(u8) = .empty;
    for (group_name) |byte| try normalized.append(allocator, if (byte == '\\') '/' else byte);
    var components = std.mem.splitScalar(u8, normalized.items, '/');
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) {
            return error.InvalidExternalSequenceGroupName;
        }
    }
    const joined = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ root_name, normalized.items });
    return try std.ascii.allocLowerString(allocator, joined);
}

fn validateAnimationRuns(bytes: []const u8, length: usize, start: usize, frame_count: usize) bool {
    if (frame_count == 0 or start >= length) return false;
    var cursor = start;
    var output_frames: usize = 0;
    while (output_frames < frame_count) {
        if (!rangeFits(length, cursor, 2)) return false;
        const valid = bytes[cursor];
        const total = bytes[cursor + 1];
        cursor += 2;
        if (valid == 0 or total == 0 or valid > total) return false;
        const value_bytes = std.math.mul(usize, valid, 2) catch return false;
        if (!rangeFits(length, cursor, value_bytes)) return false;
        cursor += value_bytes;
        output_frames = std.math.add(usize, output_frames, total) catch return false;
    }
    return true;
}

fn validateTextures(bytes: []const u8, length: usize, textures: Table) ?[]const u8 {
    for (0..textures.count) |index| {
        const base = textures.offset + index * texture_stride;
        const width_raw = readI32(bytes, base + 68) orelse return "IDST texture record is truncated";
        const height_raw = readI32(bytes, base + 72) orelse return "IDST texture record is truncated";
        const pixel_offset_raw = readI32(bytes, base + 76) orelse return "IDST texture record is truncated";
        if (width_raw <= 0 or height_raw <= 0 or width_raw > 16384 or height_raw > 16384 or pixel_offset_raw < 0) {
            return "IDST embedded texture dimensions or data offset are invalid";
        }
        const pixel_count = std.math.mul(usize, @intCast(width_raw), @intCast(height_raw)) catch return "IDST embedded texture pixel count overflows";
        const total = std.math.add(usize, pixel_count, 768) catch return "IDST embedded texture palette range overflows";
        if (!rangeFits(length, @intCast(pixel_offset_raw), total)) return "IDST embedded texture pixels or 256-color palette escape the declared file";
    }
    return null;
}

fn validateSkins(bytes: []const u8, length: usize, bones: Table, textures: Table) ?[]const u8 {
    _ = bones;
    const skin_refs_raw = readI32(bytes, 192) orelse return "IDST skin-reference count is truncated";
    const families_raw = readI32(bytes, 196) orelse return "IDST skin-family count is truncated";
    const offset_raw = readI32(bytes, 200) orelse return "IDST skin-table offset is truncated";
    if (skin_refs_raw < 0 or families_raw < 0 or offset_raw < 0) return "IDST skin table has a negative count or offset";
    const entries = std.math.mul(usize, @intCast(skin_refs_raw), @intCast(families_raw)) catch return "IDST skin table entry count overflows";
    const bytes_count = std.math.mul(usize, entries, 2) catch return "IDST skin table byte size overflows";
    if (entries == 0) return null;
    const offset: usize = @intCast(offset_raw);
    if (offset < main_header_bytes or !rangeFits(length, offset, bytes_count)) return "IDST skin-family table escapes the declared file";
    for (0..entries) |index| {
        const texture_index = readI16(bytes, offset + index * 2) orelse return "IDST skin-family entry is truncated";
        if (texture_index < 0 or @as(usize, @intCast(texture_index)) >= textures.count) return "IDST skin-family entry references a missing texture";
    }
    return null;
}

fn validateBodyparts(bytes: []const u8, length: usize, bodyparts: Table, bones: Table, textures: Table, summary: *Summary) ?[]const u8 {
    for (0..bodyparts.count) |index| {
        const base = bodyparts.offset + index * bodypart_stride;
        const model_count = readI32(bytes, base + 64) orelse return "IDST body-part record is truncated";
        const model_base = readI32(bytes, base + 68) orelse return "IDST body-part record is truncated";
        const model_offset_raw = readI32(bytes, base + 72) orelse return "IDST body-part record is truncated";
        if (model_count < 0 or model_offset_raw < 0 or (model_count != 0 and model_base <= 0)) return "IDST body-part model count, offset, or selector base is invalid";
        const model_bytes = std.math.mul(usize, @intCast(model_count), model_stride) catch return "IDST body-part model array size overflows";
        const model_offset: usize = @intCast(model_offset_raw);
        if (model_count != 0 and (model_offset < main_header_bytes or !rangeFits(length, model_offset, model_bytes))) return "IDST body-part model array escapes the declared file";
        for (0..@as(usize, @intCast(model_count))) |model_index| {
            const model = model_offset + model_index * model_stride;
            if (validateModel(bytes, length, model, bones, textures, summary)) |detail| return detail;
        }
    }
    return null;
}

fn validateModel(bytes: []const u8, length: usize, base: usize, bones: Table, textures: Table, summary: *Summary) ?[]const u8 {
    const radius = readF32(bytes, base + 68) orelse return "IDST submodel record is truncated";
    if (!std.math.isFinite(radius)) return "IDST submodel bounding radius is non-finite";
    const mesh_count_raw = readI32(bytes, base + 72) orelse return "IDST submodel record is truncated";
    const mesh_offset_raw = readI32(bytes, base + 76) orelse return "IDST submodel record is truncated";
    const vertex_count_raw = readI32(bytes, base + 80) orelse return "IDST submodel record is truncated";
    const vertex_info_raw = readI32(bytes, base + 84) orelse return "IDST submodel record is truncated";
    const vertex_offset_raw = readI32(bytes, base + 88) orelse return "IDST submodel record is truncated";
    const normal_count_raw = readI32(bytes, base + 92) orelse return "IDST submodel record is truncated";
    const normal_info_raw = readI32(bytes, base + 96) orelse return "IDST submodel record is truncated";
    const normal_offset_raw = readI32(bytes, base + 100) orelse return "IDST submodel record is truncated";
    const deformation_count = readI32(bytes, base + 104) orelse return "IDST submodel record is truncated";
    const deformation_offset = readI32(bytes, base + 108) orelse return "IDST submodel record is truncated";
    if (mesh_count_raw < 0 or vertex_count_raw < 0 or normal_count_raw < 0 or deformation_count < 0 or
        mesh_offset_raw < 0 or vertex_info_raw < 0 or vertex_offset_raw < 0 or normal_info_raw < 0 or normal_offset_raw < 0 or deformation_offset < 0)
    {
        return "IDST submodel has a negative count or data offset";
    }
    const mesh_count: usize = @intCast(mesh_count_raw);
    const vertex_count: usize = @intCast(vertex_count_raw);
    const normal_count: usize = @intCast(normal_count_raw);
    const mesh_offset: usize = @intCast(mesh_offset_raw);
    const vertex_info: usize = @intCast(vertex_info_raw);
    const vertex_offset: usize = @intCast(vertex_offset_raw);
    const normal_info: usize = @intCast(normal_info_raw);
    const normal_offset: usize = @intCast(normal_offset_raw);
    if (mesh_count != 0 and (mesh_offset < main_header_bytes or !rangeFits(length, mesh_offset, tryMul(mesh_count, mesh_stride) orelse return "IDST mesh table size overflows"))) return "IDST mesh table escapes the declared file";
    if (vertex_count != 0) {
        if (vertex_info < main_header_bytes or !rangeFits(length, vertex_info, vertex_count)) return "IDST vertex-bone table escapes the declared file";
        const vertex_bytes = tryMul(vertex_count, 12) orelse return "IDST vertex-vector table size overflows";
        if (vertex_offset < main_header_bytes or !rangeFits(length, vertex_offset, vertex_bytes)) return "IDST vertex-vector table escapes the declared file";
        for (0..vertex_count) |i| {
            if (bones.count == 0 or bytes[vertex_info + i] >= bones.count) return "IDST vertex references a missing bone";
            if (!finiteFloats(bytes, vertex_offset + i * 12, 3)) return "IDST vertex contains a non-finite coordinate";
        }
    }
    if (normal_count != 0) {
        if (normal_info < main_header_bytes or !rangeFits(length, normal_info, normal_count)) return "IDST normal-bone table escapes the declared file";
        const normal_bytes = tryMul(normal_count, 12) orelse return "IDST normal-vector table size overflows";
        if (normal_offset < main_header_bytes or !rangeFits(length, normal_offset, normal_bytes)) return "IDST normal-vector table escapes the declared file";
        for (0..normal_count) |i| {
            if (bones.count == 0 or bytes[normal_info + i] >= bones.count) return "IDST normal references a missing bone";
            if (!finiteFloats(bytes, normal_offset + i * 12, 3)) return "IDST normal contains a non-finite coordinate";
        }
    }
    if (deformation_count != 0) {
        if (deformation_offset < main_header_bytes or @as(usize, @intCast(deformation_offset)) >= length) return "IDST deformation-group data begins outside the declared file";
        summary.opaque_deformation_groups += @intCast(deformation_count);
    }
    for (0..mesh_count) |mesh_index| {
        const mesh = mesh_offset + mesh_index * mesh_stride;
        if (validateMesh(bytes, length, mesh, vertex_count, normal_count, textures)) |detail| return detail;
    }
    return null;
}

fn validateMesh(bytes: []const u8, length: usize, base: usize, vertex_count: usize, normal_count: usize, textures: Table) ?[]const u8 {
    const triangle_count_raw = readI32(bytes, base) orelse return "IDST mesh record is truncated";
    const command_offset_raw = readI32(bytes, base + 4) orelse return "IDST mesh record is truncated";
    const skin_ref = readI32(bytes, base + 8) orelse return "IDST mesh record is truncated";
    const mesh_normal_count = readI32(bytes, base + 12) orelse return "IDST mesh record is truncated";
    const mesh_normal_start = readI32(bytes, base + 16) orelse return "IDST mesh record is truncated";
    if (triangle_count_raw < 0 or command_offset_raw < 0 or skin_ref < 0 or mesh_normal_count < 0 or mesh_normal_start < 0) return "IDST mesh has a negative count, skin reference, or command offset";
    if (textures.count != 0 and skin_ref >= @as(i32, @intCast(textures.count))) return "IDST mesh references a missing texture skin slot";
    const mesh_normal_end = std.math.add(i64, mesh_normal_start, mesh_normal_count) catch return "IDST mesh normal range overflows";
    if (mesh_normal_end > @as(i64, @intCast(normal_count))) return "IDST mesh normal range exceeds the submodel normal table";
    if (triangle_count_raw == 0) return null;

    var cursor: usize = @intCast(command_offset_raw);
    if (cursor < main_header_bytes or !rangeFits(length, cursor, 2)) return "IDST mesh triangle command stream begins outside the declared file";
    var triangle_total: usize = 0;
    while (true) {
        const command = readI16(bytes, cursor) orelse return "IDST mesh triangle command stream is truncated before its terminator";
        cursor += 2;
        if (command == 0) break;
        const vertices: usize = @intCast(if (command < 0) -@as(i32, command) else command);
        if (vertices < 3) return "IDST mesh strip/fan command contains fewer than three vertices";
        const vertex_records = tryMul(vertices, 8) orelse return "IDST mesh triangle vertex span overflows";
        if (!rangeFits(length, cursor, vertex_records)) return "IDST mesh triangle vertex records escape the declared file";
        for (0..vertices) |i| {
            const record = cursor + i * 8;
            const vertex = readI16(bytes, record) orelse return "IDST mesh triangle vertex record is truncated";
            const normal = readI16(bytes, record + 2) orelse return "IDST mesh triangle normal record is truncated";
            if (vertex < 0 or @as(usize, @intCast(vertex)) >= vertex_count) return "IDST mesh command references a missing submodel vertex";
            if (normal < 0 or @as(usize, @intCast(normal)) >= normal_count) return "IDST mesh command references a missing submodel normal";
        }
        triangle_total = std.math.add(usize, triangle_total, vertices - 2) catch return "IDST mesh triangle count overflows";
        cursor += vertex_records;
    }
    if (triangle_total != @as(usize, @intCast(triangle_count_raw))) return "IDST mesh command stream triangle total disagrees with its declared count";
    return null;
}

fn validateAttachments(bytes: []const u8, attachments: Table, bones: Table) ?[]const u8 {
    for (0..attachments.count) |index| {
        const base = attachments.offset + index * attachment_stride;
        const bone = readI32(bytes, base + 36) orelse return "IDST attachment record is truncated";
        if (bone < 0 or bone >= @as(i32, @intCast(bones.count))) return "IDST attachment references a missing bone";
        if (!finiteFloats(bytes, base + 40, 12)) return "IDST attachment transform contains a non-finite float";
    }
    return null;
}

fn validateTransitions(bytes: []const u8, length: usize) ?[]const u8 {
    const count_raw = readI32(bytes, 236) orelse return "IDST transition count is truncated";
    const offset_raw = readI32(bytes, 240) orelse return "IDST transition offset is truncated";
    if (count_raw < 0 or offset_raw < 0) return "IDST transition table has a negative count or offset";
    const count: usize = @intCast(count_raw);
    if (count == 0) return null;
    const size = std.math.mul(usize, count, count) catch return "IDST transition matrix size overflows";
    const offset: usize = @intCast(offset_raw);
    if (offset < main_header_bytes or !rangeFits(length, offset, size)) return "IDST transition matrix escapes the declared file";
    return null;
}

fn finiteFloats(bytes: []const u8, offset: usize, count: usize) bool {
    const byte_count = std.math.mul(usize, count, 4) catch return false;
    if (!rangeFits(bytes.len, offset, byte_count)) return false;
    for (0..count) |index| {
        const value = readF32(bytes, offset + index * 4) orelse return false;
        if (!std.math.isFinite(value)) return false;
    }
    return true;
}

fn tryMul(a: usize, b: usize) ?usize {
    return std.math.mul(usize, a, b) catch null;
}

fn rangeFits(total: usize, start: usize, count: usize) bool {
    return start <= total and count <= total - start;
}

fn readI16(bytes: []const u8, offset: usize) ?i16 {
    if (!rangeFits(bytes.len, offset, 2)) return null;
    return std.mem.readInt(i16, bytes[offset..][0..2], .little);
}

fn readU16(bytes: []const u8, offset: usize) ?u16 {
    if (!rangeFits(bytes.len, offset, 2)) return null;
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn readI32(bytes: []const u8, offset: usize) ?i32 {
    if (!rangeFits(bytes.len, offset, 4)) return null;
    return std.mem.readInt(i32, bytes[offset..][0..4], .little);
}

fn readU32(bytes: []const u8, offset: usize) ?u32 {
    if (!rangeFits(bytes.len, offset, 4)) return null;
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn readF32(bytes: []const u8, offset: usize) ?f32 {
    const bits = readU32(bytes, offset) orelse return null;
    return @bitCast(bits);
}

test "studio model rejects an invalid v10 body-part model array" {
    var bytes = [_]u8{0} ** main_header_bytes;
    @memcpy(bytes[0..4], "IDST");
    std.mem.writeInt(i32, bytes[4..8], 10, .little);
    std.mem.writeInt(i32, bytes[72..76], @intCast(main_header_bytes), .little);
    std.mem.writeInt(i32, bytes[204..208], 1, .little);
    std.mem.writeInt(i32, bytes[208..212], 244, .little);
    try std.testing.expectEqualStrings("IDST table escapes the declared file length", inspect(&bytes).error_detail.?);
}

test "sequence-group model validates its standalone header and length" {
    var bytes = [_]u8{0} ** seq_header_bytes;
    @memcpy(bytes[0..4], "IDSQ");
    std.mem.writeInt(i32, bytes[4..8], 10, .little);
    std.mem.writeInt(i32, bytes[72..76], @intCast(seq_header_bytes), .little);
    try std.testing.expect(inspect(&bytes).error_detail == null);
    std.mem.writeInt(i32, bytes[72..76], @intCast(seq_header_bytes + 1), .little);
    try std.testing.expect(inspect(&bytes).error_detail != null);
}

test "external sequence-group names resolve inside the model game root" {
    var bytes = [_]u8{0} ** 628;
    @memcpy(bytes[0..4], "IDST");
    std.mem.writeInt(i32, bytes[4..8], 10, .little);
    std.mem.writeInt(i32, bytes[72..76], @intCast(bytes.len), .little);
    std.mem.writeInt(i32, bytes[172..176], 2, .little);
    std.mem.writeInt(i32, bytes[176..180], 244, .little);
    std.mem.writeInt(i32, bytes[164..168], 1, .little);
    std.mem.writeInt(i32, bytes[168..172], 452, .little);
    @memcpy(bytes[380..402], "models\\scientist01.mdl");
    std.mem.writeInt(i32, bytes[452 + 156 ..][0..4], 1, .little);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const refs = try collectExternalReferences(arena.allocator(), "valve_hd/models/scientist.mdl", &bytes);
    try std.testing.expectEqual(@as(usize, 1), refs.groups.len);
    try std.testing.expectEqualStrings("valve_hd/models/scientist01.mdl", refs.groups[0].target_path);
    try std.testing.expectEqual(@as(usize, 1), refs.groups[0].group_index);
    try std.testing.expectEqual(@as(usize, 0), refs.animations.len);
}

test "external animation channels use bounded IDSQ declared length" {
    var bytes = [_]u8{0} ** 92;
    @memcpy(bytes[0..4], "IDSQ");
    std.mem.writeInt(i32, bytes[4..8], 10, .little);
    std.mem.writeInt(i32, bytes[72..76], @intCast(bytes.len), .little);
    // One descriptor, first channel points at a one-frame run at byte 88.
    std.mem.writeInt(u16, bytes[76..78], 12, .little);
    bytes[88] = 1;
    bytes[89] = 1;
    try std.testing.expect(validateExternalAnimation(&bytes, 76, 1, 1) == null);
    bytes[89] = 0;
    try std.testing.expectEqualStrings(
        "external compressed animation channel is truncated or has invalid run counts",
        validateExternalAnimation(&bytes, 76, 1, 1).?,
    );
    std.mem.writeInt(i32, bytes[72..76], 90, .little);
    try std.testing.expect(validateExternalAnimation(&bytes, 76, 1, 1) != null);
}

test "local animation run decoding requires bounded non-empty runs" {
    const valid = [_]u8{ 1, 2, 0, 0, 1, 1, 0, 0 };
    try std.testing.expect(validateAnimationRuns(&valid, valid.len, 0, 3));
    var invalid = valid;
    invalid[1] = 0;
    try std.testing.expect(!validateAnimationRuns(&invalid, invalid.len, 0, 3));
}

test "mesh command streams match declared triangle counts and indices" {
    var bytes = [_]u8{0} ** 272;
    std.mem.writeInt(i32, bytes[0..4], 1, .little);
    std.mem.writeInt(i32, bytes[4..8], 244, .little);
    std.mem.writeInt(i16, bytes[244..246], 3, .little);
    std.mem.writeInt(i16, bytes[246..248], 0, .little);
    std.mem.writeInt(i16, bytes[248..250], 0, .little);
    std.mem.writeInt(i16, bytes[254..256], 1, .little);
    std.mem.writeInt(i16, bytes[256..258], 1, .little);
    std.mem.writeInt(i16, bytes[262..264], 2, .little);
    std.mem.writeInt(i16, bytes[264..266], 2, .little);
    std.mem.writeInt(i16, bytes[270..272], 0, .little);
    try std.testing.expect(validateMesh(&bytes, bytes.len, 0, 3, 3, .{ .count = 0, .offset = 0 }) == null);
    std.mem.writeInt(i16, bytes[254..256], 3, .little);
    try std.testing.expectEqualStrings("IDST mesh command references a missing submodel vertex", validateMesh(&bytes, bytes.len, 0, 3, 3, .{ .count = 0, .offset = 0 }).?);
}
