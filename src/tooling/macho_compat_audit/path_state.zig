//! Small fail-closed abstract state used to prune only proven x86 branches.
//!
//! This is intentionally not a general symbolic executor. It tracks exact
//! 32-bit constants, a few EBP-relative stack slots, and CPUID results from
//! Rosette's current guest contract. Any unsupported write or ambiguous
//! memory effect discards the affected facts so the audit over-approximates
//! reachability instead of hiding a possible path.

const std = @import("std");
const raw = @import("x86_guest").raw_decoder;
const Register = @import("x86_guest").register_mapping.Register;

const Known = struct {
    valid: bool = false,
    value: u32 = 0,
};

const Slot = struct {
    key: u64 = 0,
    value: Known = .{},
};

const Flags = struct {
    cf: ?bool = null,
    pf: ?bool = null,
    zf: ?bool = null,
    sf: ?bool = null,
    of: ?bool = null,
};

pub const State = struct {
    registers: [8]u32 = [_]u32{0} ** 8,
    known_registers: u8 = 0,
    flags: Flags = .{},
    memory: [16]Slot = [_]Slot{.{}} ** 16,
    shadow_stack: [8]Known = [_]Known{.{}} ** 8,
    shadow_stack_len: u4 = 0,
    frame_established: bool = false,
    frame_escaped: bool = false,

    const Self = @This();

    /// A direct call begins a new abstract function context. Caller registers,
    /// flags and EBP-relative locals are not facts about the callee's frame;
    /// arguments and callee-saved registers remain unknown until explicitly
    /// modeled by the calling convention.
    pub fn functionEntry() Self {
        return .{};
    }

    /// Resolve only indirect near control transfers whose destination is an
    /// exact register value or a value in the current, non-escaped EBP frame.
    /// Arbitrary memory operands (including globals and table entries) are
    /// intentionally excluded because this state does not model aliasing or
    /// concurrent writes to them.
    pub fn indirectTarget(self: *const Self, decoded: raw.DecodedInstruction) ?u32 {
        if (decoded.width != .bits32) return null;
        if (decoded.op != .group5_call and decoded.op != .group5_jmp) return null;
        const operand = decoded.operand orelse return null;
        return switch (operand) {
            .reg => |register| self.get(register),
            .mem => |address| blk: {
                if (!self.frame_established or self.frame_escaped) break :blk null;
                if (address.base != .ebp or address.index != null or address.absolute != null) break :blk null;
                break :blk self.readMemory(address);
            },
        };
    }

    pub fn condition(self: *const Self, code: u4) ?bool {
        const cf = self.flags.cf;
        const pf = self.flags.pf;
        const zf = self.flags.zf;
        const sf = self.flags.sf;
        const of = self.flags.of;
        return switch (code) {
            0x0 => of,
            0x1 => not(of),
            0x2 => cf,
            0x3 => not(cf),
            0x4 => zf,
            0x5 => not(zf),
            0x6 => orKnown(cf, zf),
            0x7 => andKnown(not(cf), not(zf)),
            0x8 => sf,
            0x9 => not(sf),
            0xA => pf,
            0xB => not(pf),
            0xC => xorKnown(sf, of),
            0xD => equalKnown(sf, of),
            0xE => orKnown(zf, xorKnown(sf, of)),
            0xF => andKnown(not(zf), equalKnown(sf, of)),
        };
    }

    /// Apply one instruction's exact effect when it belongs to the modeled
    /// subset. Returns false when facts had to be discarded conservatively.
    pub fn observe(self: *Self, decoded: raw.DecodedInstruction) bool {
        self.trackFramePointerUse(decoded);
        switch (decoded.op) {
            .nop, .jmp_rel, .jcc_rel, .ret => return true,
            .cpuid => {
                const leaf = self.get(.eax) orelse {
                    self.set(.eax, null);
                    self.set(.ebx, null);
                    self.set(.ecx, null);
                    self.set(.edx, null);
                    return true;
                };
                // Mirror execution_engine's CPUID policy exactly: this guest
                // contract hides optional SIMD, AVX, OSXSAVE, and hypervisor
                // features. In particular leaf 1 ECX bit 27 is clear.
                self.set(.eax, 0);
                self.set(.ebx, 0);
                self.set(.ecx, 0);
                self.set(.edx, 0);
                switch (leaf) {
                    0 => {
                        self.set(.eax, 1);
                        self.set(.ebx, 0x756E_6547);
                        self.set(.ecx, 0x6C65_746E);
                        self.set(.edx, 0x4965_6E69);
                    },
                    1 => {
                        self.set(.eax, 0x0000_0600);
                        self.set(.edx, 0x0000_0001);
                    },
                    0x8000_0000 => self.set(.eax, 0x8000_0000),
                    else => {},
                }
                return true;
            },
            .mov_reg_imm => {
                if (decoded.width != .bits32) return self.forget();
                const destination = decoded.register orelse return self.forget();
                self.set(destination, decoded.immediate);
                return true;
            },
            .mov_rm => {
                if (decoded.width != .bits32) return self.forget();
                const reg = decoded.register orelse return self.forget();
                const operand = decoded.operand orelse return self.forget();
                if ((decoded.opcode & 0x2) != 0) {
                    self.set(reg, self.read(operand));
                } else {
                    self.write(operand, wrapKnown(self.get(reg)));
                }
                return true;
            },
            .mov_immediate_rm => {
                if (decoded.width != .bits32) return self.forget();
                const operand = decoded.operand orelse return self.forget();
                self.write(operand, .{ .valid = true, .value = decoded.immediate });
                return true;
            },
            .binary => return self.observeBinary(decoded),
            .binary_immediate => return self.observeBinaryImmediate(decoded),
            .push_reg => {
                const register = decoded.register orelse return self.forget();
                self.push(wrapKnown(self.get(register)));
                return true;
            },
            .push_imm => {
                self.push(.{ .valid = true, .value = decoded.immediate });
                return true;
            },
            .pop_reg => {
                const destination = decoded.register orelse return self.forget();
                self.set(destination, self.pop());
                return true;
            },
            .call_rel => {
                // Ordinary calls preserve EBP-relative locals but can change
                // caller-saved registers, flags, and reachable global memory.
                // call-next/pop is the common PIC idiom and has an exact local
                // effect that is safe to retain.
                if (decoded.target == decoded.address + decoded.len) {
                    self.push(.{ .valid = true, .value = decoded.address + decoded.len });
                } else {
                    // Under the i386 frame convention, an EBP-relative local
                    // is private unless its address escapes. Writes through
                    // unknown pointers may alias it after escape, so retain
                    // frame locals only while the escape bit stays clear.
                    self.forgetCallClobbers();
                }
                return true;
            },
            else => return self.forget(),
        }
    }

    fn observeBinary(self: *Self, decoded: raw.DecodedInstruction) bool {
        if (decoded.width != .bits32) return self.forget();
        const op = decoded.binary_op orelse return self.forget();
        const reg = decoded.register orelse return self.forget();
        const operand = decoded.operand orelse return self.forget();
        const register_destination = (decoded.opcode & 0x2) != 0;
        if (op == .bit_xor) switch (operand) {
            .reg => |source| if (source == reg) {
                self.set(reg, 0);
                self.setLogicalFlags(0);
                return true;
            },
            .mem => {},
        };
        const lhs = if (register_destination) self.get(reg) else self.read(operand);
        const rhs = if (register_destination) self.read(operand) else self.get(reg);
        if (lhs == null or rhs == null) {
            // CMP/TEST only affect flags; a non-constant operand must not
            // erase unrelated CPUID or stack facts. Read-modify-write ops
            // also invalidate their destination because its new value is
            // unknown.
            if (op == .cmp or op == .test_bits) {
                self.flags = .{};
            } else {
                self.invalidate(if (register_destination) .{ .reg = reg } else operand);
                self.flags = .{};
            }
            return true;
        }
        const a = lhs.?;
        const b = rhs.?;
        switch (op) {
            .cmp => self.setCompareFlags(a, b),
            .test_bits => self.setLogicalFlags(a & b),
            .bit_and => {
                const result = a & b;
                self.setLogicalFlags(result);
                if (register_destination) self.set(reg, result) else self.write(operand, .{ .valid = true, .value = result });
            },
            .bit_or => {
                const result = a | b;
                self.setLogicalFlags(result);
                if (register_destination) self.set(reg, result) else self.write(operand, .{ .valid = true, .value = result });
            },
            .bit_xor => {
                const result = a ^ b;
                self.setLogicalFlags(result);
                if (register_destination) self.set(reg, result) else self.write(operand, .{ .valid = true, .value = result });
            },
            .add => {
                const wide = @as(u64, a) + b;
                const result: u32 = @truncate(wide);
                self.setArithmeticFlags(a, b, result, wide > std.math.maxInt(u32), false);
                if (register_destination) self.set(reg, result) else self.write(operand, .{ .valid = true, .value = result });
            },
            .sub => {
                const result = a -% b;
                self.setArithmeticFlags(a, b, result, a < b, true);
                if (register_destination) self.set(reg, result) else self.write(operand, .{ .valid = true, .value = result });
            },
            else => return self.forget(),
        }
        return true;
    }

    fn observeBinaryImmediate(self: *Self, decoded: raw.DecodedInstruction) bool {
        if (decoded.width != .bits32) return self.forget();
        const op = decoded.binary_op orelse return self.forget();
        const operand = decoded.operand orelse return self.forget();
        const lhs = self.read(operand) orelse {
            if (op == .cmp or op == .test_bits) {
                self.flags = .{};
            } else {
                self.invalidate(operand);
                self.flags = .{};
            }
            return true;
        };
        const rhs = decoded.immediate;
        switch (op) {
            .cmp => self.setCompareFlags(lhs, rhs),
            .test_bits => self.setLogicalFlags(lhs & rhs),
            .bit_and => {
                const result = lhs & rhs;
                self.setLogicalFlags(result);
                self.write(operand, .{ .valid = true, .value = result });
            },
            .bit_or => {
                const result = lhs | rhs;
                self.setLogicalFlags(result);
                self.write(operand, .{ .valid = true, .value = result });
            },
            .bit_xor => {
                const result = lhs ^ rhs;
                self.setLogicalFlags(result);
                self.write(operand, .{ .valid = true, .value = result });
            },
            .add => {
                const wide = @as(u64, lhs) + rhs;
                const result: u32 = @truncate(wide);
                self.setArithmeticFlags(lhs, rhs, result, wide > std.math.maxInt(u32), false);
                self.write(operand, .{ .valid = true, .value = result });
            },
            .sub => {
                const result = lhs -% rhs;
                self.setArithmeticFlags(lhs, rhs, result, lhs < rhs, true);
                self.write(operand, .{ .valid = true, .value = result });
            },
            else => return self.forget(),
        }
        return true;
    }

    fn setCompareFlags(self: *Self, lhs: u32, rhs: u32) void {
        const result = lhs -% rhs;
        self.setArithmeticFlags(lhs, rhs, result, lhs < rhs, true);
    }

    fn setArithmeticFlags(self: *Self, lhs: u32, rhs: u32, result: u32, carry: bool, subtract: bool) void {
        const sign = @as(u32, 1) << 31;
        self.flags.cf = carry;
        self.flags.pf = evenParity(@truncate(result));
        self.flags.zf = result == 0;
        self.flags.sf = (result & sign) != 0;
        self.flags.of = if (subtract)
            (((lhs ^ rhs) & (lhs ^ result) & sign) != 0)
        else
            (((~(lhs ^ rhs)) & (lhs ^ result) & sign) != 0);
    }

    fn setLogicalFlags(self: *Self, result: u32) void {
        self.flags.cf = false;
        self.flags.pf = evenParity(@truncate(result));
        self.flags.zf = result == 0;
        self.flags.sf = (result & 0x8000_0000) != 0;
        self.flags.of = false;
    }

    fn read(self: *const Self, operand: raw.Rm32) ?u32 {
        return switch (operand) {
            .reg => |register| self.get(register),
            .mem => |address| self.readMemory(address),
        };
    }

    fn write(self: *Self, operand: raw.Rm32, value: Known) void {
        switch (operand) {
            .reg => |register| self.set(register, if (value.valid) value.value else null),
            .mem => |address| self.writeMemory(address, value),
        }
    }

    fn readMemory(self: *const Self, address: raw.EffectiveAddress) ?u32 {
        const key = self.memoryKey(address) orelse return null;
        for (self.memory) |slot| if (slot.key == key and slot.value.valid) return slot.value.value;
        return null;
    }

    fn writeMemory(self: *Self, address: raw.EffectiveAddress, value: Known) void {
        const key = self.memoryKey(address) orelse {
            self.invalidateUnknownMemory();
            return;
        };
        var empty: ?*Slot = null;
        for (&self.memory) |*slot| {
            if (slot.key == key) {
                slot.value = value;
                return;
            }
            if (!slot.value.valid and empty == null) empty = slot;
        }
        if (empty) |slot| {
            slot.key = key;
            slot.value = value;
        } else {
            // A full abstract store cannot safely retain arbitrary aliases.
            for (&self.memory) |*slot| slot.value = .{};
        }
    }

    fn memoryKey(self: *const Self, address: raw.EffectiveAddress) ?u64 {
        if (address.base == .ebp and address.index == null and address.absolute == null) {
            const displacement: u32 = @bitCast(address.displacement);
            return (@as(u64, 1) << 63) | @as(u64, displacement);
        }
        var value: u32 = address.absolute orelse 0;
        if (address.base) |base| value +%= self.get(base) orelse return null;
        if (address.index) |index| value +%= (self.get(index) orelse return null) *% @as(u32, address.scale);
        value +%= @bitCast(address.displacement);
        return value;
    }

    fn invalidate(self: *Self, operand: raw.Rm32) void {
        switch (operand) {
            .reg => |register| self.set(register, null),
            .mem => |address| {
                const key = self.memoryKey(address) orelse {
                    self.invalidateUnknownMemory();
                    return;
                };
                for (&self.memory) |*slot| {
                    if (slot.key == key) slot.value = .{};
                }
            },
        }
    }

    fn invalidateUnknownMemory(self: *Self) void {
        for (&self.memory) |*slot| {
            if (self.frame_escaped or !isStackKey(slot.key)) slot.value = .{};
        }
    }

    fn forgetCallClobbers(self: *Self) void {
        self.known_registers = 0;
        self.flags = .{};
        for (&self.memory) |*slot| {
            if (self.frame_escaped or !isStackKey(slot.key)) slot.value = .{};
        }
    }

    fn trackFramePointerUse(self: *Self, decoded: raw.DecodedInstruction) void {
        if (decoded.op == .mov_rm and decoded.width == .bits32) {
            const register = decoded.register orelse return;
            const operand = decoded.operand orelse return;
            const register_to_rm = (decoded.opcode & 0x2) == 0;
            const source = if (register_to_rm) RegisterRef{ .reg = register } else operandRef(operand);
            const destination = if (register_to_rm) operandRef(operand) else RegisterRef{ .reg = register };
            const source_frame = source.frameRegister();
            const destination_register = destination.register();

            if (destination_register == .ebp and source_registerIs(source, .esp)) {
                self.frame_established = true;
                return;
            }
            if (destination_register == .esp and source_registerIs(source, .ebp)) {
                self.frame_established = false;
                return;
            }
            if (source_frame and destination_register != .ebp and destination_register != .esp) {
                self.frame_escaped = true;
            }
            if (destination_register == .ebp) {
                self.frame_established = false;
                self.frame_escaped = true;
            }
            if (destination_register == .esp and !source_registerIs(source, .ebp)) self.frame_escaped = true;
            if (destination.is_memory() and source_frame) self.frame_escaped = true;
            return;
        }

        if (decoded.op == .lea) {
            const destination = decoded.register orelse return;
            const operand = decoded.operand orelse return;
            const address = switch (operand) {
                .reg => return,
                .mem => |value| value,
            };
            const from_frame = address.base == .ebp or address.base == .esp or
                address.index == .ebp or address.index == .esp;
            if (!from_frame) return;
            if (destination == .esp or destination == .ebp) {
                self.frame_established = false;
            }
            self.frame_escaped = true;
            return;
        }

        if (decoded.op == .push_reg) {
            if (self.frame_established and (decoded.register == .ebp or decoded.register == .esp)) {
                self.frame_escaped = true;
            }
            return;
        }

        if (decoded.op == .mov_reg_imm) {
            if (decoded.register == .ebp) {
                self.frame_established = false;
                self.frame_escaped = true;
            } else if (decoded.register == .esp) {
                self.frame_escaped = true;
            }
            return;
        }

        if (decoded.op == .binary) {
            const register = decoded.register orelse return;
            const operand = decoded.operand orelse return;
            const op = decoded.binary_op orelse return;
            const register_to_rm = (decoded.opcode & 0x2) == 0;
            const source = if (register_to_rm) RegisterRef{ .reg = register } else operandRef(operand);
            const destination = if (register_to_rm) operandRef(operand) else RegisterRef{ .reg = register };
            const destination_register = destination.register();

            if (destination_register == .ebp) {
                self.frame_established = false;
                self.frame_escaped = true;
            } else if (destination_register == .esp and source_registerIs(source, .ebp)) {
                self.frame_established = false;
            } else if (destination.is_memory() and source.frameRegister() and op != .cmp and op != .test_bits) {
                // Reading an EBP-relative operand does not expose the frame.
                // Storing the frame pointer value into memory does, unless
                // this instruction is compare/test (which never writes).
                self.frame_escaped = true;
            }
            return;
        }

        if (decoded.op == .binary_immediate) {
            // The encoded ModRM.reg field is an opcode extension here, not a
            // register operand. Only an actual EBP/ESP r/m destination can
            // replace the active frame/stack pointer.
            if (decoded.operand) |operand| switch (operand) {
                .reg => |register| {
                    if (register == .ebp) {
                        self.frame_established = false;
                        self.frame_escaped = true;
                    } else if (register == .esp) {
                        self.frame_established = false;
                    }
                },
                .mem => {},
            };
            return;
        }

        if ((decoded.op == .inc_reg or decoded.op == .dec_reg) and decoded.register != null) {
            const destination = decoded.register.?;
            if (destination == .ebp) {
                self.frame_established = false;
                self.frame_escaped = true;
            } else if (destination == .esp) self.frame_established = false;
        }
    }

    /// Meet/join at a control-flow merge: retain a fact only when both
    /// incoming paths agree. This keeps branch pruning sound for the
    /// recovered direct CFG.
    pub fn merge(self: *Self, other: Self) bool {
        const before = self.*;
        self.known_registers &= other.known_registers;
        for (0..self.registers.len) |i| {
            const bit = @as(u8, 1) << @as(u3, @intCast(i));
            if ((self.known_registers & bit) != 0 and self.registers[i] != other.registers[i]) {
                self.known_registers &= ~bit;
            }
        }
        self.flags.cf = meetBool(self.flags.cf, other.flags.cf);
        self.flags.pf = meetBool(self.flags.pf, other.flags.pf);
        self.flags.zf = meetBool(self.flags.zf, other.flags.zf);
        self.flags.sf = meetBool(self.flags.sf, other.flags.sf);
        self.flags.of = meetBool(self.flags.of, other.flags.of);
        self.frame_established = self.frame_established and other.frame_established;
        self.frame_escaped = self.frame_escaped or other.frame_escaped;

        var merged_memory: [16]Slot = [_]Slot{.{}} ** 16;
        var merged_count: usize = 0;
        for (self.memory) |left| {
            if (!left.value.valid) continue;
            for (other.memory) |right| {
                if (right.value.valid and left.key == right.key and left.value.value == right.value.value) {
                    merged_memory[merged_count] = left;
                    merged_count += 1;
                    break;
                }
            }
        }
        self.memory = merged_memory;

        if (self.shadow_stack_len != other.shadow_stack_len) {
            self.shadow_stack_len = 0;
        } else {
            for (0..self.shadow_stack_len) |i| {
                const left = self.shadow_stack[i];
                const right = other.shadow_stack[i];
                if (!left.valid or !right.valid or left.value != right.value) self.shadow_stack[i] = .{};
            }
        }
        return !self.eql(before);
    }

    pub fn eql(self: *const Self, other: Self) bool {
        if (self.known_registers != other.known_registers or
            !std.meta.eql(self.flags, other.flags) or
            self.shadow_stack_len != other.shadow_stack_len or
            self.frame_established != other.frame_established or
            self.frame_escaped != other.frame_escaped) return false;
        for (0..self.registers.len) |i| {
            const bit = @as(u8, 1) << @as(u3, @intCast(i));
            if ((self.known_registers & bit) != 0 and self.registers[i] != other.registers[i]) return false;
        }
        for (self.memory) |left| {
            if (!left.value.valid) continue;
            var found = false;
            for (other.memory) |right| {
                if (right.value.valid and left.key == right.key and left.value.value == right.value.value) {
                    found = true;
                    break;
                }
            }
            if (!found) return false;
        }
        for (other.memory) |right| {
            if (!right.value.valid) continue;
            var found = false;
            for (self.memory) |left| {
                if (left.value.valid and left.key == right.key and left.value.value == right.value.value) {
                    found = true;
                    break;
                }
            }
            if (!found) return false;
        }
        for (0..self.shadow_stack_len) |i| {
            if (!std.meta.eql(self.shadow_stack[i], other.shadow_stack[i])) return false;
        }
        return true;
    }

    fn set(self: *Self, register: Register, value: ?u32) void {
        const index: u3 = @intCast(@intFromEnum(register));
        const bit = @as(u8, 1) << index;
        if (value) |known| {
            self.registers[index] = known;
            self.known_registers |= bit;
        } else {
            self.known_registers &= ~bit;
        }
    }

    fn get(self: *const Self, register: Register) ?u32 {
        const index: u3 = @intCast(@intFromEnum(register));
        if ((self.known_registers & (@as(u8, 1) << index)) == 0) return null;
        return self.registers[index];
    }

    fn push(self: *Self, value: Known) void {
        if (self.shadow_stack_len == self.shadow_stack.len) {
            self.shadow_stack_len = 0;
            return;
        }
        self.shadow_stack[self.shadow_stack_len] = value;
        self.shadow_stack_len += 1;
    }

    fn pop(self: *Self) ?u32 {
        if (self.shadow_stack_len == 0) return null;
        self.shadow_stack_len -= 1;
        const value = self.shadow_stack[self.shadow_stack_len];
        return if (value.valid) value.value else null;
    }

    fn forget(self: *Self) bool {
        self.known_registers = 0;
        self.flags = .{};
        self.memory = [_]Slot{.{}} ** 16;
        self.shadow_stack_len = 0;
        self.frame_established = false;
        return false;
    }
};

