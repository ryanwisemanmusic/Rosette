//! Narrow Mach IPC bridge for the i386 Steam client handshake.
//!
//! The guest has no host task namespace. This bridge therefore maps guest
//! task operations to Rosette's own task, while only allowing bootstrap lookup
//! of Steam's local IPC service and only forwarding messages through ports
//! returned by that lookup or allocated by this bridge. Complex messages are
//! refused because 32-bit out-of-line descriptors cannot safely be forwarded
//! to the 64-bit host ABI without translating their payloads.

const std = @import("std");

pub const kern_invalid_address: u32 = 1;
pub const kern_invalid_argument: u32 = 4;
pub const kern_invalid_right: u32 = 17;
pub const kern_invalid_task: u32 = 16;
pub const kern_invalid_name: u32 = 15;
pub const bootstrap_unknown_service: u32 = 1102;

pub const mach_send_msg: u32 = 0x00000001;
pub const mach_rcv_msg: u32 = 0x00000002;
pub const mach_rcv_timeout: u32 = 0x00000100;
pub const mach_msgh_bits_complex: u32 = 0x80000000;
pub const mach_port_right_receive: u32 = 1;
pub const mach_port_type_send: u32 = 0x001;
pub const mach_port_type_receive: u32 = 0x002;

pub const mach_send_invalid_data: u32 = 0x10000002;
pub const mach_send_invalid_dest: u32 = 0x10000003;
pub const mach_rcv_invalid_data: u32 = 0x10004008;
pub const mach_rcv_invalid_name: u32 = 0x10004002;
pub const mach_rcv_timed_out: u32 = 0x10004003;

pub const max_message_bytes = 64 * 1024;
const max_ports = 32;
const steam_ipc_service = "com.valvesoftware.steam.ipctool";
const mach_send_timeout: u32 = 0x00000010;

extern "c" var bootstrap_port: u32;
extern "c" var mach_task_self_: u32;
extern "c" fn bootstrap_look_up(bootstrap: u32, service: [*:0]const u8, port: *u32) u32;
extern "c" fn mach_port_allocate(task: u32, right: u32, name: *u32) u32;
extern "c" fn mach_port_deallocate(task: u32, name: u32) u32;
extern "c" fn mach_port_destroy(task: u32, name: u32) u32;
extern "c" fn mach_msg(
    message: [*]u8,
    options: u32,
    send_size: u32,
    receive_size: u32,
    receive_name: u32,
    timeout_ms: u32,
    notify: u32,
) u32;

const Port = struct {
    name: u32,
    send: bool = false,
    receive: bool = false,
};

