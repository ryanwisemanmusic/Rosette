//! PE32 import stack contracts owned by this Windows DLL package.
const export_contract = @import("dll_win32_export_contract");
pub const specs = [_]export_contract.Pe32ImportFallback{
    .{ .name = "AcceptEx", .stack_words = 8, .kind = .win32 },
    .{ .name = "GetAcceptExSockaddrs", .stack_words = 8, .kind = .void },
};
