schema_version = 1
name = "V_NOP"
source_isa = "amd_gfx10_1"
target_isa = "metal_msl"
format = "VOP3A"
opcode = "0x180"
category = "control"
operands = ["VOP3A source fields retained for exact instruction length"]
reads = []
writes = []
side_effects = []
encoding = "word[31:26]=0b110101, opcode=VOP1 opcode 0 + 0x180; unused source fields can still carry the shared literal dword"
semantic = "VOP1 V_NOP encoded in the VOP3A format; no register or memory state is changed."
lowering = "alu_compute_msl_v1"
classified_in_this_pass = true
validation = ["AMD RDNA ISA guide VOP1 using VOP3 encoding", "RDNA1 stream-boundary and MSL lowering tests"]
