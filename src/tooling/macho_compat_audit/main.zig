//! Offline, fail-closed compatibility audit for legacy i386 Mach-O apps.
//!
//! This tool inventories an app tree, parses every Mach-O image with Rosette's
//! i386 loader, disassembles executable sections with the vendored Capstone
//! decoder, and checks every decoded instruction against Rosette's production
//! raw x86 decoder. It never maps or executes the inspected image.

const std = @import("std");
const loader = @import("macho_i386_loader");
const x86_guest = @import("x86_guest");
const asset_formats = @import("asset_formats.zig");
const goldsrc_bsp = @import("goldsrc_bsp.zig");
const goldsrc_wad = @import("goldsrc_wad.zig");
const goldsrc_resources = @import("goldsrc_resources.zig");
const goldsrc_mdl = @import("goldsrc_mdl.zig");
const goldsrc_sprite_manifest = @import("goldsrc_sprite_manifest.zig");
const section_policy = @import("section_policy.zig");
const path_state = @import("path_state.zig");
const support_metrics = @import("support_metrics");
const capstone = @cImport({
    @cInclude("macho_compat_audit/capstone_shim.h");
});

const max_file_bytes: u64 = 512 * 1024 * 1024;
const max_code_section_bytes: usize = 256 * 1024 * 1024;
const max_directory_depth: usize = 96;
const max_files: usize = 300_000;
const max_reachable_instructions_per_image: u64 = 25_000_000;
const max_worklist_per_image: usize = 2_000_000;
const max_issue_examples: usize = 8;
const max_retained_sequence_group_bytes: usize = 128 * 1024 * 1024;

const Flow = enum(u8) {
    none = capstone.ROSETTE_FLOW_NONE,
    call = capstone.ROSETTE_FLOW_CALL,
    conditional_jump = capstone.ROSETTE_FLOW_CONDITIONAL_JUMP,
    unconditional_jump = capstone.ROSETTE_FLOW_UNCONDITIONAL_JUMP,
    ret = capstone.ROSETTE_FLOW_RETURN,
    stop = capstone.ROSETTE_FLOW_STOP,
};

const Instruction = capstone.struct_RosetteCapstoneInstruction;

const SupportMetric = support_metrics.Percentage;

const ImageSupportEvidence = struct {
    reachable_instruction_decoder_admission: SupportMetric = .{ .numerator = 0, .denominator = 0, .percent = null, .next_fifth_percent = null },
    indirect_control_flow_resolution: SupportMetric = .{ .numerator = 0, .denominator = 0, .percent = null, .next_fifth_percent = null },
};

const FileSupportEvidence = struct {
    status: []const u8,
    runtime_support_proven: bool = false,
    format_structure_validation: ?SupportMetric = null,
    cross_file_reference_collection: ?SupportMetric = null,
    reachable_instruction_decoder_admission: ?SupportMetric = null,
    indirect_control_flow_resolution: ?SupportMetric = null,
};

const SupportPercentages = struct {
    strict_title_static_surface: SupportMetric = .{ .numerator = 0, .denominator = 1, .percent = 0, .next_fifth_percent = 5 },
    reachable_instruction_decoder_admission: SupportMetric = .{ .numerator = 0, .denominator = 0, .percent = null, .next_fifth_percent = null },
    indirect_control_flow_resolution: SupportMetric = .{ .numerator = 0, .denominator = 0, .percent = null, .next_fifth_percent = null },
    non_macho_structural_validation: SupportMetric = .{ .numerator = 0, .denominator = 0, .percent = null, .next_fifth_percent = null },
    goldsrc_cross_file_reference_closure: SupportMetric = .{ .numerator = 0, .denominator = 0, .percent = null, .next_fifth_percent = null },
    tfc_goldsrc_reference_closure: SupportMetric = .{ .numerator = 0, .denominator = 0, .percent = null, .next_fifth_percent = null },
    tfc_sprite_rectangle_availability: SupportMetric = .{ .numerator = 0, .denominator = 0, .percent = null, .next_fifth_percent = null },
};

const Dependency = struct {
    name: []const u8,
    weak: bool,
    provider: []const u8 = "not-resolved",
};

const ImageReport = struct {
    index: usize,
    path: []const u8,
    sha256: []const u8,
    file_bytes: u64,
    file_kind: []const u8,
    entry_point: u32,
    sections: usize,
    function_start_count: usize = 0,
    independently_decoded_roots: u64 = 0,
    non_code_symbol_roots: u64 = 0,
    data_in_code_range_count: usize = 0,
    data_in_code_bytes: u64 = 0,
    unmapped_data_in_code_ranges: u64 = 0,
    known_data_sections_excluded: usize = 0,
    known_data_section_bytes_excluded: u64 = 0,
    function_start_roots_excluded_known_data: u64 = 0,
    dylib_id: ?[]const u8 = null,
    uuid: ?[]const u8 = null,
    dylinker_path: ?[]const u8 = null,
    rpaths: [][]const u8 = &.{},
    dyld_environment: [][]const u8 = &.{},
    code_signature: ?loader.LinkeditData = null,
    segment_split_info: ?loader.LinkeditData = null,
    source_version: ?u64 = null,
    min_os_version: ?u32 = null,
    sdk_version: ?u32 = null,
    build_platform: ?u32 = null,
    executable_bytes: u64 = 0,
    unclassified_executable_bytes: u64 = 0,
    decoded_instructions: u64 = 0,
    decoded_bytes: u64 = 0,
    capstone_invalid_bytes: u64 = 0,
    raw_supported_instructions: u64 = 0,
    raw_recognized_unimplemented: u64 = 0,
    raw_invalid_instructions: u64 = 0,
    raw_decode_errors: u64 = 0,
    decoder_length_disagreements: u64 = 0,
    reachable_instructions: u64 = 0,
    reachable_supported: u64 = 0,
    reachable_unsupported: u64 = 0,
    reachable_indirect_calls: u64 = 0,
    reachable_indirect_jumps: u64 = 0,
    statically_resolved_indirect_calls: u64 = 0,
    statically_resolved_indirect_jumps: u64 = 0,
    resolved_import_pointer_edges: u64 = 0,
    reachable_external_branches: u64 = 0,
    reachable_import_stub_edges: u64 = 0,
    reachable_stop_instructions: u64 = 0,
    proven_conditional_edges: u64 = 0,
    unresolved_roots: u64 = 0,
    unresolved_initializer_roots: u64 = 0,
    reachable_cap_hit: bool = false,
    support_evidence: ImageSupportEvidence = .{},
    unhandled_load_commands: []loader.UnhandledLoadCommand,
    dependencies: []Dependency,
    undefined_external_symbols: u64 = 0,
    local_symbol_resolutions: u64 = 0,
    unresolved_external_symbols: u64 = 0,
    dynamic_loader_imports: u64 = 0,
    parse_error: ?[]const u8 = null,
};

const SectionScan = struct {
    section_index: u32,
    name: []const u8,
    address: u32,
    bytes: []const u8,
    boundaries: []u8,
    data_mask: []u8,
    data_runs: []DataRun = &.{},
};

const DataRun = struct { start: usize, end: usize };

const IssueGroup = struct {
    image_index: usize,
    section_index: u32,
    category: []const u8,
    mnemonic: []const u8,
    reason: []const u8,
    occurrences: u64 = 0,
    examples: [max_issue_examples]u32 = [_]u32{0} ** max_issue_examples,
    example_count: u8 = 0,
};

const AssetGroup = struct {
    extension: []const u8,
    kind: []const u8,
    files: u64 = 0,
    bytes: u64 = 0,
    first_example: []const u8,
};

const GoldSrcGroupDependency = struct {
    model_path: []const u8,
    target_path: []const u8,
    group_index: usize,
};

const GoldSrcAnimationDependency = struct {
    model_path: []const u8,
    target_path: []const u8,
    group_index: usize,
    sequence_index: usize,
    animation_offset: usize,
    descriptor_count: usize,
    frame_count: usize,
};

const GoldSrcModelCandidate = struct {
    path: []const u8,
    magic: [4]u8,
    version: ?i32,
    idst_valid: bool = false,
    sequence_group_bytes: ?[]const u8 = null,
    retention_limited: bool = false,
};

const GoldSrcSequenceGroupFileEvidence = struct {
    path: []const u8,
    header_valid: bool = false,
    header_invalid: bool = false,
    animation_references: u64 = 0,
    animation_references_validated: u64 = 0,
};

const GoldSrcSpriteCandidate = struct {
    path: []const u8,
    structurally_valid: bool,
    width: u32 = 0,
    height: u32 = 0,
};

const GoldSrcSpriteManifestReference = struct {
    manifest_path: []const u8,
    line: usize,
    name: []const u8,
    resolution: u32,
    sprite: []const u8,
    x: u32,
    y: u32,
    width: u32,
    height: u32,
};

const GoldSrcCollectionIssue = struct {
    model_path: []const u8,
    detail: []const u8,
};

const GoldSrcManifestIssue = struct {
    manifest_path: []const u8,
    detail: []const u8,
};

const GoldSrcUiImageCandidate = struct {
    path: []const u8,
    structurally_valid: bool,
};

const GoldSrcUiImageReference = struct {
    source_path: []const u8,
    line: usize,
    value: []const u8,
};

const GoldSrcUiImageIssue = struct {
    source_path: []const u8,
    detail: []const u8,
};

const GoldSrcMapResources = struct {
    path: []const u8,
    collection_valid: bool,
    worldspawn_count: usize,
    wad_value: ?[]const u8,
    wad_conflict: bool,
    external_textures: []const goldsrc_bsp.ExternalTexture,
    entity_model_references: []const goldsrc_bsp.EntityModelReference,
};

const FileSymlinkAlias = struct {
    alias_path: []const u8,
    target_path: []const u8,
};

const FileInventoryEntry = struct {
    path: []const u8,
    size: u64,
    classification: []const u8,
    digest: ?[]const u8,
};

const Export = struct { name: []const u8 };
const Import = struct { image_index: usize, name: []const u8, description: u16 };

const Report = struct {
    schema_version: u32 = 20,
    analyzer: []const u8 = "Rosette Mach-O static compatibility audit",
    analysis_mode: []const u8 = "offline-only; no image mapping or execution",
    instruction_acceptance_definition: []const u8 = "raw_decoder executable status proves decode admission only; operation semantics, ABI effects, host API behavior, and environment-dependent paths are not inferred from it",
    root: []const u8,
    host_architecture: []const u8,
    verdict: []const u8 = "NOT_PROVEN",
    full_confidence_prediction: []const u8 = "BLOCKED",
    full_confidence_gate_passed: bool = false,
    support_percentages: SupportPercentages = .{},
    proven_conditional_edges: u64 = 0,
    gate_reasons: []const []const u8,
    files_seen: u64 = 0,
    inventory_entries: u64 = 0,
    special_entries: u64 = 0,
    total_input_bytes: u64 = 0,
    unreadable_files: u64 = 0,
    skipped_symlinks: u64 = 0,
    resolved_file_symlinks: u64 = 0,
    unknown_entries: u64 = 0,
    directory_depth_or_file_cap: bool = false,
    non_macho_files: u64 = 0,
    non_i386_macho_files: u64 = 0,
    malformed_macho_files: u64 = 0,
    opaque_non_macho_files: u64 = 0,
    opaque_non_macho_bytes: u64 = 0,
    structurally_valid_non_macho_files: u64 = 0,
    cross_file_validated_non_macho_files: u64 = 0,
    nonconforming_non_macho_files: u64 = 0,
    malformed_non_macho_files: u64 = 0,
    recognized_non_macho_code_files: u64 = 0,
    recognized_non_macho_format_files: u64 = 0,
    goldsrc_sequence_group_dependencies: u64 = 0,
    goldsrc_sequence_group_dependencies_resolved: u64 = 0,
    goldsrc_sequence_group_dependencies_unresolved: u64 = 0,
    goldsrc_external_animation_streams: u64 = 0,
    goldsrc_external_animation_streams_validated: u64 = 0,
    goldsrc_external_animation_streams_invalid: u64 = 0,
    goldsrc_sequence_group_retention_cap_hits: u64 = 0,
    goldsrc_sequence_group_collection_issues: u64 = 0,
    goldsrc_tfc_sequence_group_dependencies: u64 = 0,
    goldsrc_tfc_sequence_group_dependencies_resolved: u64 = 0,
    goldsrc_tfc_external_animation_streams: u64 = 0,
    goldsrc_tfc_external_animation_streams_validated: u64 = 0,
    goldsrc_worldspawn_wad_references: u64 = 0,
    goldsrc_worldspawn_wad_references_resolved: u64 = 0,
    goldsrc_worldspawn_wad_references_unresolved: u64 = 0,
    goldsrc_worldspawn_wad_references_ambiguous: u64 = 0,
    goldsrc_worldspawn_wad_conflicts: u64 = 0,
    goldsrc_external_bsp_textures: u64 = 0,
    goldsrc_external_bsp_textures_resolved: u64 = 0,
    goldsrc_external_bsp_textures_unresolved: u64 = 0,
    goldsrc_entity_model_references: u64 = 0,
    goldsrc_entity_model_references_resolved: u64 = 0,
    goldsrc_entity_model_references_unresolved: u64 = 0,
    goldsrc_entity_model_collection_issues: u64 = 0,
    goldsrc_tfc_worldspawn_wad_references: u64 = 0,
    goldsrc_tfc_worldspawn_wad_references_resolved: u64 = 0,
    goldsrc_tfc_external_bsp_textures: u64 = 0,
    goldsrc_tfc_external_bsp_textures_resolved: u64 = 0,
    goldsrc_tfc_entity_model_references: u64 = 0,
    goldsrc_tfc_entity_model_references_resolved: u64 = 0,
    goldsrc_sprite_manifest_entries: u64 = 0,
    goldsrc_sprite_manifest_entries_resolved: u64 = 0,
    goldsrc_sprite_manifest_entries_all_candidates_in_bounds: u64 = 0,
    goldsrc_sprite_manifest_entries_unresolved: u64 = 0,
    goldsrc_sprite_manifest_collection_issues: u64 = 0,
    goldsrc_tfc_sprite_manifest_entries: u64 = 0,
    goldsrc_tfc_sprite_manifest_entries_resolved: u64 = 0,
    goldsrc_tfc_sprite_manifest_entries_all_candidates_in_bounds: u64 = 0,
    goldsrc_tfc_sprite_manifest_entries_unresolved: u64 = 0,
    goldsrc_keyvalue_ui_image_references: u64 = 0,
    goldsrc_keyvalue_ui_image_references_resolved: u64 = 0,
    goldsrc_keyvalue_ui_image_references_unresolved: u64 = 0,
    goldsrc_keyvalue_ui_image_collection_issues: u64 = 0,
    goldsrc_tfc_keyvalue_ui_image_references: u64 = 0,
    goldsrc_tfc_keyvalue_ui_image_references_resolved: u64 = 0,
    goldsrc_tfc_keyvalue_ui_image_references_unresolved: u64 = 0,
    goldsrc_resource_collection_issues: u64 = 0,
    wave_assets: u64 = 0,
    wave_metadata_parsed: u64 = 0,
    wave_pcm_assets: u64 = 0,
    wave_non_pcm_assets: u64 = 0,
    wave_pcm_layout_valid: u64 = 0,
    wave_tfc_assets: u64 = 0,
    wave_tfc_pcm_assets: u64 = 0,
    wave_tfc_pcm_layout_valid: u64 = 0,
    wave_odd_padding_omissions: u64 = 0,
    wave_tfc_odd_padding_omissions: u64 = 0,
    unknown_non_macho_files: u64 = 0,
    over_bound_non_macho_files: u64 = 0,
    images: []const ImageReport,
    instruction_issues: []const IssueGroup,
    asset_groups: []const AssetGroup,
    exports_in_scan: u64,
    explanation: []const u8 = "Offline analysis can report whether the bounded static surface has known gaps, but it cannot establish 100% runtime confidence: dynamically selected code, external APIs, environment state, and end-to-end behavior are not fully decidable from a file snapshot. Only relative sibling-file symlinks to regular files are resolved; directory, absolute, nested, and chained symlinks remain fail-closed.",
};

const Context = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    images: std.ArrayList(ImageReport) = .empty,
    issues: std.ArrayList(IssueGroup) = .empty,
    assets: std.ArrayList(AssetGroup) = .empty,
    exports: std.ArrayList(Export) = .empty,
    imports: std.ArrayList(Import) = .empty,
    goldsrc_groups: std.ArrayList(GoldSrcGroupDependency) = .empty,
    goldsrc_animations: std.ArrayList(GoldSrcAnimationDependency) = .empty,
    goldsrc_models: std.ArrayList(GoldSrcModelCandidate) = .empty,
    goldsrc_sequence_group_files: std.ArrayList(GoldSrcSequenceGroupFileEvidence) = .empty,
    goldsrc_sprites: std.ArrayList(GoldSrcSpriteCandidate) = .empty,
    goldsrc_sprite_manifest_references: std.ArrayList(GoldSrcSpriteManifestReference) = .empty,
    goldsrc_sprite_manifest_issues: std.ArrayList(GoldSrcManifestIssue) = .empty,
    goldsrc_ui_image_candidates: std.ArrayList(GoldSrcUiImageCandidate) = .empty,
    goldsrc_ui_image_references: std.ArrayList(GoldSrcUiImageReference) = .empty,
    goldsrc_ui_image_issues: std.ArrayList(GoldSrcUiImageIssue) = .empty,
    goldsrc_collection_issues: std.ArrayList(GoldSrcCollectionIssue) = .empty,
    goldsrc_wads: std.ArrayList(goldsrc_resources.Archive) = .empty,
    goldsrc_map_resources: std.ArrayList(GoldSrcMapResources) = .empty,
    file_symlink_aliases: std.ArrayList(FileSymlinkAlias) = .empty,
    file_inventory_entries: std.ArrayList(FileInventoryEntry) = .empty,
    retained_sequence_group_bytes: usize = 0,
    report: Report,
    issue_writer: *std.Io.Writer,
    inventory_writer: *std.Io.Writer,
    control_writer: *std.Io.Writer,
    import_writer: *std.Io.Writer,
    load_command_writer: *std.Io.Writer,
    asset_format_writer: *std.Io.Writer,
    goldsrc_sequence_writer: *std.Io.Writer,
    goldsrc_texture_writer: *std.Io.Writer,
    goldsrc_entity_model_writer: *std.Io.Writer,
    goldsrc_sprite_manifest_writer: *std.Io.Writer,
    goldsrc_ui_image_writer: *std.Io.Writer,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3 or std.mem.eql(u8, args[1], "--help")) {
        std.debug.print(
            "usage: {s} <app-or-install-directory> <output-directory>\n" ++
                "Audits i386 Mach-O code and dependencies offline; it never launches the target.\n",
            .{args[0]},
        );
        if (args.len == 3) return;
        return error.InvalidArguments;
    }

    var output = try std.Io.Dir.cwd().createDirPathOpen(init.io, args[2], .{});
    defer output.close(init.io);
    var issue_file = try output.createFile(init.io, "unsupported-instructions.tsv", .{ .truncate = true });
    defer issue_file.close(init.io);
    var issue_buffer: [64 * 1024]u8 = undefined;
    var issue_writer_state = issue_file.writer(init.io, &issue_buffer);
    var inventory_file = try output.createFile(init.io, "file-inventory.jsonl", .{ .truncate = true });
    defer inventory_file.close(init.io);
    var inventory_buffer: [32 * 1024]u8 = undefined;
    var inventory_writer_state = inventory_file.writer(init.io, &inventory_buffer);
    var control_file = try output.createFile(init.io, "control-flow-issues.tsv", .{ .truncate = true });
    defer control_file.close(init.io);
    var control_buffer: [64 * 1024]u8 = undefined;
    var control_writer_state = control_file.writer(init.io, &control_buffer);
    var import_file = try output.createFile(init.io, "imports.tsv", .{ .truncate = true });
    defer import_file.close(init.io);
    var import_buffer: [32 * 1024]u8 = undefined;
    var import_writer_state = import_file.writer(init.io, &import_buffer);
    var load_file = try output.createFile(init.io, "unhandled-load-commands.tsv", .{ .truncate = true });
    defer load_file.close(init.io);
    var load_buffer: [16 * 1024]u8 = undefined;
    var load_writer_state = load_file.writer(init.io, &load_buffer);
    var asset_file = try output.createFile(init.io, "asset-format-findings.tsv", .{ .truncate = true });
    defer asset_file.close(init.io);
    var asset_buffer: [32 * 1024]u8 = undefined;
    var asset_writer_state = asset_file.writer(init.io, &asset_buffer);
    var goldsrc_file = try output.createFile(init.io, "goldsrc-sequence-groups.tsv", .{ .truncate = true });
    defer goldsrc_file.close(init.io);
    var goldsrc_buffer: [32 * 1024]u8 = undefined;
    var goldsrc_writer_state = goldsrc_file.writer(init.io, &goldsrc_buffer);
    var goldsrc_texture_file = try output.createFile(init.io, "goldsrc-texture-dependencies.tsv", .{ .truncate = true });
    defer goldsrc_texture_file.close(init.io);
    var goldsrc_texture_buffer: [32 * 1024]u8 = undefined;
    var goldsrc_texture_writer_state = goldsrc_texture_file.writer(init.io, &goldsrc_texture_buffer);
    var goldsrc_entity_model_file = try output.createFile(init.io, "goldsrc-entity-model-dependencies.tsv", .{ .truncate = true });
    defer goldsrc_entity_model_file.close(init.io);
    var goldsrc_entity_model_buffer: [32 * 1024]u8 = undefined;
    var goldsrc_entity_model_writer_state = goldsrc_entity_model_file.writer(init.io, &goldsrc_entity_model_buffer);
    var goldsrc_sprite_manifest_file = try output.createFile(init.io, "goldsrc-sprite-manifest-dependencies.tsv", .{ .truncate = true });
    defer goldsrc_sprite_manifest_file.close(init.io);
    var goldsrc_sprite_manifest_buffer: [32 * 1024]u8 = undefined;
    var goldsrc_sprite_manifest_writer_state = goldsrc_sprite_manifest_file.writer(init.io, &goldsrc_sprite_manifest_buffer);
    var goldsrc_ui_image_file = try output.createFile(init.io, "goldsrc-ui-image-dependencies.tsv", .{ .truncate = true });
    defer goldsrc_ui_image_file.close(init.io);
    var goldsrc_ui_image_buffer: [32 * 1024]u8 = undefined;
    var goldsrc_ui_image_writer_state = goldsrc_ui_image_file.writer(init.io, &goldsrc_ui_image_buffer);
    try control_writer_state.interface.writeAll("image\tsection\tissue\tsource\ttarget\tmnemonic\toperands\tbytes\treason\n");
    try import_writer_state.interface.writeAll("image\tsymbol\tn_desc\traw_library_ordinal\tdependency_candidate\tclassification\n");
    try load_writer_state.interface.writeAll("image\tcommand\tsize\n");
    try issue_writer_state.interface.writeAll("image\tsection\taddress\tcategory\tmnemonic\tbytes\treason\n");
    try asset_writer_state.interface.writeAll("path\tbytes\tformat\tstructure\tconsumer\tdetail\n");
    try goldsrc_writer_state.interface.writeAll("kind\tmodel\tgroup_index\tsequence_index\ttarget\tdescriptors\tframes\tstatus\tdetail\n");
    try goldsrc_texture_writer_state.interface.writeAll("kind\tmap\ttexture_index\ttexture\tlisted_wad\tcandidate_wad\tstatus\tdetail\n");
    try goldsrc_entity_model_writer_state.interface.writeAll("map\tentity_index\treference\tcandidate\tstatus\tdetail\n");
    try goldsrc_sprite_manifest_writer_state.interface.writeAll("manifest\tline\tname\tresolution\tsprite\trectangle\tcandidate\tstatus\tdetail\n");
    try goldsrc_ui_image_writer_state.interface.writeAll("resource_file\tline\treference\tcandidate\tstatus\tdetail\n");

    var context = Context{
        .io = init.io,
        .arena = arena,
        .report = .{
            .root = try arena.dupe(u8, args[1]),
            .host_architecture = @tagName(builtinArchitecture()),
            .gate_reasons = &.{},
            .images = &.{},
            .instruction_issues = &.{},
            .asset_groups = &.{},
            .exports_in_scan = 0,
        },
        .issue_writer = &issue_writer_state.interface,
        .inventory_writer = &inventory_writer_state.interface,
        .control_writer = &control_writer_state.interface,
        .import_writer = &import_writer_state.interface,
        .load_command_writer = &load_writer_state.interface,
        .asset_format_writer = &asset_writer_state.interface,
        .goldsrc_sequence_writer = &goldsrc_writer_state.interface,
        .goldsrc_texture_writer = &goldsrc_texture_writer_state.interface,
        .goldsrc_entity_model_writer = &goldsrc_entity_model_writer_state.interface,
        .goldsrc_sprite_manifest_writer = &goldsrc_sprite_manifest_writer_state.interface,
        .goldsrc_ui_image_writer = &goldsrc_ui_image_writer_state.interface,
    };

    var root = try std.Io.Dir.openDirAbsolute(init.io, args[1], .{ .iterate = true, .follow_symlinks = false });
    defer root.close(init.io);
    try walkDirectory(&context, &root, "", 0);

    try resolveGoldSrcSequenceGroups(&context);
    try resolveGoldSrcMapTextures(&context);
    try resolveGoldSrcEntityModelReferences(&context);
    try resolveGoldSrcSpriteManifestReferences(&context);
    try resolveGoldSrcUiImageReferences(&context);
    try resolveImports(&context);
    try writeLoadCommands(&context);
    try buildVerdict(&context);
    try flushFileInventory(&context);
    context.report.images = try context.images.toOwnedSlice(arena);
    context.report.instruction_issues = try context.issues.toOwnedSlice(arena);
    context.report.asset_groups = try context.assets.toOwnedSlice(arena);
    context.report.exports_in_scan = context.exports.items.len;

    const json = try std.json.Stringify.valueAlloc(arena, context.report, .{ .emit_null_optional_fields = false });
    try output.writeFile(init.io, .{ .sub_path = "report.json", .data = json });
    try writeMarkdown(&context, &output, init.io);
    try issue_writer_state.interface.flush();
    try inventory_writer_state.interface.flush();
    try control_writer_state.interface.flush();
    try import_writer_state.interface.flush();
    try load_writer_state.interface.flush();
    try asset_writer_state.interface.flush();
    try goldsrc_writer_state.interface.flush();
    try goldsrc_texture_writer_state.interface.flush();
    try goldsrc_entity_model_writer_state.interface.flush();
    try goldsrc_sprite_manifest_writer_state.interface.flush();
    try goldsrc_ui_image_writer_state.interface.flush();

    std.debug.print(
        "macho-static-audit: files={d} images={d} non_macho_files={d} supported={d}/{d} reachable={d}/{d} indirect={d} import_stub_edges={d} import_pointer_edges={d} verdict={s} full_confidence={s}\n",
        .{
            context.report.files_seen,
            context.report.images.len,
            context.report.opaque_non_macho_files,
            totalSupported(context.report.images),
            totalDecoded(context.report.images),
            totalReachableSupported(context.report.images),
            totalReachable(context.report.images),
            totalIndirect(context.report.images),
            totalImportStubEdges(context.report.images),
            totalImportPointerEdges(context.report.images),
            context.report.verdict,
            context.report.full_confidence_prediction,
        },
    );
    std.debug.print("macho-static-audit: reports={s}/report.md and report.json; no target was executed\n", .{args[2]});
}