const RegisterRef = union(enum) {
    reg: Register,
    mem,

    fn register(self: RegisterRef) ?Register {
        return switch (self) {
            .reg => |value| value,
            .mem => null,
        };
    }

    fn is_memory(self: RegisterRef) bool {
        return switch (self) {
            .reg => false,
            .mem => true,
        };
    }

    fn frameRegister(self: RegisterRef) bool {
        return switch (self) {
            .reg => |value| value == .ebp or value == .esp,
            .mem => false,
        };
    }
};

fn operandRef(operand: raw.Rm32) RegisterRef {
    return switch (operand) {
        .reg => |register| .{ .reg = register },
        .mem => .mem,
    };
}

fn source_registerIs(source: RegisterRef, wanted: Register) bool {
    return if (source.register()) |register| register == wanted else false;
}

fn operandHasFrameRegister(operand: raw.Rm32) bool {
    return switch (operand) {
        .reg => |register| register == .ebp or register == .esp,
        .mem => |address| address.base == .ebp or address.base == .esp or address.index == .ebp or address.index == .esp,
    };
}

fn isStackKey(key: u64) bool {
    return (key >> 63) != 0;
}

fn wrapKnown(value: ?u32) Known {
    return if (value) |known_value| .{ .valid = true, .value = known_value } else .{};
}

