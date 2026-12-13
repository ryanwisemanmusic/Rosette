schema_version = 1
name = "V_CMPX_CLASS_F64"
source_isa = "amd_gfx10_1"
target_isa = "metal_msl"
format = "VOPC"
opcode = "0x0b8"
category = "floating_point_class_test"
operands = ["SRC0:u9 (IEEE-754 binary64 operand selected by the encoded operand class; VGPR encoding uses a register pair)", "SRC1:u8 (VGPR numeric-class mask operand; low ten bits select classes)"]
reads = ["SRC0", "SRC1", "EXEC"]
writes = ["EXEC"]
side_effects = ["active_wave_mask_update"]
encoding = "word[31:25]=0b111110, OP=word[24:17], SRC1=word[16:9], SRC0=word[8:0]"
semantic = "EXEC[lane] = any class selected by SRC1 bits [9:0] matches SRC0: bit 0 signaling NaN, 1 quiet NaN, 2 negative infinity, 3 negative normal, 4 negative denormal, 5 negative zero, 6 positive zero, 7 positive denormal, 8 positive normal, 9 positive infinity."
lowering = "decoder_only"
classified_in_this_pass = true
validation = ["AMD RDNA Shader ISA VOPC opcode table", "AMD RDNA 2 ISA cross-check where the opcode family is shared", "LLVM GFX10 assembler syntax/opcode table"]
value_type = "f64"
predicate = "class"
mask_destination = "exec"