fn builtinArchitecture() std.Target.Cpu.Arch {
    return @import("builtin").cpu.arch;
}

fn walkDirectory(ctx: *Context, dir: *std.Io.Dir, relative: []const u8, depth: usize) !void {
    if (depth > max_directory_depth or ctx.report.files_seen >= max_files) {
        ctx.report.directory_depth_or_file_cap = true;
        return;
    }
    var iterator = dir.iterate();
    while (try iterator.next(ctx.io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        const child_relative = if (relative.len == 0)
            try ctx.arena.dupe(u8, entry.name)
        else
            try std.fs.path.join(ctx.arena, &.{ relative, entry.name });
        switch (entry.kind) {
            .directory => {
                var child = dir.openDir(ctx.io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch {
                    ctx.report.unreadable_files += 1;
                    continue;
                };
                defer child.close(ctx.io);
                try walkDirectory(ctx, &child, child_relative, depth + 1);
            },
            .sym_link => {
                try inspectFileSymlink(ctx, dir, entry.name, child_relative);
            },
            .file => try inspectFile(ctx, dir, entry.name, child_relative),
            .unknown => {
                ctx.report.unknown_entries += 1;
                const stat = dir.statFile(ctx.io, entry.name, .{ .follow_symlinks = false }) catch {
                    ctx.report.unreadable_files += 1;
                    ctx.report.special_entries += 1;
                    try writeInventory(ctx, child_relative, 0, "unknown filesystem entry; metadata unavailable", null);
                    continue;
                };
                switch (stat.kind) {
                    .sym_link => {
                        try inspectFileSymlink(ctx, dir, entry.name, child_relative);
                    },
                    .directory => {
                        var child = dir.openDir(ctx.io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch {
                            ctx.report.unreadable_files += 1;
                            try writeInventory(ctx, child_relative, stat.size, "directory could not be opened", null);
                            continue;
                        };
                        defer child.close(ctx.io);
                        try walkDirectory(ctx, &child, child_relative, depth + 1);
                    },
                    .file => try inspectFile(ctx, dir, entry.name, child_relative),
                    else => {
                        ctx.report.unreadable_files += 1;
                        ctx.report.special_entries += 1;
                        try writeInventory(ctx, child_relative, stat.size, "special filesystem entry not analyzed", null);
                    },
                }
            },
            else => {
                ctx.report.unknown_entries += 1;
                ctx.report.special_entries += 1;
                try writeInventory(ctx, child_relative, 0, "special filesystem entry not analyzed", null);
            },
        }
        if (ctx.report.files_seen >= max_files) {
            ctx.report.directory_depth_or_file_cap = true;
            return;
        }
    }
}

/// Resolve only a direct sibling-file link. This covers ordinary app-bundle
/// aliases while refusing directory traversal, path escapes, chained links,
/// and any target that is not independently inventoried as a regular file.
fn inspectFileSymlink(ctx: *Context, dir: *std.Io.Dir, name: []const u8, relative: []const u8) !void {
    var link_buffer: [4096]u8 = undefined;
    const target_len = dir.readLink(ctx.io, name, &link_buffer) catch {
        ctx.report.skipped_symlinks += 1;
        try writeInventory(ctx, relative, 0, "symlink target could not be read", null);
        return;
    };
    const target_name = link_buffer[0..target_len];
    if (!isSafeSiblingName(target_name)) {
        ctx.report.skipped_symlinks += 1;
        try writeInventory(ctx, relative, 0, "symlink is not a safe relative sibling-file alias", null);
        return;
    }

    const target_stat = dir.statFile(ctx.io, target_name, .{ .follow_symlinks = false }) catch {
        ctx.report.skipped_symlinks += 1;
        try writeInventory(ctx, relative, 0, "symlink sibling target is missing or unreadable", null);
        return;
    };
    if (target_stat.kind != .file) {
        ctx.report.skipped_symlinks += 1;
        try writeInventory(ctx, relative, target_stat.size, "symlink sibling target is not a regular file", null);
        return;
    }

    const parent = std.fs.path.dirname(relative) orelse "";
    const target_path = if (parent.len == 0)
        try ctx.arena.dupe(u8, target_name)
    else
        try std.fs.path.join(ctx.arena, &.{ parent, target_name });
    try ctx.file_symlink_aliases.append(ctx.arena, .{
        .alias_path = try ctx.arena.dupe(u8, relative),
        .target_path = target_path,
    });
    ctx.report.resolved_file_symlinks += 1;
    const detail = try std.fmt.allocPrint(ctx.arena, "relative sibling-file symlink alias; target `{s}` is scanned as a regular file", .{target_path});
    try writeInventory(ctx, relative, target_stat.size, detail, null);
}

fn isSafeSiblingName(name: []const u8) bool {
    return name.len != 0 and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..") and
        std.mem.indexOfScalar(u8, name, '/') == null and std.mem.indexOfScalar(u8, name, '\\') == null and
        !std.fs.path.isAbsolute(name);
}

fn inspectFile(ctx: *Context, dir: *std.Io.Dir, name: []const u8, relative: []const u8) !void {
    ctx.report.files_seen += 1;
    const stat = dir.statFile(ctx.io, name, .{}) catch {
        ctx.report.unreadable_files += 1;
        try writeInventory(ctx, relative, 0, "file metadata unavailable", null);
        return;
    };
    ctx.report.total_input_bytes +|= stat.size;
    var file = dir.openFile(ctx.io, name, .{}) catch {
        ctx.report.unreadable_files += 1;
        try writeInventory(ctx, relative, stat.size, "file could not be opened", null);
        return;
    };
    defer file.close(ctx.io);
    var header: [16]u8 = [_]u8{0} ** 16;
    var reader = file.reader(ctx.io, &.{});
    const header_len = reader.interface.readSliceShort(&header) catch 0;
    if (header_len < 4) {
        ctx.report.non_macho_files += 1;
        try inspectNonMachO(ctx, dir, name, relative, stat.size, header[0..header_len]);
        return;
    }
    const header_slice = header[0..header_len];
    if (isMachOMagic(header_slice)) {
        if (stat.size > max_file_bytes) {
            ctx.report.malformed_macho_files += 1;
            try addAsset(ctx, relative, stat.size, extensionOf(name), "Mach-O exceeds bounded input limit");
            try writeInventory(ctx, relative, stat.size, "Mach-O over read bound", null);
            return;
        }
        const bytes = dir.readFileAlloc(ctx.io, name, std.heap.page_allocator, .limited(max_file_bytes)) catch {
            ctx.report.unreadable_files += 1;
            return;
        };
        defer std.heap.page_allocator.free(bytes);
        if (loader.selectI386Slice(bytes)) |slice| {
            const image_count_before = ctx.images.items.len;
            try scanMachO(ctx, relative, stat.size, slice);
            if (ctx.images.items.len > image_count_before) {
                try writeInventory(ctx, relative, stat.size, "i386 Mach-O analyzed", ctx.images.items[ctx.images.items.len - 1].sha256);
            } else {
                try writeInventory(ctx, relative, stat.size, "Mach-O parser rejected image", try hashFile(ctx, dir, name));
            }
        } else {
            ctx.report.non_i386_macho_files += 1;
            try addAsset(ctx, relative, stat.size, extensionOf(name), "Mach-O without a selectable i386 slice");
            try writeInventory(ctx, relative, stat.size, "Mach-O without i386 slice", try hashFile(ctx, dir, name));
        }
    } else {
        ctx.report.non_macho_files += 1;
        try inspectNonMachO(ctx, dir, name, relative, stat.size, header_slice);
    }
}

fn inspectNonMachO(
    ctx: *Context,
    dir: *std.Io.Dir,
    name: []const u8,
    relative: []const u8,
    file_size: u64,
    header: []const u8,
) !void {
    ctx.report.opaque_non_macho_files += 1;
    ctx.report.opaque_non_macho_bytes +|= file_size;

    if (file_size > max_file_bytes) {
        ctx.report.over_bound_non_macho_files += 1;
        ctx.report.unknown_non_macho_files += 1;
        const classification = "non-Mach-O input exceeds structural-audit byte bound";
        try addAsset(ctx, relative, file_size, extensionOf(name), classification);
        try writeAssetFormatFinding(ctx, relative, file_size, "over-bound", "not-read", "unverified", "input exceeds the configured per-file read limit");
        try writeInventory(ctx, relative, file_size, classification, null);
        try recordGoldSrcModel(ctx, relative, header, file_size);
        return;
    }

    const bytes = try dir.readFileAlloc(ctx.io, name, std.heap.page_allocator, .limited(max_file_bytes));
    defer std.heap.page_allocator.free(bytes);
    const digest = try hashBytes(ctx, bytes);
    const finding = asset_formats.inspect(relative, bytes);
    const code_bearing = isCodeBearingUnknown(header, name);
    var finding_detail = finding.detail;
    if (std.mem.eql(u8, finding.format, "RIFF/WAVE")) {
        ctx.report.wave_assets += 1;
        const is_tfc_asset = relative.len >= 4 and std.ascii.eqlIgnoreCase(relative[0..4], "tfc/");
        if (is_tfc_asset) ctx.report.wave_tfc_assets += 1;
        if (finding.wave_info) |wave| {
            ctx.report.wave_metadata_parsed += 1;
            if (wave.missing_odd_chunk_padding) {
                ctx.report.wave_odd_padding_omissions += 1;
                if (is_tfc_asset) ctx.report.wave_tfc_odd_padding_omissions += 1;
            }
            if (wave.format_tag == 1) {
                ctx.report.wave_pcm_assets += 1;
                if (wave.pcm_layout_valid) {
                    ctx.report.wave_pcm_layout_valid += 1;
                    if (is_tfc_asset) ctx.report.wave_tfc_pcm_layout_valid += 1;
                }
                if (is_tfc_asset) ctx.report.wave_tfc_pcm_assets += 1;
            } else {
                ctx.report.wave_non_pcm_assets += 1;
            }
            finding_detail = try std.fmt.allocPrint(
                ctx.arena,
                "RIFF/WAVE metadata: codec_tag=0x{X:0>4} channels={d} rate={d} average_bytes_per_second={d} block_align={d} bits_per_sample={d} fmt_bytes={d} data_bytes={d} pcm_layout_valid={} missing_odd_chunk_padding={}; audio decoding and Rosette playback remain unverified",
                .{ wave.format_tag, wave.channels, wave.samples_per_second, wave.average_bytes_per_second, wave.block_align, wave.bits_per_sample, wave.format_chunk_bytes, wave.data_bytes, wave.pcm_layout_valid, wave.missing_odd_chunk_padding },
            );
        }
    }
    if (std.mem.eql(u8, finding.format, "GoldSrc sprite")) {
        if (finding.sprite_info) |sprite| {
            finding_detail = try std.fmt.allocPrint(
                ctx.arena,
                "IDSP v2 metadata: canvas={d}x{d} frames={d}; structural validity does not prove GoldSrc sprite loading or rendering",
                .{ sprite.width, sprite.height, sprite.frame_count },
            );
        }
    }
    try recordGoldSrcModel(ctx, relative, bytes, file_size);
    try recordGoldSrcResourceFile(ctx, relative, bytes, finding);

    switch (finding.status) {
        .valid_structure => ctx.report.structurally_valid_non_macho_files += 1,
        .nonconforming_structure => ctx.report.nonconforming_non_macho_files += 1,
        .malformed_structure => ctx.report.malformed_non_macho_files += 1,
        .recognized_code_unanalyzed => ctx.report.recognized_non_macho_code_files += 1,
        .recognized_format_unvalidated => ctx.report.recognized_non_macho_format_files += 1,
        .unknown_format => ctx.report.unknown_non_macho_files += 1,
    }

    const structure_name = @tagName(finding.status);
    const consumer_status = if (code_bearing or finding.status == .recognized_code_unanalyzed)
        "code-not-analyzed"
    else
        "runtime-consumer-unverified";
    const classification = try std.fmt.allocPrint(
        ctx.arena,
        "{s}: {s}; {s}; {s}",
        .{ finding.format, structure_name, consumer_status, finding_detail },
    );
    try addAsset(ctx, relative, file_size, extensionOf(name), classification);
    try writeAssetFormatFinding(ctx, relative, file_size, finding.format, structure_name, consumer_status, finding_detail);
    try writeInventory(ctx, relative, file_size, classification, digest);
}

fn recordGoldSrcModel(ctx: *Context, path: []const u8, bytes: []const u8, file_size: u64) !void {
    if (!std.ascii.eqlIgnoreCase(extensionOf(path), ".mdl")) return;
    var magic = [_]u8{0} ** 4;
    if (bytes.len >= magic.len) @memcpy(magic[0..], bytes[0..magic.len]);
    const version: ?i32 = if (bytes.len >= 8) std.mem.readInt(i32, bytes[4..8][0..4], .little) else null;
    const normalized_path = try std.ascii.allocLowerString(ctx.arena, path);
    var candidate = GoldSrcModelCandidate{
        .path = normalized_path,
        .magic = magic,
        .version = version,
        .idst_valid = std.mem.eql(u8, magic[0..], "IDST") and version != null and version.? == 10 and goldsrc_mdl.inspect(bytes).error_detail == null,
    };

    if (std.mem.eql(u8, magic[0..], "IDSQ") and version != null and version.? == 10) {
        if (file_size <= @as(u64, max_retained_sequence_group_bytes) and
            file_size == @as(u64, @intCast(bytes.len)) and
            bytes.len <= max_retained_sequence_group_bytes -| ctx.retained_sequence_group_bytes)
        {
            candidate.sequence_group_bytes = try ctx.arena.dupe(u8, bytes);
            ctx.retained_sequence_group_bytes += bytes.len;
        } else {
            candidate.retention_limited = true;
        }
    }
    try ctx.goldsrc_models.append(ctx.arena, candidate);

    if (!std.mem.eql(u8, magic[0..], "IDST") or version == null or version.? != 10) return;
    if (goldsrc_mdl.inspect(bytes).error_detail != null) return;
    const references = goldsrc_mdl.collectExternalReferences(ctx.arena, path, bytes) catch |err| {
        try ctx.goldsrc_collection_issues.append(ctx.arena, .{
            .model_path = path,
            .detail = @errorName(err),
        });
        return;
    };
    for (references.groups) |group| {
        try ctx.goldsrc_groups.append(ctx.arena, .{
            .model_path = path,
            .target_path = group.target_path,
            .group_index = group.group_index,
        });
    }
    for (references.animations) |animation| {
        try ctx.goldsrc_animations.append(ctx.arena, .{
            .model_path = path,
            .target_path = animation.target_path,
            .group_index = animation.group_index,
            .sequence_index = animation.sequence_index,
            .animation_offset = animation.animation_offset,
            .descriptor_count = animation.descriptor_count,
            .frame_count = animation.frame_count,
        });
    }
}

fn recordGoldSrcResourceFile(
    ctx: *Context,
    path: []const u8,
    bytes: []const u8,
    finding: asset_formats.Finding,
) !void {
    if (std.ascii.eqlIgnoreCase(extensionOf(path), ".spr")) {
        const sprite_info = finding.sprite_info;
        const lower_path = try std.ascii.allocLowerString(ctx.arena, path);
        try ctx.goldsrc_sprites.append(ctx.arena, .{
            .path = lower_path,
            .structurally_valid = finding.status == .valid_structure and std.mem.eql(u8, finding.format, "GoldSrc sprite"),
            .width = if (sprite_info) |info| info.width else 0,
            .height = if (sprite_info) |info| info.height else 0,
        });
        try ctx.goldsrc_ui_image_candidates.append(ctx.arena, .{
            .path = lower_path,
            .structurally_valid = finding.status == .valid_structure and std.mem.eql(u8, finding.format, "GoldSrc sprite"),
        });
        return;
    }

    const extension = extensionOf(path);
    if (std.ascii.eqlIgnoreCase(extension, ".tga") or std.ascii.eqlIgnoreCase(extension, ".bmp") or std.ascii.eqlIgnoreCase(extension, ".lmp")) {
        try ctx.goldsrc_ui_image_candidates.append(ctx.arena, .{
            .path = try std.ascii.allocLowerString(ctx.arena, path),
            .structurally_valid = finding.status == .valid_structure,
        });
    }

    if (isGoldSrcSpriteManifestPath(path)) {
        const summary = try goldsrc_sprite_manifest.inspect(ctx.arena, bytes);
        const manifest_path = try ctx.arena.dupe(u8, path);
        if (summary.error_detail) |detail| {
            try ctx.goldsrc_sprite_manifest_issues.append(ctx.arena, .{
                .manifest_path = manifest_path,
                .detail = detail,
            });
        }
        for (summary.entries) |entry| {
            try ctx.goldsrc_sprite_manifest_references.append(ctx.arena, .{
                .manifest_path = manifest_path,
                .line = entry.line,
                .name = try ctx.arena.dupe(u8, entry.name),
                .resolution = entry.resolution,
                .sprite = try ctx.arena.dupe(u8, entry.sprite),
                .x = entry.x,
                .y = entry.y,
                .width = entry.width,
                .height = entry.height,
            });
        }
        return;
    }

    if (std.ascii.eqlIgnoreCase(extensionOf(path), ".wad")) {
        const summary = goldsrc_wad.inspect(bytes);
        const is_wad3 = bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "WAD3");
        const names = if (summary.error_detail == null and is_wad3)
            (try goldsrc_wad.collectMiptexNames(ctx.arena, bytes)) orelse &.{}
        else
            &.{};
        try ctx.goldsrc_wads.append(ctx.arena, .{
            .path = try std.ascii.allocLowerString(ctx.arena, path),
            .texture_names = names,
            .is_wad3 = is_wad3,
            .valid_container = summary.error_detail == null,
        });
        return;
    }

    if (std.ascii.eqlIgnoreCase(extensionOf(path), ".res")) {
        if (finding.status != .valid_structure or !std.mem.eql(u8, finding.format, "Valve KeyValues")) {
            try ctx.goldsrc_ui_image_issues.append(ctx.arena, .{
                .source_path = try ctx.arena.dupe(u8, path),
                .detail = "resource file is not a structurally valid KeyValues document",
            });
            return;
        }
        const pairs = asset_formats.collectKeyValuesForKey(ctx.arena, bytes, "image") catch |err| {
            try ctx.goldsrc_ui_image_issues.append(ctx.arena, .{
                .source_path = try ctx.arena.dupe(u8, path),
                .detail = try std.fmt.allocPrint(ctx.arena, "image-reference extraction failed closed: {s}", .{@errorName(err)}),
            });
            return;
        };
        for (pairs) |pair| {
            try ctx.goldsrc_ui_image_references.append(ctx.arena, .{
                .source_path = try ctx.arena.dupe(u8, path),
                .line = pair.line,
                .value = try ctx.arena.dupe(u8, pair.value),
            });
        }
        return;
    }

    if (!std.ascii.eqlIgnoreCase(extensionOf(path), ".bsp") or finding.status != .valid_structure) return;
    const refs = try goldsrc_bsp.collectResourceReferences(ctx.arena, bytes);
    if (refs) |references| {
        const model_references = try ctx.arena.alloc(goldsrc_bsp.EntityModelReference, references.entity_model_references.len);
        for (references.entity_model_references, 0..) |reference, index| {
            model_references[index] = .{
                .entity_index = reference.entity_index,
                .value = try ctx.arena.dupe(u8, reference.value),
            };
        }
        try ctx.goldsrc_map_resources.append(ctx.arena, .{
            .path = try ctx.arena.dupe(u8, path),
            .collection_valid = true,
            .worldspawn_count = references.worldspawn_count,
            .wad_value = if (references.worldspawn_wad_value) |value| try ctx.arena.dupe(u8, value) else null,
            .wad_conflict = references.worldspawn_wad_conflict,
            .external_textures = references.external_textures,
            .entity_model_references = model_references,
        });
    } else {
        try ctx.goldsrc_map_resources.append(ctx.arena, .{
            .path = try ctx.arena.dupe(u8, path),
            .collection_valid = false,
            .worldspawn_count = 0,
            .wad_value = null,
            .wad_conflict = false,
            .external_textures = &.{},
            .entity_model_references = &.{},
        });
    }
}

fn isGoldSrcSpriteManifestPath(path: []const u8) bool {
    if (!std.ascii.eqlIgnoreCase(extensionOf(path), ".txt")) return false;
    var has_sprites_directory = false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.ascii.eqlIgnoreCase(part, "sprites")) {
            has_sprites_directory = true;
            break;
        }
    }
    if (!has_sprites_directory) return false;
    const basename = goldsrc_resources.basename(path);
    return std.ascii.eqlIgnoreCase(basename, "hud.txt") or
        (basename.len >= 7 and std.ascii.eqlIgnoreCase(basename[0..7], "weapon_")) or
        (basename.len >= 10 and std.ascii.eqlIgnoreCase(basename[0..10], "tf_weapon_"));
}