fn evenParity(value: u8) bool {
    return (@popCount(value) & 1) == 0;
}

fn meetBool(lhs: ?bool, rhs: ?bool) ?bool {
    if (lhs != null and lhs == rhs) return lhs;
    return null;
}

fn not(value: ?bool) ?bool {
    return if (value) |known| !known else null;
}

fn andKnown(lhs: ?bool, rhs: ?bool) ?bool {
    if (lhs == false or rhs == false) return false;
    if (lhs == true and rhs == true) return true;
    return null;
}

fn orKnown(lhs: ?bool, rhs: ?bool) ?bool {
    if (lhs == true or rhs == true) return true;
    if (lhs == false and rhs == false) return false;
    return null;
}

fn xorKnown(lhs: ?bool, rhs: ?bool) ?bool {
    if (lhs) |left| if (rhs) |right| return left != right;
    return null;
}

fn equalKnown(lhs: ?bool, rhs: ?bool) ?bool {
    if (lhs) |left| if (rhs) |right| return left == right;
    return null;
}

test "modeled CPUID contract proves OSXSAVE bit clear through a stack spill" {
    const decoder = raw;
    var state: State = .{};
    const sequence = [_][]const u8{
        &.{ 0xB8, 1, 0, 0, 0 }, // mov eax,1
        &.{ 0x31, 0xC9 }, // xor ecx,ecx
        &.{ 0x0F, 0xA2 }, // cpuid
        &.{ 0x89, 0x4D, 0xEC }, // mov [ebp-20],ecx
        &.{ 0x8B, 0x45, 0xEC }, // mov eax,[ebp-20]
        &.{ 0x25, 0, 0, 0, 8 }, // and eax,08000000h
        &.{ 0x83, 0xF8, 0 }, // cmp eax,0
    };
    for (sequence) |bytes| {
        const decoded = try decoder.decodeInstruction(0, bytes);
        try std.testing.expectEqual(raw.DecodeStatus.executable, decoded.status);
        try std.testing.expect(state.observe(decoded));
    }
    try std.testing.expectEqual(@as(?bool, true), state.flags.zf);
    try std.testing.expectEqual(@as(?bool, true), state.condition(0x4)); // JE taken.
}

