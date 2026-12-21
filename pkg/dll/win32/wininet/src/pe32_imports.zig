//! PE32 import stack contracts owned by this Windows DLL package.
const export_contract = @import("dll_win32_export_contract");
pub const specs = [_]export_contract.Pe32ImportFallback{
    .{ .name = "InternetGetConnectedState", .stack_words = 2, .kind = .win32 },
};