fn resolveGoldSrcSequenceGroups(ctx: *Context) !void {
    for (ctx.goldsrc_collection_issues.items) |issue| {
        ctx.report.goldsrc_sequence_group_collection_issues += 1;
        try writeGoldSrcSequenceRow(ctx, "collection", issue.model_path, "-", "-", "-", "-", "-", "unresolved", issue.detail);
    }

    for (ctx.goldsrc_groups.items) |group| {
        const file_evidence = try sequenceGroupFileEvidence(ctx, group.target_path);
        ctx.report.goldsrc_sequence_group_dependencies += 1;
        const is_tfc_model = isTfcAssetPath(group.model_path);
        if (is_tfc_model) ctx.report.goldsrc_tfc_sequence_group_dependencies += 1;
        const candidate = findGoldSrcModel(ctx, group.target_path);
        var status: []const u8 = "unresolved";
        var detail: []const u8 = "referenced IDSQ file is absent from the inventoried regular files";
        if (candidate) |file| {
            if (!std.mem.eql(u8, file.magic[0..], "IDSQ") or file.version == null or file.version.? != 10) {
                detail = "referenced file is not an IDSQ v10 sequence group";
            } else if (file.sequence_group_bytes) |bytes| {
                const summary = goldsrc_mdl.inspect(bytes);
                if (summary.error_detail) |problem| {
                    detail = problem;
                } else if (!summary.is_sequence_group) {
                    detail = "referenced file does not have IDSQ sequence-group structure";
                } else {
                    status = "validated";
                    detail = "target path and IDSQ v10 header/declared length validate; animation streams are checked per parent sequence below";
                }
            } else if (file.retention_limited) {
                detail = "IDSQ v10 target was recognized but its bytes exceeded the bounded retention budget";
                ctx.report.goldsrc_sequence_group_retention_cap_hits += 1;
            } else {
                detail = "IDSQ v10 target was recognized but its bytes were not retained for cross-file validation";
            }
        }
        if (std.mem.eql(u8, status, "validated")) {
            file_evidence.header_valid = true;
            ctx.report.goldsrc_sequence_group_dependencies_resolved += 1;
            if (is_tfc_model) ctx.report.goldsrc_tfc_sequence_group_dependencies_resolved += 1;
        } else {
            file_evidence.header_invalid = true;
            ctx.report.goldsrc_sequence_group_dependencies_unresolved += 1;
        }
        try writeGoldSrcSequenceRow(
            ctx,
            "group",
            group.model_path,
            try std.fmt.allocPrint(ctx.arena, "{d}", .{group.group_index}),
            "-",
            group.target_path,
            "-",
            "-",
            status,
            detail,
        );
    }

    for (ctx.goldsrc_animations.items) |animation| {
        const file_evidence = try sequenceGroupFileEvidence(ctx, animation.target_path);
        file_evidence.animation_references += 1;
        ctx.report.goldsrc_external_animation_streams += 1;
        const is_tfc_model = isTfcAssetPath(animation.model_path);
        if (is_tfc_model) ctx.report.goldsrc_tfc_external_animation_streams += 1;
        const candidate = findGoldSrcModel(ctx, animation.target_path);
        var detail: []const u8 = "referenced IDSQ file is absent from the inventoried regular files";
        if (candidate) |file| {
            if (!std.mem.eql(u8, file.magic[0..], "IDSQ") or file.version == null or file.version.? != 10) {
                detail = "referenced file is not an IDSQ v10 sequence group";
            } else if (file.sequence_group_bytes) |bytes| {
                detail = goldsrc_mdl.validateExternalAnimation(
                    bytes,
                    animation.animation_offset,
                    animation.descriptor_count,
                    animation.frame_count,
                ) orelse "external animation descriptor array and compressed channel runs validate";
            } else if (file.retention_limited) {
                detail = "IDSQ v10 target bytes were not retained within the configured bound";
            } else {
                detail = "IDSQ v10 target bytes are unavailable for animation validation";
            }
        }
        const valid = std.mem.eql(u8, detail, "external animation descriptor array and compressed channel runs validate");
        if (valid) {
            file_evidence.animation_references_validated += 1;
            ctx.report.goldsrc_external_animation_streams_validated += 1;
            if (is_tfc_model) ctx.report.goldsrc_tfc_external_animation_streams_validated += 1;
        } else {
            ctx.report.goldsrc_external_animation_streams_invalid += 1;
        }
        try writeGoldSrcSequenceRow(
            ctx,
            "animation",
            animation.model_path,
            try std.fmt.allocPrint(ctx.arena, "{d}", .{animation.group_index}),
            try std.fmt.allocPrint(ctx.arena, "{d}", .{animation.sequence_index}),
            animation.target_path,
            try std.fmt.allocPrint(ctx.arena, "{d}", .{animation.descriptor_count}),
            try std.fmt.allocPrint(ctx.arena, "{d}", .{animation.frame_count}),
            if (valid) "validated" else "unresolved",
            detail,
        );
    }

    for (ctx.goldsrc_sequence_group_files.items) |file| {
        if (!file.header_valid or file.header_invalid or
            file.animation_references != file.animation_references_validated) continue;
        ctx.report.cross_file_validated_non_macho_files += 1;
    }
}

fn sequenceGroupFileEvidence(ctx: *Context, path: []const u8) !*GoldSrcSequenceGroupFileEvidence {
    for (ctx.goldsrc_sequence_group_files.items, 0..) |*file, index| {
        if (std.ascii.eqlIgnoreCase(file.path, path)) return &ctx.goldsrc_sequence_group_files.items[index];
    }
    try ctx.goldsrc_sequence_group_files.append(ctx.arena, .{ .path = path });
    return &ctx.goldsrc_sequence_group_files.items[ctx.goldsrc_sequence_group_files.items.len - 1];
}

fn isCrossFileSequenceGroupValidated(ctx: *const Context, path: []const u8) bool {
    for (ctx.goldsrc_sequence_group_files.items) |file| {
        if (!std.ascii.eqlIgnoreCase(file.path, path)) continue;
        return file.header_valid and !file.header_invalid and
            file.animation_references == file.animation_references_validated;
    }
    return false;
}

fn findGoldSrcModel(ctx: *Context, wanted_path: []const u8) ?GoldSrcModelCandidate {
    for (ctx.goldsrc_models.items) |candidate| {
        if (std.mem.eql(u8, candidate.path, wanted_path)) return candidate;
    }
    return null;
}

fn resolveGoldSrcMapTextures(ctx: *Context) !void {
    for (ctx.goldsrc_map_resources.items) |map| {
        const is_tfc_map = isTfcAssetPath(map.path);
        if (!map.collection_valid) {
            ctx.report.goldsrc_resource_collection_issues += 1;
            try writeGoldSrcTextureRow(
                ctx,
                "map-scan",
                map.path,
                "-",
                "-",
                "-",
                "-",
                "unresolved",
                "BSP was structurally accepted, but its WAD/texture resource references could not be collected safely",
            );
            continue;
        }

        if (map.wad_conflict) {
            ctx.report.goldsrc_worldspawn_wad_conflicts += 1;
            try writeGoldSrcTextureRow(
                ctx,
                "worldspawn-wad-list",
                map.path,
                "-",
                "-",
                map.wad_value orelse "-",
                "-",
                "conflicting",
                "multiple worldspawn WAD values disagree; the analyzer will not choose one",
            );
        }

        if (map.wad_value) |value| {
            var paths = std.mem.splitScalar(u8, value, ';');
            while (paths.next()) |raw_path| {
                const listed_path = std.mem.trim(u8, raw_path, " \t\r\n");
                if (listed_path.len == 0) continue;
                ctx.report.goldsrc_worldspawn_wad_references += 1;
                if (is_tfc_map) ctx.report.goldsrc_tfc_worldspawn_wad_references += 1;
                const lookup = goldsrc_resources.findArchive(ctx.goldsrc_wads.items, listed_path);
                const status: []const u8 = switch (lookup) {
                    .found => "resolved-candidate",
                    .missing => "missing",
                    .ambiguous => "ambiguous",
                    .found_wrong_format => "invalid-or-not-wad3",
                };
                const candidate_path: []const u8 = switch (lookup) {
                    .found, .found_wrong_format => |index| ctx.goldsrc_wads.items[index].path,
                    .missing, .ambiguous => "-",
                };
                const detail: []const u8 = switch (lookup) {
                    .found => "unique scanned WAD3 path-suffix or basename candidate; engine search order and runtime opening remain unverified",
                    .missing => "no scanned WAD file has this case-insensitive basename",
                    .ambiguous => "multiple scanned WAD files share this basename; the analyzer will not choose one",
                    .found_wrong_format => "matching filename exists, but its container is malformed or it is not a valid WAD3 archive",
                };
                if (std.mem.eql(u8, status, "resolved-candidate")) {
                    ctx.report.goldsrc_worldspawn_wad_references_resolved += 1;
                    if (is_tfc_map) ctx.report.goldsrc_tfc_worldspawn_wad_references_resolved += 1;
                } else {
                    ctx.report.goldsrc_worldspawn_wad_references_unresolved += 1;
                    if (std.mem.eql(u8, status, "ambiguous")) ctx.report.goldsrc_worldspawn_wad_references_ambiguous += 1;
                }
                try writeGoldSrcTextureRow(ctx, "worldspawn-wad", map.path, "-", "-", listed_path, candidate_path, status, detail);
            }
        }

        for (map.external_textures) |texture| {
            ctx.report.goldsrc_external_bsp_textures += 1;
            if (is_tfc_map) ctx.report.goldsrc_tfc_external_bsp_textures += 1;
            const name = goldsrc_resources.nameSlice(&texture.name);
            var match_path: ?[]const u8 = null;
            var has_wad_list = false;
            var had_unresolved_wad = false;
            const list_conflicted = map.wad_conflict;

            if (map.wad_value) |value| {
                var paths = std.mem.splitScalar(u8, value, ';');
                while (paths.next()) |raw_path| {
                    const listed_path = std.mem.trim(u8, raw_path, " \t\r\n");
                    if (listed_path.len == 0) continue;
                    has_wad_list = true;
                    switch (goldsrc_resources.findArchive(ctx.goldsrc_wads.items, listed_path)) {
                        .found => |archive_index| {
                            const archive = ctx.goldsrc_wads.items[archive_index];
                            if (goldsrc_resources.containsTexture(archive, texture.name)) match_path = archive.path;
                        },
                        .missing, .ambiguous, .found_wrong_format => had_unresolved_wad = true,
                    }
                }
            }

            const status: []const u8 = if (name.len == 0)
                "invalid-empty-texture-name"
            else if (list_conflicted)
                "unresolved-conflicting-wad-list"
            else if (match_path != null)
                "resolved-in-listed-wad-candidate"
            else if (!has_wad_list)
                "unresolved-no-worldspawn-wad-list"
            else if (had_unresolved_wad)
                "unresolved-wad-candidate"
            else
                "texture-not-found-in-listed-wads";
            const detail: []const u8 = if (match_path != null)
                "texture name occurs in a unique listed WAD3 candidate with an uncompressed structurally validated MIPTEX payload; pixel decoding, precedence, and runtime use remain unverified"
            else if (name.len == 0)
                "external BSP miptex header has an empty fixed-width name"
            else if (list_conflicted)
                "worldspawn WAD declarations disagree, so texture-source resolution is intentionally withheld"
            else if (!has_wad_list)
                "external texture has no non-empty worldspawn WAD path in the scanned map"
            else if (had_unresolved_wad)
                "one or more listed WAD paths are missing, ambiguous, malformed, or not WAD3; the texture source cannot be proven"
            else
                "no listed WAD3 directory candidate advertises this external texture name";
            if (std.mem.eql(u8, status, "resolved-in-listed-wad-candidate")) {
                ctx.report.goldsrc_external_bsp_textures_resolved += 1;
                if (is_tfc_map) ctx.report.goldsrc_tfc_external_bsp_textures_resolved += 1;
            } else {
                ctx.report.goldsrc_external_bsp_textures_unresolved += 1;
            }
            try writeGoldSrcTextureRow(
                ctx,
                "external-texture",
                map.path,
                try std.fmt.allocPrint(ctx.arena, "{d}", .{texture.texture_index}),
                name,
                map.wad_value orelse "-",
                match_path orelse "-",
                status,
                detail,
            );
        }
    }
}

const GoldSrcEntityAssetLookup = union(enum) {
    unsafe_path,
    unsupported_extension,
    missing,
    ambiguous,
    found_structural: []const u8,
    found_unvalidated: []const u8,
};

fn resolveGoldSrcEntityModelReferences(ctx: *Context) !void {
    for (ctx.goldsrc_map_resources.items) |map| {
        if (!map.collection_valid) {
            ctx.report.goldsrc_entity_model_collection_issues += 1;
            try writeGoldSrcEntityModelRow(ctx, map.path, "-", "-", "-", "unavailable", "BSP entity model references were not collected because the entity/resource structure could not be safely parsed");
            continue;
        }
        for (map.entity_model_references) |reference| {
            ctx.report.goldsrc_entity_model_references += 1;
            const is_tfc_map = isTfcAssetPath(map.path);
            if (is_tfc_map) ctx.report.goldsrc_tfc_entity_model_references += 1;
            const lookup = try findGoldSrcEntityAsset(ctx, reference.value);
            var candidate: []const u8 = "-";
            var status: []const u8 = undefined;
            var detail: []const u8 = undefined;
            switch (lookup) {
                .unsafe_path => {
                    status = "unsafe-path";
                    detail = "reference is absolute, empty, contains traversal, or contains unsupported path bytes";
                },
                .unsupported_extension => {
                    status = "unsupported-reference-kind";
                    detail = "entity model reference does not name a .mdl or .spr resource covered by this resolver";
                },
                .missing => {
                    status = "missing";
                    detail = "no inventoried GoldSrc model or sprite candidate has this relative-path suffix";
                },
                .ambiguous => {
                    status = "ambiguous";
                    detail = "multiple inventoried candidates match this path; engine search-path selection is not inferred";
                },
                .found_structural => |path| {
                    candidate = path;
                    status = "candidate-structure-valid";
                    detail = "unique candidate passes its bounded GoldSrc file-structure validator; runtime loader, search order, and render behavior remain unverified";
                },
                .found_unvalidated => |path| {
                    candidate = path;
                    status = "candidate-unvalidated";
                    detail = "candidate file exists but its GoldSrc structure is invalid, unsupported, or not fully validated";
                },
            }
            if (std.mem.eql(u8, status, "candidate-structure-valid")) {
                ctx.report.goldsrc_entity_model_references_resolved += 1;
                if (is_tfc_map) ctx.report.goldsrc_tfc_entity_model_references_resolved += 1;
            } else {
                ctx.report.goldsrc_entity_model_references_unresolved += 1;
            }
            try writeGoldSrcEntityModelRow(
                ctx,
                map.path,
                try std.fmt.allocPrint(ctx.arena, "{d}", .{reference.entity_index}),
                reference.value,
                candidate,
                status,
                detail,
            );
        }
    }
}

fn resolveGoldSrcSpriteManifestReferences(ctx: *Context) !void {
    for (ctx.goldsrc_sprite_manifest_issues.items) |issue| {
        ctx.report.goldsrc_sprite_manifest_collection_issues += 1;
        try writeGoldSrcSpriteManifestRow(
            ctx,
            issue.manifest_path,
            "-",
            "-",
            "-",
            "-",
            "-",
            "-",
            "invalid-manifest",
            issue.detail,
        );
    }

    for (ctx.goldsrc_sprite_manifest_references.items) |reference| {
        ctx.report.goldsrc_sprite_manifest_entries += 1;
        const is_tfc_manifest = isTfcAssetPath(reference.manifest_path);
        if (is_tfc_manifest) ctx.report.goldsrc_tfc_sprite_manifest_entries += 1;

        const sprite_path_has_root = reference.sprite.len >= 8 and std.ascii.eqlIgnoreCase(reference.sprite[0..8], "sprites/");
        const wanted = if (sprite_path_has_root)
            try ctx.arena.dupe(u8, reference.sprite)
        else
            try std.fmt.allocPrint(ctx.arena, "sprites/{s}.spr", .{reference.sprite});
        var candidate: ?GoldSrcSpriteCandidate = null;
        var candidate_count: usize = 0;
        var every_candidate_contains_rectangle = true;
        for (ctx.goldsrc_sprites.items) |sprite| {
            if (!goldsrc_resources.pathHasSuffix(sprite.path, wanted)) continue;
            candidate_count += 1;
            if (candidate == null) candidate = sprite;
            if (!sprite.structurally_valid or reference.x > sprite.width or reference.y > sprite.height or
                reference.width > sprite.width - reference.x or reference.height > sprite.height - reference.y)
                every_candidate_contains_rectangle = false;
        }

        var candidate_path: []const u8 = "-";
        var status: []const u8 = undefined;
        var detail: []const u8 = undefined;
        if (candidate_count > 1) {
            candidate_path = try std.fmt.allocPrint(ctx.arena, "{s} (+{d} candidates; see asset-format-findings.tsv)", .{ candidate.?.path, candidate_count - 1 });
            if (every_candidate_contains_rectangle) {
                status = "ambiguous-all-candidates-in-bounds";
                detail = "every matching sprite candidate is structurally valid and contains this rectangle, but active search-path selection is not inferred";
            } else {
                status = "ambiguous-candidates-not-all-validated";
                detail = "multiple sprite candidates match; at least one candidate is malformed, unvalidated, or too small for this rectangle, and active search-path selection is not inferred";
            }
        } else if (candidate) |sprite| {
            candidate_path = sprite.path;
            if (!sprite.structurally_valid) {
                status = "unvalidated-sprite";
                detail = "matching file exists, but its GoldSrc sprite structure is not validated";
            } else if (reference.x > sprite.width or reference.y > sprite.height or
                reference.width > sprite.width - reference.x or reference.height > sprite.height - reference.y)
            {
                status = "rectangle-out-of-bounds";
                detail = "manifest atlas rectangle exceeds the structurally validated IDSP canvas dimensions";
            } else {
                status = "resolved-rectangle-in-bounds";
                detail = "unique structurally validated IDSP candidate contains the declared atlas rectangle; mount order, manifest loading, scaling, and rendering remain unverified";
            }
        } else {
            status = "missing";
            detail = "no scanned GoldSrc sprite candidate matches the manifest's relative sprite resource path";
        }

        if (every_candidate_contains_rectangle and candidate_count != 0) {
            ctx.report.goldsrc_sprite_manifest_entries_all_candidates_in_bounds += 1;
            if (is_tfc_manifest) ctx.report.goldsrc_tfc_sprite_manifest_entries_all_candidates_in_bounds += 1;
        }
        if (std.mem.eql(u8, status, "resolved-rectangle-in-bounds")) {
            ctx.report.goldsrc_sprite_manifest_entries_resolved += 1;
            if (is_tfc_manifest) ctx.report.goldsrc_tfc_sprite_manifest_entries_resolved += 1;
        } else {
            ctx.report.goldsrc_sprite_manifest_entries_unresolved += 1;
            if (is_tfc_manifest) ctx.report.goldsrc_tfc_sprite_manifest_entries_unresolved += 1;
        }

        try writeGoldSrcSpriteManifestRow(
            ctx,
            reference.manifest_path,
            try std.fmt.allocPrint(ctx.arena, "{d}", .{reference.line}),
            reference.name,
            try std.fmt.allocPrint(ctx.arena, "{d}", .{reference.resolution}),
            reference.sprite,
            try std.fmt.allocPrint(ctx.arena, "{d},{d},{d},{d}", .{ reference.x, reference.y, reference.width, reference.height }),
            candidate_path,
            status,
            detail,
        );
    }
}