test "unknown writes discard constants instead of pruning a branch" {
    const decoder = raw;
    var state: State = .{};
    const mov = try decoder.decodeInstruction(0, &.{ 0xB8, 1, 0, 0, 0 });
    try std.testing.expect(state.observe(mov));
    const unknown = try decoder.decodeInstruction(5, &.{0xF4}); // HLT is outside this proof subset.
    try std.testing.expect(!state.observe(unknown));
    try std.testing.expectEqual(@as(?u32, null), state.get(.eax));
    try std.testing.expectEqual(@as(?bool, null), state.condition(0x4));
}

test "unknown compare preserves unrelated constants while clearing condition flags" {
    var state: State = .{};
    const mov = try raw.decodeInstruction(0, &.{ 0xB8, 1, 0, 0, 0 });
    try std.testing.expect(state.observe(mov));
    const compare = try raw.decodeInstruction(5, &.{ 0x83, 0x7D, 0xFC, 0 }); // cmp dword [ebp-4],0
    try std.testing.expect(state.observe(compare));
    try std.testing.expectEqual(@as(?u32, 1), state.get(.eax));
    try std.testing.expectEqual(@as(?bool, null), state.condition(0x4));
}

test "control-flow merge keeps only identical facts from both paths" {
    var left: State = .{};
    left.set(.eax, 7);
    left.set(.ebx, 11);
    left.flags.zf = true;
    left.writeMemory(.{ .base = .ebp, .displacement = -4 }, .{ .valid = true, .value = 3 });

    var right: State = .{};
    right.set(.eax, 7);
    right.set(.ebx, 12);
    right.flags.zf = true;
    right.writeMemory(.{ .base = .ebp, .displacement = -4 }, .{ .valid = true, .value = 3 });

    try std.testing.expect(left.merge(right));
    try std.testing.expectEqual(@as(?u32, 7), left.get(.eax));
    try std.testing.expectEqual(@as(?u32, null), left.get(.ebx));
    try std.testing.expectEqual(@as(?bool, true), left.condition(0x4));
    try std.testing.expectEqual(@as(?u32, 3), left.readMemory(.{ .base = .ebp, .displacement = -4 }));
    try std.testing.expect(!left.merge(right));
}

