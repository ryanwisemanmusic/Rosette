//! PE32 import stack contracts owned by this Windows DLL package.
const export_contract = @import("dll_win32_export_contract");
pub const specs = [_]export_contract.Pe32ImportFallback{
    .{ .name = "CertAddCertificateContextToStore", .stack_words = 4, .kind = .win32 },
    .{ .name = "CertCloseStore", .stack_words = 2, .kind = .win32 },
    .{ .name = "CertCreateCertificateChainEngine", .stack_words = 2, .kind = .win32 },
    .{ .name = "CertFreeCertificateChain", .stack_words = 1, .kind = .win32 },
    .{ .name = "CertFreeCertificateChainEngine", .stack_words = 1, .kind = .win32 },
    .{ .name = "CertFreeCertificateContext", .stack_words = 1, .kind = .win32 },
    .{ .name = "CertGetCertificateChain", .stack_words = 8, .kind = .win32 },
    .{ .name = "CertGetNameStringA", .stack_words = 6, .kind = .win32 },
    .{ .name = "CertOpenStore", .stack_words = 5, .kind = .win32 },
    .{ .name = "CryptStringToBinaryA", .stack_words = 7, .kind = .win32 },
};