fn resolveGoldSrcUiImageReferences(ctx: *Context) !void {
    for (ctx.goldsrc_ui_image_issues.items) |issue| {
        ctx.report.goldsrc_keyvalue_ui_image_collection_issues += 1;
        try writeGoldSrcUiImageRow(ctx, issue.source_path, "-", "-", "-", "collection-issue", issue.detail);
    }

    for (ctx.goldsrc_ui_image_references.items) |reference| {
        ctx.report.goldsrc_keyvalue_ui_image_references += 1;
        const is_tfc_reference = isTfcAssetPath(reference.source_path);
        if (is_tfc_reference) ctx.report.goldsrc_tfc_keyvalue_ui_image_references += 1;

        const normalized = try goldsrc_resources.normalizeKeyValueResourcePath(ctx.arena, reference.value);
        var status: []const u8 = undefined;
        var detail: []const u8 = undefined;
        var candidate_text: []const u8 = "-";
        if (normalized == null) {
            status = "unsafe-path";
            detail = "image value is empty, absolute, contains traversal, or contains unsupported path bytes";
        } else {
            const wanted = normalized.?;
            const has_extension = extensionOf(wanted)[0] == '.';
            const extensions = if (has_extension) &[_][]const u8{""} else &[_][]const u8{ ".tga", ".bmp", ".lmp", ".spr" };
            var matches: std.ArrayList(GoldSrcUiImageCandidate) = .empty;
            for (extensions) |extension| {
                const candidate_path = if (extension.len == 0) wanted else try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ wanted, extension });
                for (ctx.goldsrc_ui_image_candidates.items) |candidate| {
                    if (goldsrc_resources.pathHasSuffix(candidate.path, candidate_path)) try matches.append(ctx.arena, candidate);
                }
            }

            if (matches.items.len == 0) {
                status = "missing";
                detail = "no inventoried .tga, .bmp, .lmp, or .spr candidate matches this KeyValues image path; declaration does not prove the resource is selected at runtime";
            } else {
                const first = matches.items[0];
                candidate_text = if (matches.items.len == 1)
                    first.path
                else
                    try std.fmt.allocPrint(ctx.arena, "{s} (+{d} candidates; see asset-format-findings.tsv)", .{ first.path, matches.items.len - 1 });

                var all_valid = true;
                for (matches.items) |candidate| all_valid = all_valid and candidate.structurally_valid;
                if (matches.items.len > 1) {
                    status = if (all_valid) "ambiguous-validated-candidates" else "ambiguous-candidates-not-all-validated";
                    detail = if (all_valid)
                        "multiple structurally validated files match; GoldSrc mount precedence and active variant are unknown"
                    else
                        "multiple files match and at least one lacks structural validation; mount precedence and active variant are unknown";
                } else if (!first.structurally_valid) {
                    status = "candidate-unvalidated";
                    detail = "matching resource exists but its format is not structurally validated by this audit";
                } else {
                    status = "candidate-structure-valid";
                    detail = "unique matching resource passes its bounded format validator; KeyValues consumer semantics, mount selection, runtime loading, and drawing remain unverified";
                }
            }
        }

        if (std.mem.eql(u8, status, "candidate-structure-valid")) {
            ctx.report.goldsrc_keyvalue_ui_image_references_resolved += 1;
            if (is_tfc_reference) ctx.report.goldsrc_tfc_keyvalue_ui_image_references_resolved += 1;
        } else {
            ctx.report.goldsrc_keyvalue_ui_image_references_unresolved += 1;
            if (is_tfc_reference) ctx.report.goldsrc_tfc_keyvalue_ui_image_references_unresolved += 1;
        }

        try writeGoldSrcUiImageRow(
            ctx,
            reference.source_path,
            if (reference.line == 0) "-" else try std.fmt.allocPrint(ctx.arena, "{d}", .{reference.line}),
            reference.value,
            candidate_text,
            status,
            detail,
        );
    }
}

fn writeGoldSrcUiImageRow(
    ctx: *Context,
    source_path: []const u8,
    line: []const u8,
    reference: []const u8,
    candidate: []const u8,
    status: []const u8,
    detail: []const u8,
) !void {
    const writer = ctx.goldsrc_ui_image_writer;
    for ([_][]const u8{ source_path, line, reference, candidate, status, detail }, 0..) |field, index| {
        if (index != 0) try writer.writeByte('\t');
        try writeTsvField(writer, field);
    }
    try writer.writeByte('\n');
}

fn writeGoldSrcSpriteManifestRow(
    ctx: *Context,
    manifest: []const u8,
    line: []const u8,
    name: []const u8,
    resolution: []const u8,
    sprite: []const u8,
    rectangle: []const u8,
    candidate: []const u8,
    status: []const u8,
    detail: []const u8,
) !void {
    const writer = ctx.goldsrc_sprite_manifest_writer;
    for ([_][]const u8{ manifest, line, name, resolution, sprite, rectangle, candidate, status, detail }, 0..) |field, index| {
        if (index != 0) try writer.writeByte('\t');
        try writeTsvField(writer, field);
    }
    try writer.writeByte('\n');
}

fn isTfcAssetPath(path: []const u8) bool {
    return path.len > 4 and std.ascii.eqlIgnoreCase(path[0..4], "tfc/");
}

fn findGoldSrcEntityAsset(ctx: *Context, raw_path: []const u8) !GoldSrcEntityAssetLookup {
    const wanted = try goldsrc_resources.normalizeEntityReferencePath(ctx.arena, raw_path) orelse return .unsafe_path;
    const extension = extensionOf(wanted);
    if (std.ascii.eqlIgnoreCase(extension, ".spr")) {
        var found: ?GoldSrcSpriteCandidate = null;
        for (ctx.goldsrc_sprites.items) |candidate| {
            if (!goldsrc_resources.pathHasSuffix(candidate.path, wanted)) continue;
            if (found != null) return .ambiguous;
            found = candidate;
        }
        const candidate = found orelse return .missing;
        return if (candidate.structurally_valid) .{ .found_structural = candidate.path } else .{ .found_unvalidated = candidate.path };
    }
    if (std.ascii.eqlIgnoreCase(extension, ".mdl")) {
        var found: ?GoldSrcModelCandidate = null;
        for (ctx.goldsrc_models.items) |candidate| {
            if (!goldsrc_resources.pathHasSuffix(candidate.path, wanted)) continue;
            if (found != null) return .ambiguous;
            found = candidate;
        }
        const candidate = found orelse return .missing;
        return if (candidate.idst_valid) .{ .found_structural = candidate.path } else .{ .found_unvalidated = candidate.path };
    }
    return .unsupported_extension;
}

fn writeGoldSrcTextureRow(
    ctx: *Context,
    kind: []const u8,
    map_path: []const u8,
    texture_index: []const u8,
    texture_name: []const u8,
    listed_wad: []const u8,
    candidate_wad: []const u8,
    status: []const u8,
    detail: []const u8,
) !void {
    const writer = ctx.goldsrc_texture_writer;
    for ([_][]const u8{ kind, map_path, texture_index, texture_name, listed_wad, candidate_wad, status, detail }, 0..) |field, index| {
        if (index != 0) try writer.writeByte('\t');
        try writeTsvField(writer, field);
    }
    try writer.writeByte('\n');
}

fn writeGoldSrcEntityModelRow(
    ctx: *Context,
    map_path: []const u8,
    entity_index: []const u8,
    reference: []const u8,
    candidate: []const u8,
    status: []const u8,
    detail: []const u8,
) !void {
    const writer = ctx.goldsrc_entity_model_writer;
    for ([_][]const u8{ map_path, entity_index, reference, candidate, status, detail }, 0..) |field, index| {
        if (index != 0) try writer.writeByte('\t');
        try writeTsvField(writer, field);
    }
    try writer.writeByte('\n');
}

fn writeGoldSrcSequenceRow(
    ctx: *Context,
    kind: []const u8,
    model: []const u8,
    group_index: []const u8,
    sequence_index: []const u8,
    target: []const u8,
    descriptors: []const u8,
    frames: []const u8,
    status: []const u8,
    detail: []const u8,
) !void {
    const writer = ctx.goldsrc_sequence_writer;
    for ([_][]const u8{ kind, model, group_index, sequence_index, target, descriptors, frames, status, detail }, 0..) |field, index| {
        if (index != 0) try writer.writeByte('\t');
        try writeTsvField(writer, field);
    }
    try writer.writeByte('\n');
}