test "direct calls preserve private frame locals and clobber caller-visible state" {
    var state: State = .{ .frame_established = true };
    state.set(.eax, 0x1234);
    state.flags.zf = true;
    state.writeMemory(.{ .base = .ebp, .displacement = -0x1C }, .{ .valid = true, .value = 0x220CD });

    const call = try raw.decodeInstruction(0x100, &.{ 0xE8, 0x10, 0, 0, 0 });
    try std.testing.expect(state.observe(call));
    try std.testing.expectEqual(@as(?u32, null), state.get(.eax));
    try std.testing.expectEqual(@as(?bool, null), state.condition(0x4));
    try std.testing.expectEqual(@as(?u32, 0x220CD), state.readMemory(.{ .base = .ebp, .displacement = -0x1C }));
}

test "callee entry does not inherit caller frame facts" {
    var caller: State = .{ .frame_established = true };
    caller.set(.eax, 0x1234);
    caller.flags.zf = true;
    caller.frame_escaped = true;
    caller.writeMemory(.{ .base = .ebp, .displacement = -4 }, .{ .valid = true, .value = 7 });

    const callee = State.functionEntry();
    try std.testing.expectEqual(@as(?u32, null), callee.get(.eax));
    try std.testing.expectEqual(@as(?bool, null), callee.condition(0x4));
    try std.testing.expect(!callee.frame_established);
    try std.testing.expect(!callee.frame_escaped);
    try std.testing.expectEqual(@as(?u32, null), callee.readMemory(.{ .base = .ebp, .displacement = -4 }));
}