pub const Bridge = struct {
    ports: [max_ports]Port = undefined,
    port_count: usize = 0,

    pub fn deinit(self: *Bridge) void {
        while (self.port_count != 0) {
            const port = self.ports[self.port_count - 1];
            if (port.receive) {
                _ = mach_port_destroy(mach_task_self_, port.name);
            } else if (port.send) {
                _ = mach_port_deallocate(mach_task_self_, port.name);
            }
            self.port_count -= 1;
        }
    }

    pub fn lookupSteamService(self: *Bridge, service: []const u8, output_port: *u32) u32 {
        output_port.* = 0;
        if (!std.mem.eql(u8, service, steam_ipc_service)) return bootstrap_unknown_service;

        const service_z = std.heap.page_allocator.dupeZ(u8, service) catch return 1105;
        defer std.heap.page_allocator.free(service_z);

        const result = bootstrap_look_up(bootstrap_port, service_z, output_port);
        if (result == 0 and output_port.* != 0 and !self.remember(output_port.*, true, false)) {
            _ = mach_port_deallocate(mach_task_self_, output_port.*);
            output_port.* = 0;
            return 6;
        }
        if (result != 0) output_port.* = 0;
        return result;
    }

    pub fn allocateReceivePort(self: *Bridge, right: u32, output_port: *u32) u32 {
        output_port.* = 0;
        if (right != mach_port_right_receive) return kern_invalid_right;
        const result = mach_port_allocate(mach_task_self_, right, output_port);
        if (result == 0 and output_port.* != 0 and !self.remember(output_port.*, false, true)) {
            _ = mach_port_destroy(mach_task_self_, output_port.*);
            output_port.* = 0;
            return 6;
        }
        if (result != 0) output_port.* = 0;
        return result;
    }

    pub fn deallocatePort(self: *Bridge, name: u32) u32 {
        const index = self.find(name) orelse return kern_invalid_name;
        const port = self.ports[index];
        if (!port.send) return kern_invalid_right;
        const result = mach_port_deallocate(mach_task_self_, name);
        if (result == 0) {
            self.ports[index].send = false;
            self.forgetIfEmpty(index);
        }
        return result;
    }

    /// Return the guest-visible rights Rosette has actually admitted for a
    /// forwarded port. This prevents the guest from treating a failed/empty
    /// rights query as a valid send or receive right.
    pub fn portType(self: *const Bridge, name: u32, output_type: *u32) u32 {
        output_type.* = 0;
        const index = self.find(name) orelse return kern_invalid_name;
        const port = self.ports[index];
        if (port.send) output_type.* |= mach_port_type_send;
        if (port.receive) output_type.* |= mach_port_type_receive;
        return 0;
    }

    pub fn destroyPort(self: *Bridge, name: u32) u32 {
        const index = self.find(name) orelse return kern_invalid_name;
        const result = mach_port_destroy(mach_task_self_, name);
        if (result == 0) self.remove(index);
        return result;
    }

    pub fn message(
        self: *Bridge,
        message_bytes: []u8,
        options: u32,
        send_size: u32,
        receive_size: u32,
        receive_name: u32,
        timeout_ms: u32,
        notify: u32,
    ) u32 {
        const sending = options & mach_send_msg != 0;
        const receiving = options & mach_rcv_msg != 0;
        if (!sending and !receiving) return kern_invalid_argument;
        if ((sending and send_size < 24) or (receiving and receive_size < 24)) return if (sending) mach_send_invalid_data else mach_rcv_invalid_data;
        if (message_bytes.len > max_message_bytes) return if (sending) mach_send_invalid_data else mach_rcv_invalid_data;
        if (receiving and !self.allowsReceive(receive_name)) return mach_rcv_invalid_name;
        if (notify != 0 and !self.allowsReceive(notify)) return mach_send_invalid_dest;

        if (sending) {
            if (send_size > message_bytes.len) return mach_send_invalid_data;
            const bits = readWord(message_bytes, 0) orelse return mach_send_invalid_data;
            const size = readWord(message_bytes, 4) orelse return mach_send_invalid_data;
            const remote_port = readWord(message_bytes, 8) orelse return mach_send_invalid_data;
            const local_port = readWord(message_bytes, 12) orelse return mach_send_invalid_data;
            if (bits & mach_msgh_bits_complex != 0 or size < 24 or size > send_size) return mach_send_invalid_data;
            if (!self.allowsSend(remote_port)) return mach_send_invalid_dest;
            if (local_port != 0 and !self.allowsReceive(local_port)) return mach_send_invalid_dest;
        }
        if (receiving and receive_size > message_bytes.len) return mach_rcv_invalid_data;

        var native_buffer: [max_message_bytes]u8 align(8) = undefined;
        @memset(native_buffer[0..message_bytes.len], 0);
        if (sending) @memcpy(native_buffer[0..send_size], message_bytes[0..send_size]);

        var native_options = options;
        var native_timeout = timeout_ms;
        // Do not allow a guest IPC receive to park the sole translated thread
        // indefinitely. Preserve explicit timeouts and cap infinite receives.
        if (receiving and options & mach_rcv_timeout == 0) {
            native_options |= mach_rcv_timeout;
            native_timeout = 5000;
        }
        if (sending and options & mach_send_timeout == 0) {
            native_options |= mach_send_timeout;
            if (native_timeout == 0) native_timeout = 5000;
        }

        const result = mach_msg(
            &native_buffer,
            native_options,
            if (sending) send_size else 0,
            if (receiving) receive_size else 0,
            if (receiving) receive_name else 0,
            native_timeout,
            notify,
        );
        if (result == 0 and receiving) {
            const returned_size = readWord(&native_buffer, 4) orelse return mach_rcv_invalid_data;
            if (returned_size < 24 or returned_size > receive_size) return mach_rcv_invalid_data;
            @memcpy(message_bytes[0..returned_size], native_buffer[0..returned_size]);
            const reply_port = readWord(&native_buffer, 8) orelse 0;
            if (reply_port != 0) _ = self.remember(reply_port, true, false);
        }
        return result;
    }

    fn remember(self: *Bridge, name: u32, send: bool, receive: bool) bool {
        if (name == 0) return false;
        if (self.find(name)) |index| {
            self.ports[index].send = self.ports[index].send or send;
            self.ports[index].receive = self.ports[index].receive or receive;
            return true;
        }
        if (self.port_count == self.ports.len) return false;
        self.ports[self.port_count] = .{ .name = name, .send = send, .receive = receive };
        self.port_count += 1;
        return true;
    }

    fn find(self: *const Bridge, name: u32) ?usize {
        for (self.ports[0..self.port_count], 0..) |port, index| {
            if (port.name == name) return index;
        }
        return null;
    }

    fn allowsSend(self: *const Bridge, name: u32) bool {
        const index = self.find(name) orelse return false;
        return self.ports[index].send;
    }

    fn allowsReceive(self: *const Bridge, name: u32) bool {
        const index = self.find(name) orelse return false;
        return self.ports[index].receive;
    }

    fn remove(self: *Bridge, index: usize) void {
        if (index >= self.port_count) return;
        self.port_count -= 1;
        if (index != self.port_count) self.ports[index] = self.ports[self.port_count];
    }

    fn forgetIfEmpty(self: *Bridge, index: usize) void {
        if (index < self.port_count and !self.ports[index].send and !self.ports[index].receive) self.remove(index);
    }
};

fn readWord(bytes: []const u8, offset: usize) ?u32 {
    if (offset > bytes.len or bytes.len - offset < 4) return null;
    const word: *const [4]u8 = @ptrCast(bytes[offset..].ptr);
    return std.mem.readInt(u32, word, .little);
}

test "unhosted receive paths report a Mach error rather than success" {
    var bridge = Bridge{};
    var bytes = [_]u8{0} ** 24;
    try std.testing.expectEqual(mach_rcv_invalid_name, bridge.message(&bytes, mach_rcv_msg, 0, 24, 0, 0, 0));
    std.mem.writeInt(u32, bytes[4..8], 24, .little);
    try std.testing.expectEqual(mach_send_invalid_dest, bridge.message(&bytes, mach_send_msg, 24, 0, 0, 0, 0));
}