fn hashBytes(ctx: *Context, bytes: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return try ctx.arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

fn writeAssetFormatFinding(
    ctx: *Context,
    path: []const u8,
    bytes: u64,
    format: []const u8,
    structure: []const u8,
    consumer: []const u8,
    detail: []const u8,
) !void {
    try writeTsvField(ctx.asset_format_writer, path);
    try ctx.asset_format_writer.print("\t{d}\t", .{bytes});
    try writeTsvField(ctx.asset_format_writer, format);
    try ctx.asset_format_writer.writeByte('\t');
    try writeTsvField(ctx.asset_format_writer, structure);
    try ctx.asset_format_writer.writeByte('\t');
    try writeTsvField(ctx.asset_format_writer, consumer);
    try ctx.asset_format_writer.writeByte('\t');
    try writeTsvField(ctx.asset_format_writer, detail);
    try ctx.asset_format_writer.writeByte('\n');
}

fn hashFile(ctx: *Context, dir: *std.Io.Dir, name: []const u8) !?[]const u8 {
    const bytes = dir.readFileAlloc(ctx.io, name, std.heap.page_allocator, .limited(max_file_bytes)) catch return null;
    defer std.heap.page_allocator.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return try ctx.arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

fn writeInventory(ctx: *Context, path: []const u8, size: u64, kind: []const u8, digest: ?[]const u8) !void {
    try ctx.file_inventory_entries.append(ctx.arena, .{
        .path = path,
        .size = size,
        .classification = kind,
        .digest = digest,
    });
}

fn flushFileInventory(ctx: *Context) !void {
    for (ctx.file_inventory_entries.items) |entry| {
        const evidence = inventorySupportEvidence(ctx, entry.path, entry.classification);
        const classification = if (isCrossFileSequenceGroupValidated(ctx, entry.path))
            "GoldSrc sequence group: cross_file_validated; all collected parent animation references validate; runtime loading and consumption remain unverified"
        else
            entry.classification;
        const line = try std.json.Stringify.valueAlloc(ctx.arena, .{
            .path = entry.path,
            .bytes = entry.size,
            .classification = classification,
            .sha256 = entry.digest,
            .support_evidence = evidence,
        }, .{ .emit_null_optional_fields = false });
        try ctx.inventory_writer.writeAll(line);
        try ctx.inventory_writer.writeByte('\n');
        ctx.report.inventory_entries += 1;
    }
}

fn inventorySupportEvidence(ctx: *const Context, path: []const u8, classification: []const u8) FileSupportEvidence {
    for (ctx.images.items) |image| {
        if (!std.mem.eql(u8, image.path, path)) continue;
        return .{
            .status = "partial-code-analysis",
            .reachable_instruction_decoder_admission = image.support_evidence.reachable_instruction_decoder_admission,
            .indirect_control_flow_resolution = image.support_evidence.indirect_control_flow_resolution,
        };
    }

    if (isGoldSrcSpriteManifestPath(path)) {
        for (ctx.goldsrc_sprite_manifest_issues.items) |issue| {
            if (!std.mem.eql(u8, issue.manifest_path, path)) continue;
            return .{
                .status = "sprite-manifest-invalid-prefix-retained",
                .format_structure_validation = support_metrics.calculate(0, 1),
                .cross_file_reference_collection = support_metrics.calculate(0, 1),
            };
        }
        return .{
            .status = "sprite-manifest-validated",
            .format_structure_validation = support_metrics.calculate(1, 1),
            .cross_file_reference_collection = support_metrics.calculate(1, 1),
        };
    }

    if (std.ascii.eqlIgnoreCase(extensionOf(path), ".res")) {
        for (ctx.goldsrc_ui_image_issues.items) |issue| {
            if (!std.ascii.eqlIgnoreCase(issue.source_path, path)) continue;
            return .{
                .status = "keyvalues-resource-invalid-or-unreadable",
                .format_structure_validation = support_metrics.calculate(0, 1),
                .cross_file_reference_collection = support_metrics.calculate(0, 1),
            };
        }
        return .{
            .status = "keyvalues-resource-validated",
            .format_structure_validation = support_metrics.calculate(1, 1),
            .cross_file_reference_collection = support_metrics.calculate(1, 1),
        };
    }

    if (std.ascii.eqlIgnoreCase(extensionOf(path), ".bsp")) {
        for (ctx.goldsrc_map_resources.items) |map| {
            if (!std.ascii.eqlIgnoreCase(map.path, path)) continue;
            return .{
                .status = if (map.collection_valid) "goldsrc-map-resources-collected" else "goldsrc-map-resource-collection-failed",
                .format_structure_validation = support_metrics.calculate(1, 1),
                .cross_file_reference_collection = support_metrics.calculate(@intFromBool(map.collection_valid), 1),
            };
        }
    }

    if (std.ascii.eqlIgnoreCase(extensionOf(path), ".spr")) {
        for (ctx.goldsrc_sprites.items) |sprite| {
            if (!std.ascii.eqlIgnoreCase(sprite.path, path)) continue;
            return .{
                .status = if (sprite.structurally_valid) "goldsrc-sprite-validated" else "goldsrc-sprite-invalid",
                .format_structure_validation = support_metrics.calculate(@intFromBool(sprite.structurally_valid), 1),
            };
        }
    }

    if (std.ascii.eqlIgnoreCase(extensionOf(path), ".mdl")) {
        if (isCrossFileSequenceGroupValidated(ctx, path)) {
            return .{
                .status = "goldsrc-sequence-group-cross-file-validated",
                .format_structure_validation = support_metrics.calculate(1, 1),
                .cross_file_reference_collection = support_metrics.calculate(1, 1),
            };
        }
        for (ctx.goldsrc_models.items) |model| {
            if (!std.ascii.eqlIgnoreCase(model.path, path)) continue;
            var model_valid = model.idst_valid;
            if (!model_valid) {
                if (model.sequence_group_bytes) |bytes| {
                    const summary = goldsrc_mdl.inspect(bytes);
                    model_valid = summary.error_detail == null and summary.is_sequence_group;
                }
            }
            var reference_collection_valid = true;
            for (ctx.goldsrc_collection_issues.items) |issue| {
                if (std.ascii.eqlIgnoreCase(issue.model_path, path)) reference_collection_valid = false;
            }
            return .{
                .status = if (model_valid) "goldsrc-model-structure-validated" else "goldsrc-model-structure-unvalidated",
                .format_structure_validation = support_metrics.calculate(@intFromBool(model_valid), 1),
                .cross_file_reference_collection = support_metrics.calculate(@intFromBool(reference_collection_valid), 1),
            };
        }
    }

    if (std.ascii.eqlIgnoreCase(extensionOf(path), ".wad")) {
        for (ctx.goldsrc_wads.items) |wad| {
            if (!std.ascii.eqlIgnoreCase(wad.path, path)) continue;
            return .{
                .status = if (wad.valid_container) "wad-container-validated" else "wad-container-invalid",
                .format_structure_validation = support_metrics.calculate(@intFromBool(wad.valid_container), 1),
            };
        }
    }

    if (std.mem.indexOf(u8, classification, ": valid_structure;") != null) {
        return .{
            .status = "partial-format-analysis",
            .format_structure_validation = support_metrics.calculate(1, 1),
        };
    }
    if (std.mem.indexOf(u8, classification, ": nonconforming_structure;") != null or
        std.mem.indexOf(u8, classification, ": malformed_structure;") != null or
        std.mem.indexOf(u8, classification, ": recognized_format_unvalidated;") != null)
    {
        return .{
            .status = "format-check-failed-or-incomplete",
            .format_structure_validation = support_metrics.calculate(0, 1),
        };
    }
    if (std.mem.indexOf(u8, classification, "recognized_code_unanalyzed") != null or
        std.mem.indexOf(u8, classification, "code-not-analyzed") != null)
    {
        return .{ .status = "code-recognized-but-not-analyzed" };
    }
    return .{ .status = "unassessed-or-no-specific-contract" };
}

fn isMachOMagic(bytes: []const u8) bool {
    if (bytes.len < 4) return false;
    const value = std.mem.readInt(u32, bytes[0..4], .little);
    return value == 0xfeedface or value == 0xcefaedfe or value == 0xfeedfacf or
        value == 0xcffaedfe or value == 0xbebafeca or value == 0xcafebabe or
        value == 0xbfbafeca or value == 0xcafebabf;
}

fn isCodeBearingUnknown(header: []const u8, name: []const u8) bool {
    if (header.len >= 2 and header[0] == 'M' and header[1] == 'Z') return true;
    const ext = extensionOf(name);
    return std.mem.eql(u8, ext, ".exe") or std.mem.eql(u8, ext, ".dll") or
        std.mem.eql(u8, ext, ".so") or std.mem.eql(u8, ext, ".dylib") or
        std.mem.eql(u8, ext, ".sh");
}

fn extensionOf(name: []const u8) []const u8 {
    const extension = std.fs.path.extension(name);
    return if (extension.len == 0) "[no-extension]" else extension;
}

fn addAsset(ctx: *Context, path: []const u8, size: u64, extension: []const u8, kind: []const u8) !void {
    for (ctx.assets.items) |*asset| {
        if (std.mem.eql(u8, asset.extension, extension) and std.mem.eql(u8, asset.kind, kind)) {
            asset.files += 1;
            asset.bytes +|= size;
            return;
        }
    }
    try ctx.assets.append(ctx.arena, .{
        .extension = try ctx.arena.dupe(u8, extension),
        .kind = kind,
        .files = 1,
        .bytes = size,
        .first_example = try ctx.arena.dupe(u8, path),
    });
}

fn scanMachO(ctx: *Context, path: []const u8, file_bytes: u64, slice: []const u8) !void {
    var image = loader.parse(std.heap.page_allocator, slice) catch |err| {
        ctx.report.malformed_macho_files += 1;
        try addAsset(ctx, path, file_bytes, extensionOf(path), try std.fmt.allocPrint(ctx.arena, "Mach-O parser rejected image: {s}", .{@errorName(err)}));
        return;
    };
    defer image.deinit();

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(slice, &digest, .{});
    const hex = try ctx.arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
    const image_index = ctx.images.items.len;
    var report = ImageReport{
        .index = image_index,
        .path = try ctx.arena.dupe(u8, path),
        .sha256 = hex,
        .file_bytes = file_bytes,
        .file_kind = if (image.file_type == loader.mh_execute) "i386-executable" else if (image.file_type == loader.mh_bundle) "i386-bundle" else "i386-dylib",
        .entry_point = image.entry_point,
        .sections = image.sections.len,
        .function_start_count = image.function_starts.len,
        .data_in_code_range_count = image.data_in_code.len,
        .dylib_id = if (image.dylib_id) |name| try ctx.arena.dupe(u8, name) else null,
        .uuid = if (image.uuid) |id| try ctx.arena.dupe(u8, &std.fmt.bytesToHex(id, .lower)) else null,
        .dylinker_path = if (image.dylinker_path) |linker_path| try ctx.arena.dupe(u8, linker_path) else null,
        .rpaths = try duplicateStrings(ctx.arena, image.rpaths),
        .dyld_environment = try duplicateStrings(ctx.arena, image.dyld_environment),
        .code_signature = image.code_signature,
        .segment_split_info = image.segment_split_info,
        .source_version = image.source_version,
        .min_os_version = image.min_os_version,
        .sdk_version = image.sdk_version,
        .build_platform = image.build_platform,
        .unhandled_load_commands = try ctx.arena.dupe(loader.UnhandledLoadCommand, image.unhandled_load_commands),
        .dependencies = &.{},
    };

    var dependencies: std.ArrayList(Dependency) = .empty;
    for (image.dylibs) |dylib| {
        try dependencies.append(ctx.arena, .{ .name = try ctx.arena.dupe(u8, dylib.name), .weak = dylib.weak });
    }
    report.dependencies = try dependencies.toOwnedSlice(ctx.arena);

    for (image.symbols) |symbol| {
        if (symbol.isUndefinedExternal()) {
            report.undefined_external_symbols += 1;
            try ctx.imports.append(ctx.arena, .{
                .image_index = image_index,
                .name = try ctx.arena.dupe(u8, symbol.name),
                .description = symbol.description,
            });
            if (std.mem.indexOf(u8, symbol.name, "dlopen") != null or
                std.mem.indexOf(u8, symbol.name, "dlsym") != null or
                std.mem.indexOf(u8, symbol.name, "NSCreateObjectFileImage") != null)
            {
                report.dynamic_loader_imports += 1;
            }
        } else if (symbol.kind & loader.n_stab == 0 and symbol.kind & loader.n_type == 0x0E and
            symbol.kind & loader.n_ext != 0 and symbol.kind & loader.n_pext == 0)
        {
            try ctx.exports.append(ctx.arena, .{ .name = try ctx.arena.dupe(u8, symbol.name) });
        }
    }

    var section_scans: std.ArrayList(SectionScan) = .empty;
    defer {
        for (section_scans.items) |section| {
            std.heap.page_allocator.free(section.boundaries);
            std.heap.page_allocator.free(section.data_mask);
            std.heap.page_allocator.free(section.data_runs);
        }
        section_scans.deinit(std.heap.page_allocator);
    }

    const decoder = capstone.rosette_capstone_open() orelse return error.CapstoneInitFailed;
    defer capstone.rosette_capstone_close(decoder);

    for (image.sections, 0..) |section, section_index| {
        const segment = findSegment(image.segments, section.segment_name) orelse continue;
        if (segment.initprot & 4 == 0 or section.size == 0) continue;
        if (section_policy.isKnownDataSection(section.name)) {
            report.known_data_sections_excluded += 1;
            report.known_data_section_bytes_excluded +|= section.size;
            continue;
        }
        const looks_like_code = section_policy.isInstructionSection(section.name, section.flags);
        if (!looks_like_code) {
            report.unclassified_executable_bytes +|= section.size;
            report.executable_bytes +|= section.size;
            continue;
        }
        report.executable_bytes +|= section.size;
        const bytes = image.fileRange(section.offset, section.size) orelse {
            report.unclassified_executable_bytes +|= section.size;
            try recordIssue(ctx, image_index, @intCast(section_index + 1), "file-range-invalid", section.name, "executable section is not fully backed by file bytes", section.addr, &.{}, 0);
            continue;
        };
        if (bytes.len > max_code_section_bytes) {
            report.unclassified_executable_bytes +|= bytes.len;
            try recordIssue(ctx, image_index, @intCast(section_index + 1), "section-cap", section.name, "executable section exceeds configured analysis bound", section.addr, &.{}, 0);
            continue;
        }
        const boundary = try std.heap.page_allocator.alloc(u8, bytes.len);
        @memset(boundary, 0);
        const data_mask = try std.heap.page_allocator.alloc(u8, bytes.len);
        @memset(data_mask, 0);
        try section_scans.append(std.heap.page_allocator, .{
            .section_index = @intCast(section_index + 1),
            .name = section.name,
            .address = section.addr,
            .bytes = bytes,
            .boundaries = boundary,
            .data_mask = data_mask,
        });
        const scan = &section_scans.items[section_scans.items.len - 1];
        for (image.data_in_code) |range| {
            const section_start: u64 = section.offset;
            const section_end = section_start + section.size;
            const range_start: u64 = range.file_offset;
            const range_end = range_start + range.length;
            const overlap_start = @max(section_start, range_start);
            const overlap_end = @min(section_end, range_end);
            if (overlap_start >= overlap_end) continue;
            const mask_start: usize = @intCast(overlap_start - section_start);
            const mask_end: usize = @intCast(overlap_end - section_start);
            for (scan.data_mask[mask_start..mask_end]) |*mark| {
                if (mark.* == 0) report.data_in_code_bytes += 1;
                mark.* = 1;
            }
        }
        scan.data_runs = try buildDataRuns(scan.data_mask);
        try linearScan(ctx, &report, decoder, scan);
    }

    for (image.data_in_code) |range| {
        var mapped = false;
        for (image.sections) |section| {
            const start: u64 = section.offset;
            const end = start + section.size;
            const range_start: u64 = range.file_offset;
            const range_end = range_start + range.length;
            if (range_start >= start and range_end <= end) {
                mapped = true;
                break;
            }
        }
        if (!mapped) {
            report.unmapped_data_in_code_ranges += 1;
            const reason = try std.fmt.allocPrint(ctx.arena, "LC_DATA_IN_CODE file offset 0x{X:0>8}, length={d}, kind={d} did not map wholly into one section", .{ range.file_offset, range.length, range.kind });
            try recordIssue(ctx, image_index, 0, "data-in-code-range-unmapped", "data-in-code", reason, range.file_offset, &.{}, 0);
        }
    }

    try traceReachable(ctx, &report, image, decoder, section_scans.items);
    report.unhandled_load_commands = try ctx.arena.dupe(loader.UnhandledLoadCommand, image.unhandled_load_commands);
    const indirect_edges = report.reachable_indirect_calls + report.reachable_indirect_jumps +
        report.statically_resolved_indirect_calls + report.statically_resolved_indirect_jumps;
    report.support_evidence = .{
        .reachable_instruction_decoder_admission = support_metrics.calculate(report.reachable_supported, report.reachable_instructions),
        .indirect_control_flow_resolution = support_metrics.calculate(
            report.statically_resolved_indirect_calls + report.statically_resolved_indirect_jumps,
            indirect_edges,
        ),
    };
    try ctx.images.append(ctx.arena, report);
}

fn findSegment(segments: []loader.Segment, name: []const u8) ?loader.Segment {
    for (segments) |segment| if (std.mem.eql(u8, segment.name, name)) return segment;
    return null;
}

fn duplicateStrings(allocator: std.mem.Allocator, strings: []const []u8) ![][]const u8 {
    const result = try allocator.alloc([]const u8, strings.len);
    for (strings, 0..) |string, index| result[index] = try allocator.dupe(u8, string);
    return result;
}

fn linearScan(ctx: *Context, report: *ImageReport, decoder: *capstone.RosetteCapstoneDecoder, section: *SectionScan) !void {
    var cursor: usize = 0;
    while (cursor < section.bytes.len) {
        while (cursor < section.bytes.len and section.data_mask[cursor] != 0) : (cursor += 1) {}
        if (cursor >= section.bytes.len) break;
        var chunk_end = cursor;
        while (chunk_end < section.bytes.len and section.data_mask[chunk_end] == 0) : (chunk_end += 1) {}
        const chunk = section.bytes[cursor..chunk_end];
        const chunk_address = section.address + @as(u32, @intCast(cursor));
        if (capstone.rosette_capstone_reset(decoder, chunk.ptr, chunk.len, chunk_address) == 0) return error.CapstoneResetFailed;
        var insn: Instruction = undefined;
        while (capstone.rosette_capstone_next(decoder, &insn) != 0) {
            const offset64 = insn.address - section.address;
            if (offset64 >= section.bytes.len) return error.CapstoneAddressEscapedSection;
            const offset: usize = @intCast(offset64);
            const raw_bytes = section.bytes[offset..][0..@min(insn.size, section.bytes.len - offset)];
            if (insn.valid == 0) {
                report.capstone_invalid_bytes += 1;
                try recordIssue(ctx, report.index, section.section_index, "capstone-invalid-byte", "db", "full decoder rejected byte; resynchronized one byte later", insn.address, raw_bytes, insn.size);
                continue;
            }
            section.boundaries[offset] = insn.size;
            report.decoded_instructions += 1;
            report.decoded_bytes += insn.size;
            const mnemonic = std.mem.sliceTo(&insn.mnemonic, 0);
            const decoded = x86_guest.raw_decoder.decodeInstruction(@truncate(insn.address), raw_bytes) catch {
                report.raw_decode_errors += 1;
                try recordIssue(ctx, report.index, section.section_index, "raw-decoder-error", mnemonic, "Rosette production decoder rejected an instruction decoded by Capstone", insn.address, raw_bytes, insn.size);
                continue;
            };
            if (decoded.len != insn.size) {
                report.decoder_length_disagreements += 1;
                switch (decoded.status) {
                    .recognized_unimplemented => {
                        report.raw_recognized_unimplemented += 1;
                        try recordIssue(ctx, report.index, section.section_index, "recognized-unimplemented-partial-decode", mnemonic, decoded.unsupported_reason, insn.address, raw_bytes, insn.size);
                    },
                    .invalid => {
                        report.raw_invalid_instructions += 1;
                        try recordIssue(ctx, report.index, section.section_index, "raw-invalid-partial-decode", mnemonic, decoded.unsupported_reason, insn.address, raw_bytes, insn.size);
                    },
                    .executable => try recordIssue(ctx, report.index, section.section_index, "decoder-length-disagreement", mnemonic, "both decoders accepted the instruction but disagree on its length", insn.address, raw_bytes, insn.size),
                }
                continue;
            }
            switch (decoded.status) {
                .executable => report.raw_supported_instructions += 1,
                .recognized_unimplemented => {
                    report.raw_recognized_unimplemented += 1;
                    try recordIssue(ctx, report.index, section.section_index, "recognized-unimplemented", mnemonic, decoded.unsupported_reason, insn.address, raw_bytes, insn.size);
                },
                .invalid => {
                    report.raw_invalid_instructions += 1;
                    try recordIssue(ctx, report.index, section.section_index, "raw-decoder-invalid", mnemonic, decoded.unsupported_reason, insn.address, raw_bytes, insn.size);
                },
            }
        }
        cursor = chunk_end;
    }
}

fn traceReachable(
    ctx: *Context,
    report: *ImageReport,
    image: loader.Image,
    decoder: *capstone.RosetteCapstoneDecoder,
    sections: []SectionScan,
) !void {
    if (sections.len == 0) return;
    var queue: std.ArrayList(u32) = .empty;
    defer queue.deinit(std.heap.page_allocator);
    var visited: std.AutoHashMap(u32, void) = .init(std.heap.page_allocator);
    defer visited.deinit();
    var incoming_states: std.AutoHashMap(u32, path_state.State) = .init(std.heap.page_allocator);
    defer incoming_states.deinit();
    var processed_states: std.AutoHashMap(u32, path_state.State) = .init(std.heap.page_allocator);
    defer processed_states.deinit();
    var leader_sites: std.AutoHashMap(u32, void) = .init(std.heap.page_allocator);
    defer leader_sites.deinit();
    var leader_fanin: std.AutoHashMap(u32, u32) = .init(std.heap.page_allocator);
    defer leader_fanin.deinit();
    var static_roots: std.AutoHashMap(u32, void) = .init(std.heap.page_allocator);
    defer static_roots.deinit();
    var unresolved_edges_seen: std.AutoHashMap(u64, void) = .init(std.heap.page_allocator);
    defer unresolved_edges_seen.deinit();

    const has_indirect_control_flow = try collectControlFlowLeaders(decoder, sections, &leader_sites, &leader_fanin);

    if (image.file_type == loader.mh_execute) try queueRoot(ctx, &queue, &incoming_states, report, sections, &leader_sites, &leader_fanin, &static_roots, image.entry_point, "entry-root-unresolved", .{}, true);
    for (image.symbols) |symbol| {
        if (symbol.kind & loader.n_stab != 0 or symbol.kind & loader.n_type != 0x0E) continue;
        if (symbol.section == 0 or symbol.section > image.sections.len) continue;
        if (std.mem.eql(u8, symbol.name, "__mh_execute_header")) {
            report.non_code_symbol_roots += 1;
            try recordControlIssue(ctx, report.index, symbol.section, "mach-header-symbol-not-cfg-root", null, symbol.value, "symbol", symbol.name, &.{}, "__mh_execute_header names the Mach-O image header, not an executable function entry");
            continue;
        }
        const section = image.sections[symbol.section - 1];
        if (findSectionScan(sections, @intCast(symbol.section))) |scan| {
            _ = section;
            try queueRoot(ctx, &queue, &incoming_states, report, sections, &leader_sites, &leader_fanin, &static_roots, symbol.value, "symbol-root-unresolved", .{}, true);
            _ = scan;
        }
    }

    for (image.function_starts) |address| {
        if (excludedKnownDataSectionForAddress(image, sections, address)) |section_index| {
            report.function_start_roots_excluded_known_data += 1;
            try recordControlIssue(ctx, report.index, section_index, "function-start-metadata-in-excluded-known-data", null, address, "root", "", &.{}, "LC_FUNCTION_STARTS metadata points into __const_coal; this section is explicitly classified as data despite legacy instruction attributes");
            continue;
        }
        try queueRoot(ctx, &queue, &incoming_states, report, sections, &leader_sites, &leader_fanin, &static_roots, address, "function-start-root-unresolved", .{}, true);
    }

    for (image.sections, 0..) |section, index| {
        if (section.flags & loader.section_type_mask != loader.s_mod_init_func) continue;
        const bytes = image.fileRange(section.offset, section.size) orelse {
            report.unresolved_initializer_roots += 1;
            try recordControlIssue(ctx, report.index, @intCast(index + 1), "initializer-section-unreadable", null, null, "init", "", &.{}, "initializer pointer section is not backed by file bytes");
            continue;
        };
        if (bytes.len % 4 != 0) {
            report.unresolved_initializer_roots += 1;
            try recordControlIssue(ctx, report.index, @intCast(index + 1), "initializer-array-trailing-bytes", null, null, "init", "", bytes[bytes.len - (bytes.len % 4) ..], "initializer pointer section has a non-pointer tail");
        }
        var offset: usize = 0;
        while (offset + 4 <= bytes.len) : (offset += 4) {
            const target = std.mem.readInt(u32, bytes[offset..][0..4], .little);
            if (isInstructionStart(sections, target)) {
                try queueRoot(ctx, &queue, &incoming_states, report, sections, &leader_sites, &leader_fanin, &static_roots, target, "initializer-root-unresolved", .{}, true);
            } else {
                report.unresolved_initializer_roots += 1;
                try recordIssue(ctx, report.index, @intCast(index + 1), "initializer-target-unresolved", "init", "initializer pointer did not map to a known code instruction start", target, bytes[offset..][0..4], 4);
                try recordControlIssue(ctx, report.index, @intCast(index + 1), "initializer-target-unresolved", null, target, "init", "", bytes[offset..][0..4], "initializer pointer did not map to a known instruction start");
            }
        }
    }

    var queue_index: usize = 0;
    while (queue_index < queue.items.len) : (queue_index += 1) {
        const root_pc = queue.items[queue_index];
        const root_state = incoming_states.get(root_pc) orelse path_state.State{};
        if (processed_states.getPtr(root_pc)) |processed| {
            if (processed.eql(root_state)) continue;
            processed.* = root_state;
        } else {
            try processed_states.put(root_pc, root_state);
        }
        var section = findInstructionSection(sections, root_pc) orelse {
            report.unresolved_roots += 1;
            try recordControlIssue(ctx, report.index, 0, "queued-root-outside-code", null, root_pc, "root", "", &.{}, "queued control-flow root is outside scanned executable sections");
            continue;
        };
        var offset: usize = root_pc - section.address;
        if (offset >= section.boundaries.len or section.data_mask[offset] != 0) {
            report.unresolved_roots += 1;
            try recordControlIssue(ctx, report.index, section.section_index, "queued-root-not-instruction-start", null, root_pc, "root", "", &.{}, "queued root is outside section bytes or lands in declared embedded data");
            continue;
        }
        var abstract_state = root_state;
        const decode_end = codeRangeEnd(section, offset);
        if (decode_end <= offset) {
            report.unresolved_roots += 1;
            try recordControlIssue(ctx, report.index, section.section_index, "root-begins-in-data-in-code", null, root_pc, "root", "", &.{}, "static root address falls inside LC_DATA_IN_CODE bytes");
            continue;
        }
        // LC_FUNCTION_STARTS, external symbol entries, and the executable
        // entry point are independent code-root evidence. A preceding linear
        // sweep can lose alignment after embedded data or an unsupported
        // byte, so verify these roots with a fresh decoder window instead of
        // rejecting every address absent from its boundary bitmap.
        if (section.boundaries[offset] == 0) {
            if (capstone.rosette_capstone_reset(decoder, section.bytes[offset..decode_end].ptr, decode_end - offset, root_pc) == 0) return error.CapstoneResetFailed;
            var root_instruction: Instruction = undefined;
            if (capstone.rosette_capstone_next(decoder, &root_instruction) == 0 or root_instruction.valid == 0 or root_instruction.address != root_pc or root_instruction.size == 0) {
                report.unresolved_roots += 1;
                try recordControlIssue(ctx, report.index, section.section_index, "queued-root-not-instruction-start", null, root_pc, "root", "", &.{}, "authoritative code-root metadata did not independently decode at this address");
                continue;
            }
            section.boundaries[offset] = 1;
            report.independently_decoded_roots += 1;
        }
        if (capstone.rosette_capstone_reset(decoder, section.bytes[offset..decode_end].ptr, decode_end - offset, root_pc) == 0) return error.CapstoneResetFailed;

        while (true) {
            var insn: Instruction = undefined;
            if (capstone.rosette_capstone_next(decoder, &insn) == 0) break;
            if (insn.valid == 0) {
                report.unresolved_roots += 1;
                try recordControlIssue(ctx, report.index, section.section_index, "reachable-invalid-byte", @truncate(insn.address), null, "db", "", insn.bytes[0..insn.size], "control-flow decoding stopped at a byte rejected by Capstone");
                break;
            }
            const pc: u32 = @truncate(insn.address);
            const already_visited = visited.contains(pc);
            if (!already_visited) {
                if (visited.count() >= max_reachable_instructions_per_image) {
                    report.reachable_cap_hit = true;
                    try recordControlIssue(ctx, report.index, section.section_index, "reachable-analysis-cap", pc, null, "", "", &.{}, "per-image reachable instruction cap was reached");
                    return;
                }
                try visited.put(pc, {});
                report.reachable_instructions += 1;
            }
            offset = pc - section.address;
            const raw_bytes = section.bytes[offset..][0..insn.size];
            const decoded = x86_guest.raw_decoder.decodeInstruction(pc, raw_bytes) catch {
                if (!already_visited) {
                    report.reachable_unsupported += 1;
                    try recordIssue(ctx, report.index, section.section_index, "reachable-raw-decoder-error", std.mem.sliceTo(&insn.mnemonic, 0), "reachable instruction rejected by Rosette decoder", pc, raw_bytes, insn.size);
                }
                break;
            };
            // Resolve only targets proven by the bounded state model. Capture
            // before observe(), since an indirect call/jump itself has
            // conservative effects on the abstract state.
            const state_before_instruction = abstract_state;
            const indirect_target = abstract_state.indirectTarget(decoded);
            const import_pointer_target = resolveIndirectImportPointer(image.sections, image.indirect_symbols, image.symbols, decoded);
            // An unresolved indirect transfer may enter any code block. Do
            // not prune a conditional edge based only on known direct fan-in
            // when the image contains that unmodeled predecessor class.
            const can_prune_block = !has_indirect_control_flow and (leader_fanin.get(root_pc) orelse 0) == 1;
            const proven_branch = if (decoded.op == .jcc_rel and can_prune_block) abstract_state.condition(decoded.condition) else null;
            _ = abstract_state.observe(decoded);
            if (!already_visited and (decoded.len != insn.size or decoded.status != .executable)) {
                report.reachable_unsupported += 1;
                const category: []const u8 = switch (decoded.status) {
                    .recognized_unimplemented => if (decoded.len != insn.size) "reachable-unimplemented-partial-decode" else "reachable-unimplemented",
                    .invalid => if (decoded.len != insn.size) "reachable-invalid-partial-decode" else "reachable-invalid",
                    .executable => "reachable-length-disagreement",
                };
                const reason: []const u8 = if (decoded.status != .executable)
                    decoded.unsupported_reason
                else
                    "both decoders accepted the instruction but disagree on its length";
                try recordIssue(ctx, report.index, section.section_index, category, std.mem.sliceTo(&insn.mnemonic, 0), reason, pc, raw_bytes, insn.size);
            } else if (!already_visited) {
                report.reachable_supported += 1;
            }
            const flow: Flow = @enumFromInt(insn.flow);
            const fallthrough: u64 = insn.address + insn.size;
            switch (flow) {
                .none => {},
                .call => {
                    if (insn.direct != 0) {
                        // The callee executes in a new frame and may be
                        // reached from other callers. Do not seed it with the
                        // caller's registers, flags, or EBP-relative locals;
                        // only its own entry and explicit ABI summaries may
                        // provide those facts.
                        try addBranchRoot(ctx, &queue, &incoming_states, report, image, &unresolved_edges_seen, sections, &leader_sites, &leader_fanin, &static_roots, section.section_index, pc, insn.direct_target, insn, raw_bytes, "direct-call-target-unresolved", path_state.State.functionEntry());
                    } else if (indirect_target) |target| {
                        if (!already_visited) {
                            report.statically_resolved_indirect_calls += 1;
                            try recordControlIssue(ctx, report.index, section.section_index, "statically-resolved-indirect-call", pc, target, std.mem.sliceTo(&insn.mnemonic, 0), std.mem.sliceTo(&insn.operands, 0), raw_bytes, "bounded register or unescaped EBP-local facts resolve this near-call destination");
                        }
                        try addBranchRoot(ctx, &queue, &incoming_states, report, image, &unresolved_edges_seen, sections, &leader_sites, &leader_fanin, &static_roots, section.section_index, pc, target, insn, raw_bytes, "indirect-call-target-outside-analyzed-code", path_state.State.functionEntry());
                    } else if (import_pointer_target) |pointer| {
                        if (!already_visited) {
                            report.statically_resolved_indirect_calls += 1;
                            report.resolved_import_pointer_edges += 1;
                            try recordControlIssue(ctx, report.index, section.section_index, "resolved-indirect-import-pointer", pc, pointer.address, std.mem.sliceTo(&insn.mnemonic, 0), std.mem.sliceTo(&insn.operands, 0), raw_bytes, try importPointerReason(ctx, pointer));
                        }
                    } else {
                        if (!already_visited) {
                            report.reachable_indirect_calls += 1;
                            try recordControlIssue(ctx, report.index, section.section_index, "reachable-indirect-call", pc, null, std.mem.sliceTo(&insn.mnemonic, 0), std.mem.sliceTo(&insn.operands, 0), raw_bytes, "call destination is register- or memory-derived and static target resolution is unproven");
                        }
                    }
                    if (fallthrough <= std.math.maxInt(u32)) try queueRoot(ctx, &queue, &incoming_states, report, sections, &leader_sites, &leader_fanin, &static_roots, @intCast(fallthrough), "call-fallthrough-outside-code", abstract_state, false);
                    break;
                },
                .conditional_jump => {
                    if (proven_branch) |taken| {
                        report.proven_conditional_edges += 1;
                        const pruned_target: u32 = if (taken)
                            @intCast(fallthrough)
                        else
                            insn.direct_target;
                        try recordControlIssue(
                            ctx,
                            report.index,
                            section.section_index,
                            "proven-conditional-edge-pruned",
                            pc,
                            pruned_target,
                            std.mem.sliceTo(&insn.mnemonic, 0),
                            std.mem.sliceTo(&insn.operands, 0),
                            raw_bytes,
                            if (taken)
                                "bounded constant-state model proves the condition true; fallthrough edge is infeasible"
                            else
                                "bounded constant-state model proves the condition false; direct-target edge is infeasible",
                        );
                    }
                    if (insn.direct != 0 and proven_branch != false) {
                        try addBranchRoot(ctx, &queue, &incoming_states, report, image, &unresolved_edges_seen, sections, &leader_sites, &leader_fanin, &static_roots, section.section_index, pc, insn.direct_target, insn, raw_bytes, "direct-conditional-target-unresolved", abstract_state);
                    } else if (insn.direct == 0) {
                        if (!already_visited) {
                            report.reachable_indirect_jumps += 1;
                            try recordControlIssue(ctx, report.index, section.section_index, "reachable-indirect-conditional-jump", pc, null, std.mem.sliceTo(&insn.mnemonic, 0), std.mem.sliceTo(&insn.operands, 0), raw_bytes, "conditional jump destination is register- or memory-derived and static target resolution is unproven");
                        }
                    }
                    if (proven_branch != true and fallthrough <= std.math.maxInt(u32)) try queueRoot(ctx, &queue, &incoming_states, report, sections, &leader_sites, &leader_fanin, &static_roots, @intCast(fallthrough), "conditional-fallthrough-outside-code", abstract_state, false);
                    break;
                },
                .unconditional_jump => {
                    if (insn.direct != 0) {
                        try addBranchRoot(ctx, &queue, &incoming_states, report, image, &unresolved_edges_seen, sections, &leader_sites, &leader_fanin, &static_roots, section.section_index, pc, insn.direct_target, insn, raw_bytes, "direct-jump-target-unresolved", abstract_state);
                    } else if (indirect_target) |target| {
                        if (!already_visited) {
                            report.statically_resolved_indirect_jumps += 1;
                            try recordControlIssue(ctx, report.index, section.section_index, "statically-resolved-indirect-jump", pc, target, std.mem.sliceTo(&insn.mnemonic, 0), std.mem.sliceTo(&insn.operands, 0), raw_bytes, "bounded register or unescaped EBP-local facts resolve this near-jump destination");
                        }
                        try addBranchRoot(ctx, &queue, &incoming_states, report, image, &unresolved_edges_seen, sections, &leader_sites, &leader_fanin, &static_roots, section.section_index, pc, target, insn, raw_bytes, "indirect-jump-target-outside-analyzed-code", state_before_instruction);
                    } else if (import_pointer_target) |pointer| {
                        if (!already_visited) {
                            report.statically_resolved_indirect_jumps += 1;
                            report.resolved_import_pointer_edges += 1;
                            try recordControlIssue(ctx, report.index, section.section_index, "resolved-indirect-import-pointer", pc, pointer.address, std.mem.sliceTo(&insn.mnemonic, 0), std.mem.sliceTo(&insn.operands, 0), raw_bytes, try importPointerReason(ctx, pointer));
                        }
                    } else {
                        if (!already_visited) {
                            report.reachable_indirect_jumps += 1;
                            try recordControlIssue(ctx, report.index, section.section_index, "reachable-indirect-jump", pc, null, std.mem.sliceTo(&insn.mnemonic, 0), std.mem.sliceTo(&insn.operands, 0), raw_bytes, "jump destination is register- or memory-derived and static target resolution is unproven");
                        }
                    }
                    break;
                },
                .ret => break,
                .stop => {
                    report.reachable_stop_instructions += 1;
                    break;
                },
            }
            if (fallthrough > std.math.maxInt(u32)) break;
            const next_pc: u32 = @intCast(fallthrough);
            section = findInstructionSection(sections, next_pc) orelse break;
            offset = next_pc - section.address;
            if (offset >= section.boundaries.len or section.boundaries[offset] == 0 or section.data_mask[offset] != 0) break;
            // `visited` is a coverage set, not a block-boundary set. Every
            // direct branch/call successor and every external root is added
            // to `leader_sites`; splitting at an already-visited sequential
            // instruction manufactured thousands of duplicate roots and
            // widened states from unrelated visits. Continue through the
            // current basic block and merge only at real leaders.
            if (leader_sites.contains(next_pc)) {
                try queueRoot(ctx, &queue, &incoming_states, report, sections, &leader_sites, &leader_fanin, &static_roots, next_pc, "fallthrough-root-outside-code", abstract_state, false);
                break;
            }
        }
    }
}

fn queueRoot(
    ctx: *Context,
    queue: *std.ArrayList(u32),
    incoming_states: *std.AutoHashMap(u32, path_state.State),
    report: *ImageReport,
    sections: []SectionScan,
    leader_sites: *std.AutoHashMap(u32, void),
    leader_fanin: *std.AutoHashMap(u32, u32),
    static_roots: *std.AutoHashMap(u32, void),
    address: u32,
    issue: []const u8,
    state: path_state.State,
    is_static_root: bool,
) !void {
    if (!isInstructionStart(sections, address) and !isPotentialCodeAddress(sections, address)) {
        report.unresolved_roots += 1;
        try recordControlIssue(ctx, report.index, 0, issue, null, address, "root", "", &.{}, "root address is outside scanned code or does not match a decoded instruction boundary");
        return;
    }
    try leader_sites.put(address, {});
    if (is_static_root and !static_roots.contains(address)) {
        try static_roots.put(address, {});
        try incrementFanIn(leader_fanin, address);
    }

    var enqueue = false;
    if (incoming_states.getPtr(address)) |current| {
        enqueue = current.merge(state);
    } else {
        try incoming_states.put(address, state);
        enqueue = true;
    }
    if (!enqueue) return;
    if (queue.items.len >= max_worklist_per_image) {
        report.reachable_cap_hit = true;
        try recordControlIssue(ctx, report.index, 0, "reachability-worklist-cap", null, address, "root", "", &.{}, "reachable worklist capacity was reached before this root could be queued");
        return;
    }
    try queue.append(std.heap.page_allocator, address);
}

fn addBranchRoot(
    ctx: *Context,
    queue: *std.ArrayList(u32),
    incoming_states: *std.AutoHashMap(u32, path_state.State),
    report: *ImageReport,
    image: loader.Image,
    unresolved_edges_seen: *std.AutoHashMap(u64, void),
    sections: []SectionScan,
    leader_sites: *std.AutoHashMap(u32, void),
    leader_fanin: *std.AutoHashMap(u32, u32),
    static_roots: *std.AutoHashMap(u32, void),
    section_index: u32,
    source: u32,
    address: u32,
    insn: Instruction,
    bytes: []const u8,
    issue: []const u8,
    state: path_state.State,
) !void {
    if (resolveImportStubTarget(image.sections, image.indirect_symbols, image.symbols, address)) |stub| {
        if (try markExternalEdgeOnce(unresolved_edges_seen, source, address)) {
            report.reachable_import_stub_edges += 1;
            const reason = try std.fmt.allocPrint(ctx.arena, "target maps exactly to Mach-O S_SYMBOL_STUBS section {d}, slot {d}, indirect-symbol index {d}, import `{s}`; stub dispatch and provider ABI behavior are not yet proven by Rosette's i386 runtime", .{
                stub.section_index,
                stub.slot_index,
                stub.indirect_symbol_index,
                stub.symbol.name,
            });
            try recordControlIssue(ctx, report.index, section_index, "reachable-import-stub-target", source, address, std.mem.sliceTo(&insn.mnemonic, 0), std.mem.sliceTo(&insn.operands, 0), bytes, reason);
        }
        return;
    }
    if (!isInstructionStart(sections, address) and !isPotentialCodeAddress(sections, address)) {
        if (try markExternalEdgeOnce(unresolved_edges_seen, source, address)) {
            report.reachable_external_branches += 1;
            try recordControlIssue(ctx, report.index, section_index, issue, source, address, std.mem.sliceTo(&insn.mnemonic, 0), std.mem.sliceTo(&insn.operands, 0), bytes, "control-flow target is outside decoded instruction starts; import/stub/data mapping is unresolved");
        }
        return;
    }
    try queueRoot(ctx, queue, incoming_states, report, sections, leader_sites, leader_fanin, static_roots, address, issue, state, false);
}

fn markExternalEdgeOnce(seen: *std.AutoHashMap(u64, void), source: u32, target: u32) !bool {
    const key = (@as(u64, source) << 32) | target;
    const entry = try seen.getOrPut(key);
    return !entry.found_existing;
}

const ImportStubTarget = struct {
    section_index: u32,
    slot_index: u32,
    indirect_symbol_index: u32,
    symbol: loader.Symbol,
};

const ImportPointerTarget = struct {
    address: u32,
    section_index: u32,
    slot_index: u32,
    indirect_symbol_index: u32,
    symbol: loader.Symbol,
};

fn resolveIndirectImportPointer(
    sections: []const loader.Section,
    indirect_symbols: []const u32,
    symbols: []const loader.Symbol,
    decoded: x86_guest.raw_decoder.DecodedInstruction,
) ?ImportPointerTarget {
    if (decoded.width != .bits32 or (decoded.op != .group5_call and decoded.op != .group5_jmp)) return null;
    const operand = decoded.operand orelse return null;
    const address = switch (operand) {
        .reg => return null,
        .mem => |memory| blk: {
            if (memory.base != null or memory.index != null or memory.displacement != 0) return null;
            break :blk memory.absolute orelse return null;
        },
    };
    return resolveImportPointerAtAddress(sections, indirect_symbols, symbols, address);
}

/// Resolve absolute indirect calls/jumps only when the operand is an exact
/// slot in a Mach-O lazy/non-lazy symbol-pointer section and its indirect
/// symbol entry names an undefined external. This is a linkage identity, not
/// a claim that the external provider or ABI has been verified.
fn resolveImportPointerAtAddress(
    sections: []const loader.Section,
    indirect_symbols: []const u32,
    symbols: []const loader.Symbol,
    address: u32,
) ?ImportPointerTarget {
    for (sections, 0..) |section, section_index| {
        const kind = section.flags & loader.section_type_mask;
        if (kind != loader.s_non_lazy_symbol_pointers and kind != loader.s_lazy_symbol_pointers) continue;
        if (section.size % 4 != 0) return null;
        const start: u64 = section.addr;
        const end = start + section.size;
        if (address < start or @as(u64, address) >= end) continue;
        const offset = @as(u64, address) - start;
        if (offset % 4 != 0) return null;
        const slot: u64 = offset / 4;
        const indirect_index = std.math.add(u32, section.indirect_index, @intCast(slot)) catch return null;
        if (indirect_index >= indirect_symbols.len) return null;
        const symbol_index = indirect_symbols[indirect_index];
        if (symbol_index & (loader.indirect_symbol_local | loader.indirect_symbol_abs) != 0) return null;
        if (symbol_index >= symbols.len) return null;
        const symbol = symbols[symbol_index];
        if (!symbol.isUndefinedExternal()) return null;
        return .{
            .address = address,
            .section_index = @intCast(section_index + 1),
            .slot_index = @intCast(slot),
            .indirect_symbol_index = indirect_index,
            .symbol = symbol,
        };
    }
    return null;
}

fn importPointerReason(ctx: *Context, pointer: ImportPointerTarget) ![]const u8 {
    return try std.fmt.allocPrint(ctx.arena, "exact absolute operand points to Mach-O symbol-pointer section {d}, slot {d}, indirect-symbol index {d}, import `{s}`; Rosette's runtime binds these pointer-section types, but provider selection and call ABI remain unverified", .{
        pointer.section_index,
        pointer.slot_index,
        pointer.indirect_symbol_index,
        pointer.symbol.name,
    });
}

/// Resolve a branch target only when it is exactly the start of a Mach-O
/// S_SYMBOL_STUBS slot and LC_DYSYMTAB maps that slot to an undefined external
/// symbol. This identifies the static linkage edge; it does not claim that
/// Rosette implements the stub's runtime dispatch or the imported ABI.
fn resolveImportStubTarget(
    sections: []const loader.Section,
    indirect_symbols: []const u32,
    symbols: []const loader.Symbol,
    target: u32,
) ?ImportStubTarget {
    for (sections, 0..) |section, section_index| {
        if (section.flags & loader.section_type_mask != loader.s_symbol_stubs or section.reserved2 == 0) continue;
        const start: u64 = section.addr;
        const end = start + section.size;
        if (target < start or @as(u64, target) >= end) continue;
        const offset = @as(u64, target) - start;
        if (offset % section.reserved2 != 0) return null;
        const slot: u64 = offset / section.reserved2;
        if (slot >= section.size / section.reserved2) return null;
        const indirect_index = std.math.add(u32, section.indirect_index, @intCast(slot)) catch return null;
        if (indirect_index >= indirect_symbols.len) return null;
        const symbol_index = indirect_symbols[indirect_index];
        if (symbol_index & (loader.indirect_symbol_local | loader.indirect_symbol_abs) != 0) return null;
        if (symbol_index >= symbols.len) return null;
        const symbol = symbols[symbol_index];
        if (!symbol.isUndefinedExternal()) return null;
        return .{
            .section_index = @intCast(section_index + 1),
            .slot_index = @intCast(slot),
            .indirect_symbol_index = indirect_index,
            .symbol = symbol,
        };
    }
    return null;
}

fn incrementFanIn(fanin: *std.AutoHashMap(u32, u32), address: u32) !void {
    const result = try fanin.getOrPut(address);
    if (result.found_existing) {
        if (result.value_ptr.* != std.math.maxInt(u32)) result.value_ptr.* += 1;
    } else {
        result.value_ptr.* = 1;
    }
}

fn collectControlFlowLeaders(
    decoder: *capstone.RosetteCapstoneDecoder,
    sections: []SectionScan,
    leaders: *std.AutoHashMap(u32, void),
    fanin: *std.AutoHashMap(u32, u32),
) !bool {
    var has_indirect_control_flow = false;
    for (sections) |*section| try scanControlFlowLeaders(decoder, section, leaders, fanin, true, &has_indirect_control_flow);
    // A known block entry can also be reached by the physically preceding
    // instruction. Count those fallthroughs after all branch targets have
    // been collected; otherwise a branch proof could ignore a second direct
    // predecessor that arrives by ordinary sequential execution.
    for (sections) |*section| try scanControlFlowLeaders(decoder, section, leaders, fanin, false, &has_indirect_control_flow);
    return has_indirect_control_flow;
}

fn scanControlFlowLeaders(
    decoder: *capstone.RosetteCapstoneDecoder,
    section: *SectionScan,
    leaders: *std.AutoHashMap(u32, void),
    fanin: *std.AutoHashMap(u32, u32),
    collect_branch_edges: bool,
    has_indirect_control_flow: *bool,
) !void {
    var offset: usize = 0;
    while (offset < section.boundaries.len) {
        if (section.boundaries[offset] == 0 or section.data_mask[offset] != 0) {
            offset += 1;
            continue;
        }
        const end = codeRangeEnd(section, offset);
        const start_address = section.address + @as(u32, @intCast(offset));
        if (end <= offset or capstone.rosette_capstone_reset(decoder, section.bytes[offset..end].ptr, end - offset, start_address) == 0) {
            offset += 1;
            continue;
        }
        var next_offset = offset;
        while (true) {
            var insn: Instruction = undefined;
            if (capstone.rosette_capstone_next(decoder, &insn) == 0) break;
            if (insn.valid == 0 or insn.size == 0) {
                next_offset = @intCast(insn.address - section.address + 1);
                break;
            }
            const flow: Flow = @enumFromInt(insn.flow);
            const next: u64 = insn.address + insn.size;
            if (collect_branch_edges) {
                switch (flow) {
                    .call, .conditional_jump => {
                        if (next <= std.math.maxInt(u32)) {
                            const successor: u32 = @intCast(next);
                            try leaders.put(successor, {});
                            try incrementFanIn(fanin, successor);
                        }
                        if (insn.direct != 0) {
                            try leaders.put(insn.direct_target, {});
                            try incrementFanIn(fanin, insn.direct_target);
                        } else if (flow == .call) {
                            has_indirect_control_flow.* = true;
                        }
                    },
                    .unconditional_jump => {
                        if (insn.direct != 0) {
                            try leaders.put(insn.direct_target, {});
                            try incrementFanIn(fanin, insn.direct_target);
                        } else {
                            has_indirect_control_flow.* = true;
                        }
                    },
                    .none, .ret, .stop => {},
                }
            } else if (flow == .none and next <= std.math.maxInt(u32)) {
                const successor: u32 = @intCast(next);
                if (leaders.contains(successor)) try incrementFanIn(fanin, successor);
            }
            next_offset = @intCast(insn.address - section.address + insn.size);
            if (next_offset >= end) break;
        }
        if (next_offset <= offset) offset += 1 else offset = next_offset;
    }
}

fn isInstructionStart(sections: []SectionScan, address: u32) bool {
    const section = findInstructionSection(sections, address) orelse return false;
    const offset = address - section.address;
    return offset < section.boundaries.len and section.boundaries[offset] != 0;
}

fn isPotentialCodeAddress(sections: []SectionScan, address: u32) bool {
    const section = findInstructionSection(sections, address) orelse return false;
    const offset = address - section.address;
    return offset < section.boundaries.len and section.data_mask[offset] == 0;
}

fn excludedKnownDataSectionForAddress(image: loader.Image, scans: []SectionScan, address: u32) ?u32 {
    for (image.sections, 0..) |section, index| {
        if (!section_policy.isKnownDataSection(section.name) or findSectionScan(scans, @intCast(index + 1)) != null) continue;
        const start: u64 = section.addr;
        const end = start + section.size;
        if (address >= start and @as(u64, address) < end) return @intCast(index + 1);
    }
    return null;
}

fn buildDataRuns(mask: []const u8) ![]DataRun {
    var runs: std.ArrayList(DataRun) = .empty;
    errdefer runs.deinit(std.heap.page_allocator);
    var cursor: usize = 0;
    while (cursor < mask.len) {
        while (cursor < mask.len and mask[cursor] == 0) : (cursor += 1) {}
        if (cursor == mask.len) break;
        const start = cursor;
        while (cursor < mask.len and mask[cursor] != 0) : (cursor += 1) {}
        try runs.append(std.heap.page_allocator, .{ .start = start, .end = cursor });
    }
    return runs.toOwnedSlice(std.heap.page_allocator);
}

fn codeRangeEnd(section: *const SectionScan, start: usize) usize {
    // The embedded-data runs are sorted by construction. Binary-searching the
    // next run avoids rescanning the rest of a large __text section once per
    // LC_FUNCTION_STARTS entry (which otherwise becomes quadratic).
    var low: usize = 0;
    var high = section.data_runs.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (section.data_runs[middle].start < start) {
            low = middle + 1;
        } else {
            high = middle;
        }
    }
    if (low < section.data_runs.len) return section.data_runs[low].start;
    return section.bytes.len;
}

fn findSectionScan(sections: []SectionScan, section_index: u32) ?*SectionScan {
    for (sections) |*section| if (section.section_index == section_index) return section;
    return null;
}

fn findInstructionSection(sections: []SectionScan, address: u32) ?*SectionScan {
    for (sections) |*section| {
        const end = @as(u64, section.address) + section.bytes.len;
        if (address >= section.address and @as(u64, address) < end) return section;
    }
    return null;
}

fn recordControlIssue(
    ctx: *Context,
    image_index: usize,
    section_index: u32,
    category: []const u8,
    source: ?u64,
    target: ?u64,
    mnemonic: []const u8,
    operands: []const u8,
    bytes: []const u8,
    reason: []const u8,
) !void {
    try ctx.control_writer.print("{d}\t{d}\t{s}\t", .{ image_index, section_index, category });
    if (source) |address| try ctx.control_writer.print("0x{X:0>8}", .{@as(u32, @truncate(address))});
    try ctx.control_writer.writeByte('\t');
    if (target) |address| try ctx.control_writer.print("0x{X:0>8}", .{@as(u32, @truncate(address))});
    try ctx.control_writer.writeByte('\t');
    try writeTsvField(ctx.control_writer, mnemonic);
    try ctx.control_writer.writeByte('\t');
    try writeTsvField(ctx.control_writer, operands);
    try ctx.control_writer.writeByte('\t');
    for (bytes) |byte| try ctx.control_writer.print("{X:0>2}", .{byte});
    try ctx.control_writer.writeByte('\t');
    try writeTsvField(ctx.control_writer, reason);
    try ctx.control_writer.writeByte('\n');
}

fn writeTsvField(writer: *std.Io.Writer, value: []const u8) !void {
    for (value) |byte| switch (byte) {
        '\\' => try writer.writeAll("\\\\"),
        '\t' => try writer.writeAll("\\t"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        else => try writer.writeByte(byte),
    };
}

fn recordIssue(
    ctx: *Context,
    image_index: usize,
    section_index: u32,
    category: []const u8,
    mnemonic: []const u8,
    reason: []const u8,
    address: u64,
    bytes: []const u8,
    size: u8,
) !void {
    var group: ?*IssueGroup = null;
    for (ctx.issues.items) |*existing| {
        if (existing.image_index == image_index and existing.section_index == section_index and
            std.mem.eql(u8, existing.category, category) and std.mem.eql(u8, existing.mnemonic, mnemonic) and
            std.mem.eql(u8, existing.reason, reason))
        {
            group = existing;
            break;
        }
    }
    if (group) |existing| {
        existing.occurrences += 1;
        if (existing.example_count < max_issue_examples) {
            existing.examples[existing.example_count] = @truncate(address);
            existing.example_count += 1;
        }
    } else {
        var fresh = IssueGroup{
            .image_index = image_index,
            .section_index = section_index,
            .category = try ctx.arena.dupe(u8, category),
            .mnemonic = try ctx.arena.dupe(u8, mnemonic),
            .reason = try ctx.arena.dupe(u8, reason),
            .occurrences = 1,
        };
        fresh.examples[0] = @truncate(address);
        fresh.example_count = 1;
        try ctx.issues.append(ctx.arena, fresh);
    }

    try ctx.issue_writer.print("{d}\t{d}\t0x{X:0>8}\t{s}\t{s}\t", .{ image_index, section_index, @as(u32, @truncate(address)), category, mnemonic });
    const visible = @min(@as(usize, size), bytes.len);
    for (bytes[0..visible]) |byte| try ctx.issue_writer.print("{X:0>2}", .{byte});
    try ctx.issue_writer.writeByte('\t');
    try writeTsvField(ctx.issue_writer, reason);
    try ctx.issue_writer.writeByte('\n');
}

fn resolveImports(ctx: *Context) !void {
    for (ctx.images.items) |*image| {
        var dependencies = std.ArrayList(Dependency).empty;
        for (image.dependencies) |dependency| {
            var updated = dependency;
            if (isSystemDependency(dependency.name)) {
                updated.provider = "Apple-system-library-unverified";
            } else if (findImageByBasename(ctx.images.items, std.fs.path.basename(dependency.name))) {
                updated.provider = "bundled-image-present";
            } else if (findImageBySymlinkAlias(ctx, std.fs.path.basename(dependency.name))) {
                updated.provider = "bundled-image-present-through-sibling-symlink";
            } else {
                updated.provider = "missing-from-scanned-tree";
            }
            try dependencies.append(ctx.arena, updated);
        }
        image.dependencies = try dependencies.toOwnedSlice(ctx.arena);
    }

    for (ctx.imports.items) |import| {
        var locally_defined = false;
        var same_name_candidates: u64 = 0;
        for (ctx.exports.items) |exported| {
            if (std.mem.eql(u8, import.name, exported.name)) {
                locally_defined = true;
                same_name_candidates += 1;
            }
        }
        const image = &ctx.images.items[import.image_index];
        const library_ordinal: u8 = @truncate(import.description >> 8);
        const dependency_candidate: []const u8 = if (library_ordinal > 0 and @as(usize, library_ordinal) <= image.dependencies.len)
            image.dependencies[@as(usize, library_ordinal) - 1].name
        else if (library_ordinal == 0xFE)
            "<dynamic-lookup ordinal>"
        else if (library_ordinal == 0xFF)
            "<main-executable ordinal>"
        else if (library_ordinal == 0)
            "<self/flat-namespace ordinal>"
        else
            "<ordinal not mapped to dependency table>";
        try ctx.import_writer.print("{s}\t", .{image.path});
        try writeTsvField(ctx.import_writer, import.name);
        try ctx.import_writer.print("\t0x{X:0>4}\t{d}\t", .{ import.description, library_ordinal });
        try writeTsvField(ctx.import_writer, dependency_candidate);
        try ctx.import_writer.print("\t{s}; same-name bundled export candidates={d}; library binding and ABI unverified\n", .{
            if (locally_defined) "candidate only" else "no same-name provider in scanned images",
            same_name_candidates,
        });
        if (locally_defined) {
            image.local_symbol_resolutions += 1;
        } else {
            image.unresolved_external_symbols += 1;
        }
    }
}

fn writeLoadCommands(ctx: *Context) !void {
    for (ctx.images.items) |image| {
        for (image.unhandled_load_commands) |command| {
            try ctx.load_command_writer.print("{s}\t0x{X:0>8}\t{d}\n", .{ image.path, command.command, command.size });
        }
    }
}

fn isSystemDependency(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "/usr/lib/") or std.mem.startsWith(u8, name, "/System/Library/") or
        std.mem.startsWith(u8, name, "/System/ iOSSupport/");
}

fn findImageByBasename(images: []ImageReport, wanted: []const u8) bool {
    for (images) |image| {
        if (std.mem.eql(u8, std.fs.path.basename(image.path), wanted)) return true;
    }
    return false;
}

fn findImageBySymlinkAlias(ctx: *const Context, wanted: []const u8) bool {
    for (ctx.file_symlink_aliases.items) |alias| {
        if (!std.mem.eql(u8, std.fs.path.basename(alias.alias_path), wanted)) continue;
        for (ctx.images.items) |image| {
            if (std.mem.eql(u8, image.path, alias.target_path)) return true;
        }
    }
    return false;
}

fn buildVerdict(ctx: *Context) !void {
    var reasons: std.ArrayList([]const u8) = .empty;
    const images = ctx.images.items;
    if (ctx.report.unreadable_files != 0) try reasons.append(ctx.arena, "one or more files could not be read");
    if (ctx.report.inventory_entries != ctx.report.files_seen + ctx.report.skipped_symlinks + ctx.report.resolved_file_symlinks + ctx.report.special_entries) try reasons.append(ctx.arena, "input inventory row count does not reconcile with encountered files, symlinks, and special entries");
    if (images.len == 0) try reasons.append(ctx.arena, "no analyzable i386 Mach-O executable or library was found");
    if (ctx.report.skipped_symlinks != 0) try reasons.append(ctx.arena, "symlinks were inventoried but not followed");
    if (ctx.report.directory_depth_or_file_cap) try reasons.append(ctx.arena, "directory or file-count bound was reached");
    if (ctx.report.non_i386_macho_files != 0) try reasons.append(ctx.arena, "Mach-O files without an i386 slice were not executed by this runtime path");
    if (ctx.report.malformed_macho_files != 0) try reasons.append(ctx.arena, "one or more Mach-O images could not be parsed");
    if (ctx.report.opaque_non_macho_files != 0) try reasons.append(ctx.arena, "non-Mach-O code containers and data resources lack a proven Rosette execution or consumer contract");
    var unhandled_commands: u64 = 0;
    var unsupported: u64 = 0;
    var reachable_unsupported: u64 = 0;
    var indirect: u64 = 0;
    var unresolved_symbols: u64 = 0;
    var missing_dependencies: u64 = 0;
    var system_dependencies: u64 = 0;
    var cfg_caps: u64 = 0;
    var unclassified_exec: u64 = 0;
    var import_stub_edges: u64 = 0;
    var proven_conditional_edges: u64 = 0;
    var rpath_semantics_unverified = false;
    var dyld_environment_unverified = false;
    for (images) |image| {
        unhandled_commands += image.unhandled_load_commands.len;
        unsupported += image.raw_recognized_unimplemented + image.raw_invalid_instructions + image.raw_decode_errors + image.decoder_length_disagreements + image.capstone_invalid_bytes;
        reachable_unsupported += image.reachable_unsupported;
        proven_conditional_edges += image.proven_conditional_edges;
        indirect += image.reachable_indirect_calls + image.reachable_indirect_jumps;
        unresolved_symbols += image.unresolved_external_symbols;
        cfg_caps += @intFromBool(image.reachable_cap_hit);
        unclassified_exec += image.unclassified_executable_bytes;
        import_stub_edges += image.reachable_import_stub_edges;
        if (image.rpaths.len != 0) rpath_semantics_unverified = true;
        if (image.dyld_environment.len != 0) dyld_environment_unverified = true;
        for (image.dependencies) |dependency| {
            if (std.mem.startsWith(u8, dependency.name, "@rpath/")) rpath_semantics_unverified = true;
            if (std.mem.eql(u8, dependency.provider, "missing-from-scanned-tree")) missing_dependencies += 1;
            if (std.mem.eql(u8, dependency.provider, "Apple-system-library-unverified")) system_dependencies += 1;
        }
    }
    ctx.report.proven_conditional_edges = proven_conditional_edges;
    if (unhandled_commands != 0) try reasons.append(ctx.arena, "unhandled Mach-O load commands remain");
    if (rpath_semantics_unverified) try reasons.append(ctx.arena, "some LC_RPATH entries use relative or nested tokens rejected by the i386 runtime; dyld candidate order and end-to-end dependency resolution remain unverified");
    if (dyld_environment_unverified) try reasons.append(ctx.arena, "LC_DYLD_ENVIRONMENT entries are present but Rosette does not apply or validate their loader environment semantics");
    for (images) |image| {
        if (image.unmapped_data_in_code_ranges != 0) {
            try reasons.append(ctx.arena, "one or more LC_DATA_IN_CODE records failed to map wholly into a section");
            break;
        }
    }
    if (unsupported != 0) try reasons.append(ctx.arena, "unsupported, invalid, undecodable, or length-disagreeing executable instructions remain");
    if (reachable_unsupported != 0) try reasons.append(ctx.arena, "reachable control-flow paths contain unsupported instructions");
    if (indirect != 0) try reasons.append(ctx.arena, "reachable indirect calls/jumps have unresolved targets");
    if (unresolved_symbols != 0) try reasons.append(ctx.arena, "external symbols lack a same-name candidate provider in the scanned bundle");
    var undefined_imports: u64 = 0;
    var unresolved_roots: u64 = 0;
    var external_branches: u64 = 0;
    var unresolved_initializers: u64 = 0;
    var reachable_stops: u64 = 0;
    for (images) |image| {
        undefined_imports += image.undefined_external_symbols;
        unresolved_roots += image.unresolved_roots;
        external_branches += image.reachable_external_branches;
        unresolved_initializers += image.unresolved_initializer_roots;
        reachable_stops += image.reachable_stop_instructions;
    }
    if (undefined_imports != 0) try reasons.append(ctx.arena, "undefined imports remain unverified for provider binding, calling convention, and ABI effects even when a same-name candidate exists");
    if (unresolved_roots != 0) try reasons.append(ctx.arena, "entry, symbol, or queued roots do not all map to decoded instruction boundaries");
    if (external_branches != 0) try reasons.append(ctx.arena, "direct branch targets leave analyzed code or do not map to known instruction starts");
    if (import_stub_edges != 0) try reasons.append(ctx.arena, "reachable S_SYMBOL_STUBS entries map to imported symbols, but Rosette's i386 runtime does not yet patch or dispatch those stub-code entries");
    if (unresolved_initializers != 0) try reasons.append(ctx.arena, "initializer pointer arrays contain unreadable, partial, or unresolved targets");
    if (reachable_stops != 0) try reasons.append(ctx.arena, "reachable trap/stop instructions require explicit runtime effect validation");
    try reasons.append(ctx.arena, "operation-level execution semantics and host API behavior are not proven by instruction decoding alone");
    if (missing_dependencies != 0) try reasons.append(ctx.arena, "one or more non-system dylib dependencies are absent from the scanned tree");
    if (system_dependencies != 0) try reasons.append(ctx.arena, "Apple system dylib/framework behavior is outside the scanned bundle and not proven against Rosette host bridges");
    if (cfg_caps != 0) try reasons.append(ctx.arena, "a reachable-instruction analysis bound was reached");
    if (unclassified_exec != 0) try reasons.append(ctx.arena, "executable segment bytes outside recognized instruction sections remain unclassified");
    if (ctx.imports.items.len != 0 and totalDynamicImports(images) != 0) try reasons.append(ctx.arena, "dynamic loader APIs indicate runtime-loaded modules or symbols");
    if (ctx.report.goldsrc_sequence_group_collection_issues != 0) try reasons.append(ctx.arena, "one or more GoldSrc IDST sequence-group references could not be safely normalized");
    if (ctx.report.goldsrc_sequence_group_dependencies_unresolved != 0) try reasons.append(ctx.arena, "one or more GoldSrc IDST-to-IDSQ sequence-group dependencies are missing, malformed, or outside the audit retention bound");
    if (ctx.report.goldsrc_external_animation_streams_invalid != 0) try reasons.append(ctx.arena, "one or more external GoldSrc compressed animation streams are not validated");
    if (ctx.report.goldsrc_resource_collection_issues != 0) try reasons.append(ctx.arena, "one or more accepted GoldSrc BSP maps could not have their WAD/texture dependency references collected");
    if (ctx.report.goldsrc_worldspawn_wad_conflicts != 0) try reasons.append(ctx.arena, "one or more GoldSrc maps contain conflicting worldspawn WAD declarations");
    if (ctx.report.goldsrc_worldspawn_wad_references_unresolved != 0) try reasons.append(ctx.arena, "one or more GoldSrc worldspawn WAD paths are missing, ambiguous, malformed, or not structurally valid WAD3 candidates");
    if (ctx.report.goldsrc_external_bsp_textures_unresolved != 0) try reasons.append(ctx.arena, "one or more external GoldSrc BSP textures lack a unique listed WAD3 candidate containing the referenced name");
    if (ctx.report.goldsrc_entity_model_collection_issues != 0) try reasons.append(ctx.arena, "one or more GoldSrc BSP entity model-reference tables could not be collected");
    if (ctx.report.goldsrc_entity_model_references_unresolved != 0) try reasons.append(ctx.arena, "one or more GoldSrc BSP entity model references lack a unique structurally validated model or sprite candidate");
    if (ctx.report.goldsrc_sprite_manifest_collection_issues != 0) try reasons.append(ctx.arena, "one or more GoldSrc HUD/weapon sprite manifests are malformed or exceed the bounded parser contract");
    if (ctx.report.goldsrc_sprite_manifest_entries_unresolved != 0) try reasons.append(ctx.arena, "one or more GoldSrc HUD/weapon sprite references lack a unique validated sprite with an in-bounds atlas rectangle");
    if (ctx.report.goldsrc_keyvalue_ui_image_collection_issues != 0) try reasons.append(ctx.arena, "one or more GoldSrc KeyValues UI resource files could not be safely parsed for image dependencies");
    if (ctx.report.goldsrc_keyvalue_ui_image_references_unresolved != 0) try reasons.append(ctx.arena, "one or more GoldSrc KeyValues image declarations lack a unique structurally validated local asset candidate");

    const reason_count = reasons.items.len;
    ctx.report.gate_reasons = try reasons.toOwnedSlice(ctx.arena);
    ctx.report.full_confidence_gate_passed = reason_count == 0;
    if (ctx.report.full_confidence_gate_passed) {
        ctx.report.verdict = "STATIC_SURFACE_COVERED";
        ctx.report.full_confidence_prediction = "Static gate passed; 100% runtime confidence is not established by static analysis alone";
    } else {
        ctx.report.verdict = if (reachable_unsupported != 0) "BLOCKED_BY_REACHABLE_UNSUPPORTED_CASES" else "NOT_PROVEN";
        ctx.report.full_confidence_prediction = "NOT 100%; fail-closed gate lists the remaining blockers";
    }
    ctx.report.support_percentages = .{
        .strict_title_static_surface = support_metrics.calculate(@intFromBool(ctx.report.full_confidence_gate_passed), 1),
        .reachable_instruction_decoder_admission = support_metrics.calculate(totalReachableSupported(images), totalReachable(images)),
        .indirect_control_flow_resolution = support_metrics.calculate(
            totalResolvedIndirect(images),
            totalIndirect(images) + totalResolvedIndirect(images),
        ),
        .non_macho_structural_validation = support_metrics.calculate(
            ctx.report.structurally_valid_non_macho_files +| ctx.report.cross_file_validated_non_macho_files,
            ctx.report.opaque_non_macho_files,
        ),
        .goldsrc_cross_file_reference_closure = support_metrics.calculate(
            totalGoldSrcReferencesResolved(&ctx.report),
            totalGoldSrcReferences(&ctx.report),
        ),
        .tfc_goldsrc_reference_closure = support_metrics.calculate(
            totalTfcGoldSrcReferencesResolved(&ctx.report),
            totalTfcGoldSrcReferences(&ctx.report),
        ),
        .tfc_sprite_rectangle_availability = support_metrics.calculate(
            ctx.report.goldsrc_tfc_sprite_manifest_entries_all_candidates_in_bounds,
            ctx.report.goldsrc_tfc_sprite_manifest_entries,
        ),
    };
    ctx.report.non_macho_files = ctx.report.files_seen - @as(u64, @intCast(images.len)) - ctx.report.non_i386_macho_files - ctx.report.malformed_macho_files;
}

fn totalSupported(images: []const ImageReport) u64 {
    var total: u64 = 0;
    for (images) |image| total += image.raw_supported_instructions;
    return total;
}
fn totalDecoded(images: []const ImageReport) u64 {
    var total: u64 = 0;
    for (images) |image| total += image.decoded_instructions;
    return total;
}
fn totalReachableSupported(images: []const ImageReport) u64 {
    var total: u64 = 0;
    for (images) |image| total += image.reachable_supported;
    return total;
}
fn totalReachable(images: []const ImageReport) u64 {
    var total: u64 = 0;
    for (images) |image| total += image.reachable_instructions;
    return total;
}
fn totalIndirect(images: []const ImageReport) u64 {
    var total: u64 = 0;
    for (images) |image| total += image.reachable_indirect_calls + image.reachable_indirect_jumps;
    return total;
}
fn totalResolvedIndirect(images: []const ImageReport) u64 {
    var total: u64 = 0;
    for (images) |image| total += image.statically_resolved_indirect_calls + image.statically_resolved_indirect_jumps;
    return total;
}
fn totalImportStubEdges(images: []const ImageReport) u64 {
    var total: u64 = 0;
    for (images) |image| total += image.reachable_import_stub_edges;
    return total;
}
fn totalImportPointerEdges(images: []const ImageReport) u64 {
    var total: u64 = 0;
    for (images) |image| total += image.resolved_import_pointer_edges;
    return total;
}
fn totalExcludedKnownDataFunctionStarts(images: []const ImageReport) u64 {
    var total: u64 = 0;
    for (images) |image| total += image.function_start_roots_excluded_known_data;
    return total;
}
fn totalIndependentlyDecodedRoots(images: []const ImageReport) u64 {
    var total: u64 = 0;
    for (images) |image| total += image.independently_decoded_roots;
    return total;
}
fn totalDynamicImports(images: []const ImageReport) u64 {
    var total: u64 = 0;
    for (images) |image| total += image.dynamic_loader_imports;
    return total;
}

fn totalGoldSrcReferences(report: *const Report) u64 {
    return report.goldsrc_sequence_group_dependencies + report.goldsrc_external_animation_streams +
        report.goldsrc_worldspawn_wad_references + report.goldsrc_external_bsp_textures +
        report.goldsrc_entity_model_references + report.goldsrc_sprite_manifest_entries +
        report.goldsrc_keyvalue_ui_image_references;
}

fn totalGoldSrcReferencesResolved(report: *const Report) u64 {
    return report.goldsrc_sequence_group_dependencies_resolved + report.goldsrc_external_animation_streams_validated +
        report.goldsrc_worldspawn_wad_references_resolved + report.goldsrc_external_bsp_textures_resolved +
        report.goldsrc_entity_model_references_resolved + report.goldsrc_sprite_manifest_entries_resolved +
        report.goldsrc_keyvalue_ui_image_references_resolved;
}

fn totalTfcGoldSrcReferences(report: *const Report) u64 {
    return report.goldsrc_tfc_sequence_group_dependencies + report.goldsrc_tfc_external_animation_streams +
        report.goldsrc_tfc_worldspawn_wad_references + report.goldsrc_tfc_external_bsp_textures +
        report.goldsrc_tfc_entity_model_references + report.goldsrc_tfc_sprite_manifest_entries +
        report.goldsrc_tfc_keyvalue_ui_image_references;
}

fn totalTfcGoldSrcReferencesResolved(report: *const Report) u64 {
    return report.goldsrc_tfc_sequence_group_dependencies_resolved + report.goldsrc_tfc_external_animation_streams_validated +
        report.goldsrc_tfc_worldspawn_wad_references_resolved + report.goldsrc_tfc_external_bsp_textures_resolved +
        report.goldsrc_tfc_entity_model_references_resolved + report.goldsrc_tfc_sprite_manifest_entries_resolved +
        report.goldsrc_tfc_keyvalue_ui_image_references_resolved;
}

const IssueClassSummary = struct {
    category: []const u8,
    mnemonic: []const u8,
    occurrences: u64 = 0,
    evidence_groups: u64 = 0,
};

fn summarizeIssueClasses(ctx: *Context) ![]IssueClassSummary {
    var summaries: std.ArrayList(IssueClassSummary) = .empty;
    for (ctx.report.instruction_issues) |issue| {
        var summary: ?*IssueClassSummary = null;
        for (summaries.items) |*candidate| {
            if (std.mem.eql(u8, candidate.category, issue.category) and
                std.mem.eql(u8, candidate.mnemonic, issue.mnemonic))
            {
                summary = candidate;
                break;
            }
        }
        if (summary) |candidate| {
            candidate.occurrences +|= issue.occurrences;
            candidate.evidence_groups += 1;
        } else {
            try summaries.append(ctx.arena, .{
                .category = issue.category,
                .mnemonic = issue.mnemonic,
                .occurrences = issue.occurrences,
                .evidence_groups = 1,
            });
        }
    }

    // Stable insertion sort: reports should be reproducible across runs, with
    // lexical tie-breaking when two classes have the same occurrence count.
    var index: usize = 1;
    while (index < summaries.items.len) : (index += 1) {
        var cursor = index;
        while (cursor > 0 and issueSummaryBefore(summaries.items[cursor], summaries.items[cursor - 1])) : (cursor -= 1) {
            std.mem.swap(IssueClassSummary, &summaries.items[cursor], &summaries.items[cursor - 1]);
        }
    }
    return summaries.toOwnedSlice(ctx.arena);
}

fn issueSummaryBefore(left: IssueClassSummary, right: IssueClassSummary) bool {
    if (left.occurrences != right.occurrences) return left.occurrences > right.occurrences;
    const category_order = std.mem.order(u8, left.category, right.category);
    if (category_order != .eq) return category_order == .lt;
    return std.mem.order(u8, left.mnemonic, right.mnemonic) == .lt;
}

fn writeSupportMetricRow(writer: *std.Io.Writer, name: []const u8, metric: SupportMetric) !void {
    if (metric.percent) |percent| {
        if (metric.next_fifth_percent) |milestone| {
            try writer.print("| {s} | {d}/{d} | {d:.4}% | {d}% |\n", .{ name, metric.numerator, metric.denominator, percent, milestone });
        } else {
            try writer.print("| {s} | {d}/{d} | {d:.4}% | — |\n", .{ name, metric.numerator, metric.denominator, percent });
        }
    } else {
        try writer.print("| {s} | {d}/0 | not measured | — |\n", .{ name, metric.numerator });
    }
}

fn writeMarkdown(ctx: *Context, dir: *std.Io.Dir, io: std.Io) !void {
    var output: std.ArrayList(u8) = .empty;
    var allocating: std.Io.Writer.Allocating = .fromArrayList(ctx.arena, &output);
    const writer = &allocating.writer;
    var excluded_data_sections: u64 = 0;
    var excluded_data_bytes: u64 = 0;
    for (ctx.report.images) |image| {
        excluded_data_sections +|= image.known_data_sections_excluded;
        excluded_data_bytes +|= image.known_data_section_bytes_excluded;
    }
    try writer.print("# Rosette Mach-O static compatibility audit\n\n- Root: `{s}`\n- Mode: offline only; the target was not launched\n- Verdict: **{s}**\n- Full-confidence prediction: **{s}**\n- Files inventoried: {d}; bytes: {d}; i386 Mach-O images: {d}\n- File symlinks: {d} direct sibling aliases resolved; {d} symlinks remain unverified (only aliases to regular sibling files are accepted)\n- Non-Mach-O structural results: valid={d}; cross-file sequence groups validated={d}; legacy-nonconforming={d}; malformed={d}; code containers unanalyzed={d}; recognized format variants unvalidated={d}; unknown={d}; over-bound={d}\n- Linear decoder acceptance: {d}/{d} Capstone-decoded instructions; acceptance is not proof of implemented execution semantics\n- Reachable CFG decoder acceptance: {d}/{d}; unresolved indirect edges: {d}; statically resolved indirect targets: {d}\n- Known data-section policy: excluded {d} `__const_coal` sections ({d} bytes) even when historical instruction attributes are present; `__textcoal_nt` remains eligible code\n- Exact instruction cases: `unsupported-instructions.tsv`\n- Exact control-flow cases: `control-flow-issues.tsv`\n- Exact undefined imports: `imports.tsv`\n- Exact unhandled load commands: `unhandled-load-commands.tsv`\n- Per-file data and alternative-code findings: `asset-format-findings.tsv` (format recognition does not establish a runtime consumer contract)\n- Cross-file GoldSrc sequence groups and animation streams: `goldsrc-sequence-groups.tsv`\n- Cross-file BSP worldspawn WAD paths and external texture names: `goldsrc-texture-dependencies.tsv`\n- Cross-file BSP entity model/sprite paths: `goldsrc-entity-model-dependencies.tsv`\n\n", .{
        ctx.report.root,
        ctx.report.verdict,
        ctx.report.full_confidence_prediction,
        ctx.report.files_seen,
        ctx.report.total_input_bytes,
        ctx.report.images.len,
        ctx.report.resolved_file_symlinks,
        ctx.report.skipped_symlinks,
        ctx.report.structurally_valid_non_macho_files,
        ctx.report.cross_file_validated_non_macho_files,
        ctx.report.nonconforming_non_macho_files,
        ctx.report.malformed_non_macho_files,
        ctx.report.recognized_non_macho_code_files,
        ctx.report.recognized_non_macho_format_files -| ctx.report.cross_file_validated_non_macho_files,
        ctx.report.unknown_non_macho_files,
        ctx.report.over_bound_non_macho_files,
        totalSupported(ctx.report.images),
        totalDecoded(ctx.report.images),
        totalReachableSupported(ctx.report.images),
        totalReachable(ctx.report.images),
        totalIndirect(ctx.report.images),
        totalResolvedIndirect(ctx.report.images),
        excluded_data_sections,
        excluded_data_bytes,
    });
    try writer.writeAll("## Support percentages\n\nThe strict title percentage measures whether every gate in the declared static model passes (0 or 100%). It is not a runtime success probability. Non-Mach-O structural validation includes both independently valid files and sequence-group containers validated against every collected parent descriptor/animation reference. The other rows are scoped evidence ratios; their denominators are named below and are not interchangeable. A per-file breakdown is embedded in `file-inventory.jsonl` and each Mach-O image in `report.json`. The next milestone is the next strictly higher 5-percentage-point boundary.\n\n| Measure | Numerator / denominator | Percent | Next 5% milestone |\n|---|---:|---:|---:|\n");
    try writeSupportMetricRow(writer, "Strict title static-surface gate", ctx.report.support_percentages.strict_title_static_surface);
    try writeSupportMetricRow(writer, "Reachable instruction decoder admission", ctx.report.support_percentages.reachable_instruction_decoder_admission);
    try writeSupportMetricRow(writer, "Indirect control-flow resolution", ctx.report.support_percentages.indirect_control_flow_resolution);
    try writeSupportMetricRow(writer, "Non-Mach-O structural validation", ctx.report.support_percentages.non_macho_structural_validation);
    try writeSupportMetricRow(writer, "Collected GoldSrc cross-file reference closure", ctx.report.support_percentages.goldsrc_cross_file_reference_closure);
    try writeSupportMetricRow(writer, "Team Fortress Classic cross-file reference closure", ctx.report.support_percentages.tfc_goldsrc_reference_closure);
    try writeSupportMetricRow(writer, "TFC sprite rectangles valid in every candidate", ctx.report.support_percentages.tfc_sprite_rectangle_availability);
    try writer.writeAll("\nA 100% decoder-admission row means Rosette's raw decoder accepts all instructions in that measured reachable set; it does not establish matching execution semantics. GoldSrc reference closure counts only collected references; separate collection issues remain blockers.\n\n## Full-confidence gate\n\n");
    try writer.writeAll("- Cross-file GoldSrc HUD/weapon sprite manifests and atlas rectangles: `goldsrc-sprite-manifest-dependencies.tsv`\n");
    try writer.writeAll("- GoldSrc KeyValues UI image declarations and local asset candidates: `goldsrc-ui-image-dependencies.tsv`\n");
    try writer.print("- Conditional edges pruned by the bounded constant-state proof: {d} (each exact branch is recorded in `control-flow-issues.tsv`)\n", .{ctx.report.proven_conditional_edges});
    try writer.print("- Reachable edges mapped to an exact Mach-O import-stub slot: {d} (symbol identity is known; Rosette stub dispatch and imported ABI behavior remain unproven)\n", .{totalImportStubEdges(ctx.report.images)});
    try writer.print("- Indirect control-flow edges resolved through an exact Mach-O symbol-pointer slot: {d} (Rosette's pointer-section binder is identified; provider and ABI validation remain separate gates)\n", .{totalImportPointerEdges(ctx.report.images)});
    try writer.print("- Roots independently decoded after linear-sweep boundary gaps: {d}\n", .{totalIndependentlyDecodedRoots(ctx.report.images)});
    try writer.print("- LC_FUNCTION_STARTS entries excluded by the explicit known-data policy: {d} (each address is listed in `control-flow-issues.tsv`)\n", .{totalExcludedKnownDataFunctionStarts(ctx.report.images)});
    try writer.print("- GoldSrc external sequence groups: {d}/{d} dependencies structurally resolved; external animation streams: {d}/{d} validated; collection issues: {d}; retention-bound hits: {d}\n", .{
        ctx.report.goldsrc_sequence_group_dependencies_resolved,
        ctx.report.goldsrc_sequence_group_dependencies,
        ctx.report.goldsrc_external_animation_streams_validated,
        ctx.report.goldsrc_external_animation_streams,
        ctx.report.goldsrc_sequence_group_collection_issues,
        ctx.report.goldsrc_sequence_group_retention_cap_hits,
    });
    try writer.print("- GoldSrc map texture links: {d}/{d} external BSP texture references found in unique listed WAD3 candidates; unresolved textures: {d}; worldspawn WAD paths resolved: {d}/{d}; ambiguous: {d}; conflicts: {d}; resource scans unavailable: {d}\n", .{
        ctx.report.goldsrc_external_bsp_textures_resolved,
        ctx.report.goldsrc_external_bsp_textures,
        ctx.report.goldsrc_external_bsp_textures_unresolved,
        ctx.report.goldsrc_worldspawn_wad_references_resolved,
        ctx.report.goldsrc_worldspawn_wad_references,
        ctx.report.goldsrc_worldspawn_wad_references_ambiguous,
        ctx.report.goldsrc_worldspawn_wad_conflicts,
        ctx.report.goldsrc_resource_collection_issues,
    });
    try writer.print("- GoldSrc entity model/sprite links: {d}/{d} references have a unique structurally validated candidate; unresolved: {d}; collection issues: {d}\n", .{
        ctx.report.goldsrc_entity_model_references_resolved,
        ctx.report.goldsrc_entity_model_references,
        ctx.report.goldsrc_entity_model_references_unresolved,
        ctx.report.goldsrc_entity_model_collection_issues,
    });
    try writer.print("- TFC-only BSP dependency subset: WAD paths {d}/{d}; external textures {d}/{d}; entity model/sprite references {d}/{d} structurally closed\n", .{
        ctx.report.goldsrc_tfc_worldspawn_wad_references_resolved,
        ctx.report.goldsrc_tfc_worldspawn_wad_references,
        ctx.report.goldsrc_tfc_external_bsp_textures_resolved,
        ctx.report.goldsrc_tfc_external_bsp_textures,
        ctx.report.goldsrc_tfc_entity_model_references_resolved,
        ctx.report.goldsrc_tfc_entity_model_references,
    });
    try writer.print("- GoldSrc HUD/weapon sprite manifests: unique candidate + in-bounds rectangle {d}/{d}; all matching candidates structurally valid and in-bounds {d}/{d}; unresolved: {d}; malformed manifests: {d}\n", .{
        ctx.report.goldsrc_sprite_manifest_entries_resolved,
        ctx.report.goldsrc_sprite_manifest_entries,
        ctx.report.goldsrc_sprite_manifest_entries_all_candidates_in_bounds,
        ctx.report.goldsrc_sprite_manifest_entries,
        ctx.report.goldsrc_sprite_manifest_entries_unresolved,
        ctx.report.goldsrc_sprite_manifest_collection_issues,
    });
    try writer.print("- TFC-only sprite manifests: unique candidate + in-bounds rectangle {d}/{d}; every duplicate candidate valid and in-bounds {d}/{d}; unresolved selection/asset cases: {d}\n", .{
        ctx.report.goldsrc_tfc_sprite_manifest_entries_resolved,
        ctx.report.goldsrc_tfc_sprite_manifest_entries,
        ctx.report.goldsrc_tfc_sprite_manifest_entries_all_candidates_in_bounds,
        ctx.report.goldsrc_tfc_sprite_manifest_entries,
        ctx.report.goldsrc_tfc_sprite_manifest_entries_unresolved,
    });
    try writer.print("- GoldSrc KeyValues UI image declarations: unique structurally valid candidates {d}/{d}; unresolved/ambiguous/unvalidated: {d}; collection issues: {d}\n", .{
        ctx.report.goldsrc_keyvalue_ui_image_references_resolved,
        ctx.report.goldsrc_keyvalue_ui_image_references,
        ctx.report.goldsrc_keyvalue_ui_image_references_unresolved,
        ctx.report.goldsrc_keyvalue_ui_image_collection_issues,
    });
    try writer.print("- TFC-only KeyValues UI image declarations: unique structural matches {d}/{d}; unresolved/ambiguous/unvalidated: {d}\n", .{
        ctx.report.goldsrc_tfc_keyvalue_ui_image_references_resolved,
        ctx.report.goldsrc_tfc_keyvalue_ui_image_references,
        ctx.report.goldsrc_tfc_keyvalue_ui_image_references_unresolved,
    });
    if (ctx.report.gate_reasons.len == 0) {
        try writer.writeAll("- None under the analyzer's declared model.\n");
    } else for (ctx.report.gate_reasons) |reason| try writer.print("- {s}\n", .{reason});
    try writer.print("\n## GoldSrc external sequence groups\n\nThe bundle-level resolver checks each external group filename against the scanned regular-file inventory, validates IDSQ v10 headers and declared lengths, then checks each parent sequence's descriptor table and compressed per-bone channel runs. Resolved structural records do not prove the engine's runtime sequence selection or animation output. See `goldsrc-sequence-groups.tsv` for every group link, animation record, and failure.\n\n- Group dependencies resolved: {d}/{d}; unresolved: {d}\n- External animation streams validated: {d}/{d}; invalid or unavailable: {d}\n- Unsafe reference collection issues: {d}; retention-bound hits: {d}\n", .{
        ctx.report.goldsrc_sequence_group_dependencies_resolved,
        ctx.report.goldsrc_sequence_group_dependencies,
        ctx.report.goldsrc_sequence_group_dependencies_unresolved,
        ctx.report.goldsrc_external_animation_streams_validated,
        ctx.report.goldsrc_external_animation_streams,
        ctx.report.goldsrc_external_animation_streams_invalid,
        ctx.report.goldsrc_sequence_group_collection_issues,
        ctx.report.goldsrc_sequence_group_retention_cap_hits,
    });
    try writer.print("\n## GoldSrc external BSP texture dependencies\n\nFor each structurally validated BSP, the resolver identifies texture headers with absent mip pixels, parses worldspawn WAD declarations, matches normalized relative path suffixes first and falls back to basename only when needed, then checks that a unique scanned WAD3 candidate advertises each texture name. A resolved row is a bounded directory-name match only: it does not establish filesystem search order, palette interpretation, texture decoding, or engine rendering. See `goldsrc-texture-dependencies.tsv` for all WAD and external texture rows.\n\n- External texture references: {d}; matched to listed WAD3 candidates: {d}; unresolved: {d}\n- Worldspawn WAD references: {d}; unique valid WAD3 candidates: {d}; unresolved: {d}; ambiguous: {d}; conflicting declarations: {d}\n- Accepted BSP resource scans unavailable: {d}\n", .{
        ctx.report.goldsrc_external_bsp_textures,
        ctx.report.goldsrc_external_bsp_textures_resolved,
        ctx.report.goldsrc_external_bsp_textures_unresolved,
        ctx.report.goldsrc_worldspawn_wad_references,
        ctx.report.goldsrc_worldspawn_wad_references_resolved,
        ctx.report.goldsrc_worldspawn_wad_references_unresolved,
        ctx.report.goldsrc_worldspawn_wad_references_ambiguous,
        ctx.report.goldsrc_worldspawn_wad_conflicts,
        ctx.report.goldsrc_resource_collection_issues,
    });
    try writer.print("\n## GoldSrc entity model and sprite dependencies\n\nThe resolver walks parsed BSP entity dictionaries and records non-inline `model` values. It matches `.mdl` and `.spr` references against inventoried path suffixes and validates candidate structure. It does not infer GoldSrc mount precedence or prove that the runtime model/sprite loader, animation, or renderer consumes the candidate. See `goldsrc-entity-model-dependencies.tsv` for each map/entity reference.\n\n- Entity model references: {d}; unique structurally validated candidates: {d}; unresolved or unproven: {d}\n- Reference collection issues: {d}\n", .{
        ctx.report.goldsrc_entity_model_references,
        ctx.report.goldsrc_entity_model_references_resolved,
        ctx.report.goldsrc_entity_model_references_unresolved,
        ctx.report.goldsrc_entity_model_collection_issues,
    });
    try writer.print("\n## GoldSrc HUD and weapon sprite manifests\n\nThe bounded manifest parser validates the declared record count, fields, safe relative sprite-resource paths, and integer rectangles. Bundle resolution checks every matching `.spr` candidate under GoldSrc `sprites/` directories against the IDSP canvas. A unique in-bounds match closes the static asset link; when multiple candidates exist, the report records whether every variant is structurally valid and in bounds, while leaving active mount selection unresolved. No row proves manifest loading, resolution selection, coordinate scaling, or rendering. See `goldsrc-sprite-manifest-dependencies.tsv` for each record and candidate status.\n\n- Manifest entries: {d}; unique validated sprites with in-bounds rectangles: {d}; all matching candidates validated/in-bounds: {d}; unresolved: {d}; malformed manifests: {d}\n- TFC entries: {d}; unique matches: {d}; all matching candidates validated/in-bounds: {d}; unresolved: {d}\n", .{
        ctx.report.goldsrc_sprite_manifest_entries,
        ctx.report.goldsrc_sprite_manifest_entries_resolved,
        ctx.report.goldsrc_sprite_manifest_entries_all_candidates_in_bounds,
        ctx.report.goldsrc_sprite_manifest_entries_unresolved,
        ctx.report.goldsrc_sprite_manifest_collection_issues,
        ctx.report.goldsrc_tfc_sprite_manifest_entries,
        ctx.report.goldsrc_tfc_sprite_manifest_entries_resolved,
        ctx.report.goldsrc_tfc_sprite_manifest_entries_all_candidates_in_bounds,
        ctx.report.goldsrc_tfc_sprite_manifest_entries_unresolved,
    });
    try writer.print("\n## GoldSrc KeyValues UI image declarations\n\nThe analyzer extracts scalar `image` values from structurally valid `.res` KeyValues documents and resolves them against inventoried `.tga`, `.bmp`, `.lmp`, and `.spr` assets using a bounded relative-path suffix match. A unique structurally valid candidate closes only the file-level lookup. It does not prove the UI loader consumes that key, that the file is selected after mount precedence, or that it is displayed. Missing or ambiguous references are retained as unresolved evidence; they may be conditional UI resources rather than launch-critical assets. See `goldsrc-ui-image-dependencies.tsv` for each declaration.\n\n- Declarations: {d}; unique structurally valid candidates: {d}; unresolved, ambiguous, or unvalidated: {d}; collection issues: {d}\n- TFC declarations: {d}; unique matches: {d}; unresolved, ambiguous, or unvalidated: {d}\n", .{
        ctx.report.goldsrc_keyvalue_ui_image_references,
        ctx.report.goldsrc_keyvalue_ui_image_references_resolved,
        ctx.report.goldsrc_keyvalue_ui_image_references_unresolved,
        ctx.report.goldsrc_keyvalue_ui_image_collection_issues,
        ctx.report.goldsrc_tfc_keyvalue_ui_image_references,
        ctx.report.goldsrc_tfc_keyvalue_ui_image_references_resolved,
        ctx.report.goldsrc_tfc_keyvalue_ui_image_references_unresolved,
    });
    try writer.print("\n## WAVE stream metadata\n\nThe asset pass validates RIFF extents and records the WAVE format tag, channels, rate, alignment, sample width, and data extent. PCM arithmetic consistency is checked; this does not prove the game or Rosette decodes and plays the samples. The legacy missing-pad count is reported separately because GoldSrc files may omit the final RIFF pad byte after odd-sized data. Exact per-file metadata is in `asset-format-findings.tsv`.\n\n- WAVE assets: {d}; format metadata parsed: {d}; PCM: {d}; non-PCM: {d}\n- PCM layouts consistent: {d}/{d}; TFC WAVE assets: {d}; TFC PCM assets: {d}; TFC PCM layouts consistent: {d}/{d}\n- Odd-chunk pad byte omitted: {d} WAVE files; TFC: {d}; these remain legacy-nonconforming, with playback unverified\n", .{
        ctx.report.wave_assets,
        ctx.report.wave_metadata_parsed,
        ctx.report.wave_pcm_assets,
        ctx.report.wave_non_pcm_assets,
        ctx.report.wave_pcm_layout_valid,
        ctx.report.wave_pcm_assets,
        ctx.report.wave_tfc_assets,
        ctx.report.wave_tfc_pcm_assets,
        ctx.report.wave_tfc_pcm_layout_valid,
        ctx.report.wave_tfc_pcm_assets,
        ctx.report.wave_odd_padding_omissions,
        ctx.report.wave_tfc_odd_padding_omissions,
    });
    try writer.writeAll("\n## Confidence boundary\n\nThis report cannot honestly predict 100% runtime confidence from offline static analysis. A perfect result here would mean that every item on the analyzer's declared static surface is understood and has an explicit Rosette support contract. It still cannot prove that every dynamic input, OS service, external device/resource, or end-to-end game path behaves correctly. `STATIC_SURFACE_COVERED` therefore means covered within the modeled static boundary, not guaranteed launch or gameplay.\n\n## Highest-count instruction findings\n\nOccurrences are grouped by analyzer category and mnemonic. Categories beginning with `reachable-` were encountered from a recovered control-flow root; the other categories come from a linear executable-section scan. Linear scans can include embedded data, so use the reachable counts and exact TSV addresses when choosing runtime work.\n\n| Category | Mnemonic | Occurrences | Evidence groups |\n|---|---|---:|---:|\n");
    const issue_summaries = try summarizeIssueClasses(ctx);
    for (issue_summaries[0..@min(issue_summaries.len, 25)]) |summary| {
        try writer.print("| `{s}` | `{s}` | {d} | {d} |\n", .{ summary.category, summary.mnemonic, summary.occurrences, summary.evidence_groups });
    }
    try writer.writeAll("\n## Image inventory and code coverage\n\n| # | Image | SHA-256 | Exec bytes | Excluded data sections / bytes | Function starts | Data-in-code bytes | Decoder accepted / decoded | Reachable decoder accepted / total | Unresolved indirect | Resolved indirect | Import-stub edges | Import-pointer edges | Pruned conditional edges |\n|---:|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|\n");
    for (ctx.report.images) |image| {
        try writer.print("| {d} | `{s}` | `{s}` | {d} | {d} / {d} | {d} | {d} | {d}/{d} | {d}/{d} | {d} | {d} | {d} | {d} | {d} |\n", .{
            image.index,                                                     image.path,                                                                          image.sha256,                      image.executable_bytes,
            image.known_data_sections_excluded,                              image.known_data_section_bytes_excluded,                                             image.function_start_count,        image.data_in_code_bytes,
            image.raw_supported_instructions,                                image.decoded_instructions,                                                          image.reachable_supported,         image.reachable_instructions,
            image.reachable_indirect_calls + image.reachable_indirect_jumps, image.statically_resolved_indirect_calls + image.statically_resolved_indirect_jumps, image.reachable_import_stub_edges, image.resolved_import_pointer_edges,
            image.proven_conditional_edges,
        });
    }
    try writer.writeAll("\n## Unsupported instruction classes\n\n| Image | Section | Category | Mnemonic | Count | First address | Reason |\n|---:|---:|---|---|---:|---:|---|\n");
    for (ctx.report.instruction_issues) |issue| {
        try writer.print("| {d} | {d} | `{s}` | `{s}` | {d} | `0x{X:0>8}` | {s} |\n", .{
            issue.image_index, issue.section_index, issue.category, issue.mnemonic,
            issue.occurrences, issue.examples[0],   issue.reason,
        });
    }
    try writer.writeAll("\n## Opaque file categories\n\n| Extension | Classification | Files | Bytes | Example |\n|---|---|---:|---:|---|\n");
    for (ctx.report.asset_groups) |asset| try writer.print("| `{s}` | {s} | {d} | {d} | `{s}` |\n", .{ asset.extension, asset.kind, asset.files, asset.bytes, asset.first_example });
    try writer.writeAll("\n## Per-image dependency and import findings\n\n");
    for (ctx.report.images) |image| {
        try writer.print("### `{s}`\n\n- undefined external symbols: {d}; local providers found: {d}; unresolved: {d}\n- dynamic-loader imports (`dlopen`/`dlsym` family): {d}\n- unhandled Mach-O load commands: {d}\n", .{
            image.path,
            image.undefined_external_symbols,
            image.local_symbol_resolutions,
            image.unresolved_external_symbols,
            image.dynamic_loader_imports,
            image.unhandled_load_commands.len,
        });
        if (image.min_os_version) |version| try writer.print("- declared minimum macOS version (packed): `0x{X:0>8}`\n", .{version});
        if (image.sdk_version) |version| try writer.print("- declared SDK version (packed): `0x{X:0>8}`\n", .{version});
        if (image.build_platform) |platform| try writer.print("- LC_BUILD_VERSION platform: {d}\n", .{platform});
        if (image.dylib_id) |name| try writer.print("- install name: `{s}`\n", .{name});
        if (image.uuid) |id| try writer.print("- UUID: `{s}`\n", .{id});
        if (image.dylinker_path) |path| try writer.print("- declared dynamic linker: `{s}` (cataloged; Rosette uses its own loader)\n", .{path});
        if (image.source_version) |version| try writer.print("- source version: `0x{X:0>16}`\n", .{version});
        if (image.code_signature) |signature| try writer.print("- code-signature range: file offset `0x{X:0>8}`, {d} bytes (range checked; signature not validated)\n", .{ signature.offset, signature.size });
        if (image.segment_split_info) |split_info| try writer.print("- segment-split metadata: file offset `0x{X:0>8}`, {d} bytes (cataloged but not applied)\n", .{ split_info.offset, split_info.size });
        for (image.rpaths) |rpath| try writer.print("- LC_RPATH: `{s}` (only supported tokens/absolute forms are expanded; relative/nested forms can be rejected, and selected dylib resolution remains unverified)\n", .{rpath});
        for (image.dyld_environment) |entry| try writer.print("- LC_DYLD_ENVIRONMENT: `{s}` (not applied)\n", .{entry});
        try writer.print("- function-start roots: {d}; LC_DATA_IN_CODE records: {d}; unmapped records: {d}\n", .{ image.function_start_count, image.data_in_code_range_count, image.unmapped_data_in_code_ranges });
        try writer.print("- roots independently decoded after linear-sweep boundary gaps: {d}\n", .{image.independently_decoded_roots});
        try writer.print("- Mach-O header symbols excluded from CFG roots: {d}\n", .{image.non_code_symbol_roots});
        try writer.print("- function-start metadata in excluded known-data sections: {d}\n", .{image.function_start_roots_excluded_known_data});
        try writer.print("- reachable edges mapped to import stubs: {d} (import name known; runtime stub dispatch and ABI remain unproven)\n", .{image.reachable_import_stub_edges});
        try writer.print("- indirect edges resolved through import pointers: {d} (provider and ABI remain unproven)\n", .{image.resolved_import_pointer_edges});
        for (image.dependencies) |dependency| try writer.print("- dependency `{s}`: {s}{s}\n", .{ dependency.name, dependency.provider, if (dependency.weak) " (weak)" else "" });
        if (image.parse_error) |parse_error| try writer.print("- parse issue: {s}\n", .{parse_error});
        try writer.writeByte('\n');
    }
    try writer.writeAll("## Interpretation\n\nThis audit is a prediction over a bounded static snapshot, not a proof that gameplay will launch. The instruction comparison measures whether Capstone can decode bytes and whether Rosette's raw decoder classifies them as executable; it does not establish that the selected Mach-O runtime implements every operation with matching state effects. Structural asset checks validate only bounded file-format invariants. They do not prove Rosette has the matching consumer, image/audio decoder, or resource-loading behavior. The static-surface gate requires the scanned image/dependency/data surface to map to known Rosette behavior and no reachable unsupported or unresolved cases. Dynamic loading, indirect control flow, system APIs, external state, unverified imports/ABIs, and assets not assigned a compatibility contract prevent a 100% runtime-confidence claim.\n");
    const bytes = allocating.written();
    try dir.writeFile(io, .{ .sub_path = "report.md", .data = bytes });
}

test "full-confidence gate is not inferred from an empty reachable trace" {
    const report = Report{
        .root = "/fixture",
        .host_architecture = "aarch64",
        .gate_reasons = &.{},
        .images = &.{},
        .instruction_issues = &.{},
        .asset_groups = &.{},
        .exports_in_scan = 0,
    };
    try std.testing.expect(!report.full_confidence_gate_passed);
    try std.testing.expectEqualStrings("BLOCKED", report.full_confidence_prediction);
}

test "import stub target requires an exact slot and external indirect symbol" {
    const testing = std.testing;
    const sections = [_]loader.Section{.{
        .name = @constCast("__jump_table"),
        .segment_name = @constCast("__IMPORT"),
        .addr = 0x1000,
        .size = 10,
        .offset = 0,
        .flags = loader.s_symbol_stubs,
        .indirect_index = 0,
        .reserved2 = 5,
    }};
    const indirect_symbols = [_]u32{ 0, 0 };
    const symbols = [_]loader.Symbol{.{
        .name = "_ImportedFunction",
        .kind = loader.n_ext,
        .section = 0,
        .description = 0,
        .value = 0,
    }};

    const resolved = resolveImportStubTarget(&sections, &indirect_symbols, &symbols, 0x1005).?;
    try testing.expectEqual(@as(u32, 1), resolved.section_index);
    try testing.expectEqual(@as(u32, 1), resolved.slot_index);
    try testing.expectEqual(@as(u32, 1), resolved.indirect_symbol_index);
    try testing.expectEqualStrings("_ImportedFunction", resolved.symbol.name);
    try testing.expect(resolveImportStubTarget(&sections, &indirect_symbols, &symbols, 0x1006) == null);
    try testing.expect(resolveImportStubTarget(&sections, &indirect_symbols, &symbols, 0x0fff) == null);

    const local_indirect = [_]u32{loader.indirect_symbol_local};
    try testing.expect(resolveImportStubTarget(&sections, &local_indirect, &symbols, 0x1000) == null);
    const out_of_range_indirect = [_]u32{1};
    try testing.expect(resolveImportStubTarget(&sections, &out_of_range_indirect, &symbols, 0x1000) == null);
}

test "indirect import pointer resolution requires an exact external pointer slot" {
    const testing = std.testing;
    const sections = [_]loader.Section{.{
        .name = @constCast("__la_symbol_ptr"),
        .segment_name = @constCast("__DATA"),
        .addr = 0x2000,
        .size = 8,
        .offset = 0,
        .flags = loader.s_lazy_symbol_pointers,
        .indirect_index = 0,
        .reserved2 = 0,
    }};
    const indirect_symbols = [_]u32{ 0, 0 };
    const symbols = [_]loader.Symbol{.{
        .name = "_ImportedFunction",
        .kind = loader.n_ext,
        .section = 0,
        .description = 0,
        .value = 0,
    }};

    const resolved = resolveImportPointerAtAddress(&sections, &indirect_symbols, &symbols, 0x2004).?;
    try testing.expectEqual(@as(u32, 1), resolved.section_index);
    try testing.expectEqual(@as(u32, 1), resolved.slot_index);
    try testing.expectEqual(@as(u32, 1), resolved.indirect_symbol_index);
    try testing.expectEqualStrings("_ImportedFunction", resolved.symbol.name);
    try testing.expect(resolveImportPointerAtAddress(&sections, &indirect_symbols, &symbols, 0x2005) == null);
    try testing.expect(resolveImportPointerAtAddress(&sections, &indirect_symbols, &symbols, 0x1fff) == null);

    const local_indirect = [_]u32{loader.indirect_symbol_local};
    try testing.expect(resolveImportPointerAtAddress(&sections, &local_indirect, &symbols, 0x2000) == null);
    const absolute_indirect = [_]u32{loader.indirect_symbol_abs};
    try testing.expect(resolveImportPointerAtAddress(&sections, &absolute_indirect, &symbols, 0x2000) == null);
}