test "indirect control transfer resolves only exact registers and private stack slots" {
    var state: State = .{ .frame_established = true };
    state.set(.eax, 0x0012_3456);

    const register_call = try raw.decodeInstruction(0x100, &.{ 0xFF, 0xD0 }); // call eax
    try std.testing.expectEqual(raw.RawOp.group5_call, register_call.op);
    try std.testing.expectEqual(@as(?u32, 0x0012_3456), state.indirectTarget(register_call));

    state.writeMemory(.{ .base = .ebp, .displacement = -4 }, .{ .valid = true, .value = 0x0023_4567 });
    const stack_call = try raw.decodeInstruction(0x200, &.{ 0xFF, 0x55, 0xFC }); // call [ebp-4]
    try std.testing.expectEqual(@as(?u32, 0x0023_4567), state.indirectTarget(stack_call));

    state.frame_escaped = true;
    try std.testing.expectEqual(@as(?u32, null), state.indirectTarget(stack_call));

    var global_state: State = .{};
    global_state.writeMemory(.{ .absolute = 0x0040_1000 }, .{ .valid = true, .value = 0x0030_0000 });
    const global_jump = try raw.decodeInstruction(0x300, &.{ 0xFF, 0x25, 0x00, 0x10, 0x40, 0x00 }); // jmp [00401000h]
    try std.testing.expectEqual(raw.RawOp.group5_jmp, global_jump.op);
    try std.testing.expectEqual(@as(?u32, null), global_state.indirectTarget(global_jump));
}

test "a frame address escape makes later calls invalidate local facts" {
    var state: State = .{ .frame_established = true };
    state.writeMemory(.{ .base = .ebp, .displacement = -4 }, .{ .valid = true, .value = 7 });

    const expose_frame = try raw.decodeInstruction(0x100, &.{ 0x89, 0xE8 }); // mov eax, ebp
    try std.testing.expect(state.observe(expose_frame));
    try std.testing.expect(state.frame_escaped);

    const call = try raw.decodeInstruction(0x200, &.{ 0xE8, 0x10, 0, 0, 0 });
    try std.testing.expect(state.observe(call));
    try std.testing.expectEqual(@as(?u32, null), state.readMemory(.{ .base = .ebp, .displacement = -4 }));
}

test "ordinary EBP-relative data access does not escape the frame" {
    var state: State = .{ .frame_established = true };
    state.writeMemory(.{ .base = .ebp, .displacement = -4 }, .{ .valid = true, .value = 9 });

    const load = try raw.decodeInstruction(0x100, &.{ 0x8B, 0x45, 0xFC }); // mov eax,[ebp-4]
    try std.testing.expect(state.observe(load));
    try std.testing.expect(!state.frame_escaped);
    try std.testing.expectEqual(@as(?u32, 9), state.get(.eax));

    const compare = try raw.decodeInstruction(0x103, &.{ 0x3B, 0x45, 0xFC }); // cmp eax,[ebp-4]
    try std.testing.expect(state.observe(compare));
    try std.testing.expect(!state.frame_escaped);

    const add = try raw.decodeInstruction(0x106, &.{ 0x03, 0x45, 0xFC }); // add eax,[ebp-4]
    try std.testing.expect(state.observe(add));
    try std.testing.expect(!state.frame_escaped);
}

test "SDL CPU feature probe proves the OSXSAVE-gated XGETBV edge unreachable" {
    var state: State = .{ .frame_established = true };
    state.writeMemory(.{ .base = .ebp, .displacement = -0x1C }, .{ .valid = true, .value = 0x220CD });

    const sequence = [_][]const u8{
        &.{ 0xE8, 0x10, 0, 0, 0 }, // direct helper call; preserves unescaped frame local
        &.{ 0x83, 0xF8, 0 }, // cmp eax,0: helper result is unknown
        &.{ 0xB8, 1, 0, 0, 0 }, // mov eax,1
        &.{0x53}, // push ebx
        &.{ 0x31, 0xC9 }, // xor ecx,ecx
        &.{ 0x0F, 0xA2 }, // cpuid leaf 1: OSXSAVE clear in Rosette's guest contract
        &.{ 0x89, 0xDE }, // mov esi,ebx
        &.{0x5B}, // pop ebx
        &.{ 0x89, 0x4D, 0xEC }, // mov [ebp-20],ecx
        &.{ 0x8B, 0x45, 0xEC }, // mov eax,[ebp-20]
        &.{ 0x25, 0, 0, 0, 8 }, // and eax,08000000h
        &.{ 0x83, 0xF8, 0 }, // cmp eax,0
    };
    var address: u32 = 0x100;
    for (sequence) |bytes| {
        const decoded = try raw.decodeInstruction(address, bytes);
        try std.testing.expectEqual(raw.DecodeStatus.executable, decoded.status);
        try std.testing.expect(state.observe(decoded));
        address += decoded.len;
    }
    try std.testing.expectEqual(@as(?bool, true), state.condition(0x4)); // JE skips XGETBV.
}
