//! Static facts for one Windows DLL import surface.
//!
//! The generated export table describes the shared import catalogue. PE32
//! exports with runtime behavior specific to Kernel32 live in sibling modules
//! in this package; shared guest execution and Win32 host adaptation stay in
//! the PE32 runtime.

const std = @import("std");
const export_contract = @import("dll_win32_export_contract");

pub const dll_name = "KERNEL32.dll";
pub const stem = "kernel32";
pub const match_prefix = "";
pub const subsystem_name = "kernel";

pub const pe32_fallbacks = @import("pe32_imports.zig").specs;

pub const degraded_imports = [_][]const u8{
    "AcquireSRWLockExclusive",
    "AddVectoredExceptionHandler",
    "AllocConsole",
    "CancelIo",
    "CancelIoEx",
    "CancelWaitableTimer",
    "CompareStringA",
    "CreateDirectoryW",
    "CreateHardLinkW",
    "CreateIoCompletionPort",
    "CreateWaitableTimerA",
    "CreateWaitableTimerW",
    "DeviceIoControl",
    "DuplicateHandle",
    "EnumResourceNamesW",
    "ExitProcess",
    "FindFirstVolumeW",
    "FindNextVolumeW",
    "FindVolumeClose",
    "FlushInstructionCache",
    "FlushViewOfFile",
    "GetDiskFreeSpaceExW",
    "GetFileInformationByHandle",
    "GetFileTime",
    "GetLocaleInfoA",
    "GetActiveProcessorCount",
    "GetActiveProcessorGroupCount",
    "GetLogicalProcessorInformationEx",
    "GetModuleHandleExW",
    "GetMaximumProcessorCount",
    "GetMaximumProcessorGroupCount",
    "GetNumaHighestNodeNumber",
    "GetNumaNodeProcessorMask",
    "GetOverlappedResult",
    "GetProcessAffinityMask",
    "GetProcessPriorityBoost",
    "GetStartupInfoW",
    "GetSystemPowerStatus",
    "GetThreadContext",
    "GetThreadId",
    "GetThreadPriority",
    "GetTimeZoneInformation",
    "GetVolumeInformationW",
    "GlobalLock",
    "GlobalUnlock",
    "InitializeConditionVariable",
    "InitializeSRWLock",
    "InitOnceBeginInitialize",
    "InitOnceComplete",
    "K32GetModuleInformation",
    "K32GetModuleBaseNameA",
    "K32GetModuleBaseNameW",
    "lstrlenW",
    "MoveFileExA",
    "MoveFileExW",
    "MulDiv",
    "OpenProcess",
    "OpenThread",
    "OutputDebugStringA",
    "OutputDebugStringW",
    "PeekNamedPipe",
    "QueueUserAPC",
    "RaiseException",
    "ReleaseSRWLockExclusive",
    "RemoveDirectoryW",
    "RemoveVectoredContinueHandler",
    "RemoveVectoredExceptionHandler",
    "ResumeThread",
    "RtlCaptureContext",
    "RtlCaptureStackBackTrace",
    "RtlDeleteFunctionTable",
    "RtlInstallFunctionTableCallback",
    "RtlUnwindEx",
    "SetConsoleCtrlHandler",
    "SetErrorMode",
    "SetFileAttributesW",
    "SetPriorityClass",
    "SetProcessAffinityMask",
    "SetProcessPriorityBoost",
    "SetThreadAffinityMask",
    "SetThreadExecutionState",
    "SetThreadPriority",
    "SetWaitableTimer",
    "SignalObjectAndWait",
    "SleepConditionVariableCS",
    "SleepConditionVariableSRW",
    "SuspendThread",
    "TerminateProcess",
    "TerminateThread",
    "TryAcquireSRWLockExclusive",
    "VerifyVersionInfoA",
    "VerifyVersionInfoW",
    "VerSetConditionMask",
    "WaitNamedPipeW",
    "WakeAllConditionVariable",
    "WakeConditionVariable",
};

pub fn matches(name: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(name, stem)) return true;
    return name.len == stem.len + 4 and
        std.ascii.eqlIgnoreCase(name[0..stem.len], stem) and
        std.ascii.eqlIgnoreCase(name[stem.len..], ".dll");
}

pub fn hasDegradedImport(function_name: []const u8) bool {
    for (degraded_imports) |known| {
        if (std.mem.eql(u8, function_name, known)) return true;
    }
    return false;
}

test "DLL identity is case-insensitive and the degraded inventory is local" {
    try std.testing.expect(matches("KERNEL32.dll"));
    try std.testing.expect(matches("kernel32"));
    try std.testing.expect(hasDegradedImport("AcquireSRWLockExclusive"));
    try std.testing.expect(!hasDegradedImport("__not_in_this_dll__"));
}

// --- generated export table: tools/dll/generate_export_tables.py ---
/// Every name this image imports from KERNEL32.dll, with the ABI each return value
/// follows and what Rosette does when the guest calls it.
///
/// Regenerate with `python3 tools/dll/generate_export_tables.py`; check with
/// `python3 tools/audit_dll_coverage.py`, which fails when this table and the
/// dispatcher disagree about what is handled.
pub const exports = [_]export_contract.Export{
    .{ .name = "AcquireSRWLockExclusive", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "AreFileApisANSI", .arity = 0, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "reports whether the process ANSI file API code-page mode is active" },
    .{ .name = "GetComputerNameA", .arity = 2, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "returns the deterministic guest computer name with the Win32 size-in/out contract" },
    .{ .name = "GetComputerNameW", .arity = 2, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "returns the deterministic guest computer name with the Win32 size-in/out contract" },
    .{ .name = "GetProcessHeap", .arity = 0, .convention = .handle, .behaviour = .modelled, .reviewed = true, .note = "returns the guest process-heap handle used by modeled heap allocations" },
    .{ .name = "HeapAlloc", .arity = 3, .convention = .handle, .behaviour = .modelled, .reviewed = true, .note = "allocates guest memory from the modeled process heap" },
    .{ .name = "HeapFree", .arity = 3, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "returns nonzero exactly when the guest heap allocation is released" },
    .{ .name = "HeapSize", .arity = 3, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "returns the requested size of an active guest heap allocation or SIZE_T(-1)" },
    .{ .name = "SetConsoleOutputCP", .arity = 1, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "sets a supported per-process console output code page" },
    .{ .name = "SetStdHandle", .arity = 2, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "stores the caller's process-local standard HANDLE value without taking ownership" },
    .{ .name = "SetThreadStackGuarantee", .arity = 1, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "sets or queries the current guest thread's minimum stack guarantee" },
    .{ .name = "AddVectoredExceptionHandler", .convention = .handle, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "AllocConsole", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "AttachConsole", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "CancelIo", .convention = .bool32, .behaviour = .refused_by_policy, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "CancelIoEx", .convention = .bool32, .behaviour = .refused_by_policy, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "CancelWaitableTimer", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "CloseHandle", .convention = .bool32, .behaviour = .served, .reviewed = true },
    .{ .name = "CompareStringA", .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "returns CSTR_LESS_THAN/EQUAL/GREATER_THAN (1/2/3); zero is failure" },
    .{ .name = "CompareStringEx", .arity = 9, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "compares guest UTF-16 strings for the explicitly modeled en-US locale and supported flags" },
    .{ .name = "CreateDirectoryW", .convention = .bool32, .behaviour = .served, .reviewed = true },
    .{ .name = "CreateEventA", .convention = .handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "CreateEventW", .arity = 4, .convention = .handle, .behaviour = .modelled, .reviewed = true, .note = "creates a guest-local manual-reset or auto-reset event; it never wraps a host handle" },
    .{ .name = "CreateFileA", .convention = .invalid_handle, .behaviour = .served, .reviewed = true },
    .{ .name = "CreateFileMappingW", .convention = .handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "CreateFileW", .convention = .invalid_handle, .behaviour = .served, .reviewed = true },
    .{ .name = "CreateHardLinkW", .convention = .bool32, .behaviour = .refused_by_policy, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "CreateIoCompletionPort", .convention = .handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "CreateMutexW", .convention = .handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "CreateSemaphoreA", .convention = .handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "CreateSemaphoreW", .convention = .handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "CreateThread", .convention = .handle, .behaviour = .served, .reviewed = true },
    .{ .name = "CreateTimerQueueTimer", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "CreateWaitableTimerA", .convention = .handle, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "CreateWaitableTimerW", .convention = .handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "DecodePointer", .arity = 1, .convention = .handle, .behaviour = .modelled, .reviewed = true, .note = "reverses the process-local pointer encoding used by EncodePointer" },
    .{ .name = "DeleteCriticalSection", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "DeleteFileW", .convention = .bool32, .behaviour = .served, .reviewed = true },
    .{ .name = "DeleteTimerQueueTimer", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "DeviceIoControl", .convention = .bool32, .behaviour = .refused_by_policy, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "DuplicateHandle", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "EncodePointer", .arity = 1, .convention = .handle, .behaviour = .modelled, .reviewed = true, .note = "obscures a PE32 guest pointer with a process-local secret; the host address space is never exposed" },
    .{ .name = "EnterCriticalSection", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "EnumResourceNamesW", .convention = .bool32, .behaviour = .refused_by_policy, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "EnumSystemLocalesEx", .arity = 4, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "enumerates the locale set exposed by the guest NLS runtime through a checked x64 guest callback" },
    .{ .name = "ExitProcess", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "ExitThread", .convention = .void_call, .behaviour = .served, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "FindClose", .convention = .bool32, .behaviour = .served, .reviewed = true },
    .{ .name = "FindFirstFileW", .convention = .invalid_handle, .behaviour = .served, .reviewed = true },
    .{ .name = "FindFirstVolumeW", .convention = .invalid_handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "FindNextFileW", .arity = 2, .convention = .bool32, .behaviour = .served, .zero_is_an_answer = true, .reviewed = true, .note = "FALSE with ERROR_NO_MORE_FILES is how every directory walk ends" },
    .{ .name = "FindNextVolumeW", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "FindVolumeClose", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "FlushFileBuffers", .convention = .bool32, .behaviour = .served, .reviewed = true },
    .{ .name = "FlushInstructionCache", .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "a BOOL where FALSE is failure; Rosette's memory is one flat permissive mapping, so these succeed" },
    .{ .name = "FlushViewOfFile", .convention = .bool32, .behaviour = .refused_by_policy, .reviewed = true, .note = "a BOOL where FALSE is failure; Rosette's memory is one flat permissive mapping, so these succeed" },
    .{ .name = "FormatMessageA", .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "returns characters written; zero means the call failed and GetLastError says why" },
    .{ .name = "FormatMessageW", .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "returns characters written; zero means the call failed and GetLastError says why" },
    .{ .name = "FlsAlloc", .arity = 1, .convention = .handle, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "allocates a process-wide FLS index; index zero is valid" },
    .{ .name = "FlsFree", .arity = 1, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "releases an allocated FLS index and clears per-thread values" },
    .{ .name = "FlsGetValue", .arity = 1, .convention = .handle, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "reads the current guest thread's value for an allocated FLS index" },
    .{ .name = "FlsGetValue2", .arity = 1, .convention = .handle, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "returns the current guest FLS slot without changing last-error state" },
    .{ .name = "FlsSetValue", .arity = 2, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "sets the current guest thread's value for an allocated FLS index" },
    .{ .name = "FreeLibrary", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetCommandLineW", .arity = 0, .convention = .handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetConsoleMode", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetConsoleScreenBufferInfo", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetCurrentProcess", .convention = .handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetCurrentProcessId", .convention = .zero_count, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetCurrentProcessorNumberEx", .arity = 1, .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "reports processor 0 in the guest's single virtual processor group" },
    .{ .name = "GetCurrentThread", .convention = .handle, .behaviour = .served, .reviewed = true },
    .{ .name = "GetCurrentThreadId", .convention = .zero_count, .behaviour = .served, .reviewed = true },
    .{ .name = "GetDiskFreeSpaceExW", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetExitCodeThread", .arity = 2, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "returns a cooperative PE32 worker's completion code, or STILL_ACTIVE while it is running" },
    .{ .name = "GetEnvironmentVariableA", .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "returns characters written; zero means the call failed and GetLastError says why" },
    .{ .name = "GetFileAttributesExW", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetFileAttributesW", .convention = .zero_count, .behaviour = .served, .zero_is_an_answer = true, .reviewed = true, .note = "INVALID_FILE_ATTRIBUTES is 0xFFFFFFFF; zero is a valid attribute set" },
    .{ .name = "GetFileInformationByHandle", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetFileSize", .arity = 2, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "INVALID_FILE_SIZE is 0xFFFFFFFF; a zero-length file really is zero" },
    .{ .name = "GetFileSizeEx", .convention = .bool32, .behaviour = .served, .reviewed = true },
    .{ .name = "GetFileTime", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetFileType", .arity = 1, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "FILE_TYPE_UNKNOWN is 0 and means the call failed" },
    .{ .name = "GetDateFormatEx", .arity = 7, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "formats the guest system time using the en-US date patterns exposed by the NLS runtime" },
    .{ .name = "GetDateFormatW", .arity = 6, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "formats a validated guest SYSTEMTIME with the LCID and date patterns exposed by the NLS runtime" },
    .{ .name = "FileTimeToSystemTime", .arity = 2, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "converts a guest UTC FILETIME into the corresponding Gregorian SYSTEMTIME" },
    .{ .name = "SystemTimeToFileTime", .arity = 2, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "validates Gregorian SYSTEMTIME fields and converts them to checked 100-nanosecond FILETIME ticks" },
    .{ .name = "FileTimeToLocalFileTime", .arity = 2, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "converts using the current guest time zone, which is UTC with zero bias" },
    .{ .name = "GetFullPathNameW", .convention = .zero_count, .behaviour = .served, .reviewed = true, .note = "returns characters written; zero means the call failed and GetLastError says why" },
    .{ .name = "GetHandleInformation", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetLastError", .arity = 0, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "the error code itself; zero is ERROR_SUCCESS" },
    .{ .name = "GetLocaleInfoA", .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "returns characters written; zero means the call failed and GetLastError says why" },
    .{ .name = "GetLocaleInfoEx", .arity = 4, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "returns locale fields explicitly represented by the guest NLS data" },
    .{ .name = "GetLogicalProcessorInformationEx", .arity = 3, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "reports the PE64 guest processor topology with the documented size-query and variable-record buffer contract" },
    .{ .name = "GetActiveProcessorCount", .arity = 1, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "reports the active processor count in the single virtual group or across all groups" },
    .{ .name = "GetActiveProcessorGroupCount", .arity = 0, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "reports one active guest processor group" },
    .{ .name = "GetMaximumProcessorCount", .arity = 1, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "reports the maximum processor count in the single virtual group or across all groups" },
    .{ .name = "GetMaximumProcessorGroupCount", .arity = 0, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "reports one maximum guest processor group" },
    .{ .name = "GetNumaHighestNodeNumber", .arity = 1, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "reports the highest node index of the single guest NUMA node" },
    .{ .name = "GetNumaNodeProcessorMask", .arity = 2, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "reports the guest logical-processor mask for node zero" },
    .{ .name = "GetModuleFileNameA", .convention = .zero_count, .behaviour = .served, .reviewed = true, .note = "returns characters written; zero means the call failed and GetLastError says why" },
    .{ .name = "GetModuleFileNameW", .arity = 3, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "returns the active guest image path as bounded UTF-16 in guest memory" },
    .{ .name = "GetModuleHandleA", .convention = .handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetModuleHandleExW", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetModuleHandleW", .convention = .handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetOverlappedResult", .convention = .bool32, .behaviour = .refused_by_policy, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "GetProcAddress", .arity = 2, .convention = .handle, .behaviour = .modelled, .reviewed = true, .note = "NULL is the documented answer for an export a module does not have, and libusb and SDL both probe with it" },
    .{ .name = "GetProcessAffinityMask", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetPrivateProfileIntW", .arity = 4, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "reads an integer from the guest-visible INI profile or returns the caller's default value" },
    .{ .name = "GetProcessPriorityBoost", .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "returns the guest process's retained priority-boost setting; host scheduling is unchanged" },
    .{ .name = "GetThreadGroupAffinity", .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "returns a known guest thread's virtual group-0 mask; no host CPU affinity is claimed" },
    .{ .name = "SetThreadGroupAffinity", .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "retains the guest thread's virtual group-0 mask and optionally returns its previous value; macOS host pthread pinning is not available" },
    .{ .name = "GetQueuedCompletionStatus", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetStartupInfoW", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "GetStdHandle", .arity = 1, .convention = .invalid_handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetSystemDirectoryA", .convention = .zero_count, .behaviour = .served, .reviewed = true, .note = "returns characters written; zero means the call failed and GetLastError says why" },
    .{ .name = "GetSystemInfo", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "GetSystemDefaultLangID", .arity = 0, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "returns the guest resource fallback language, English (United States)" },
    .{ .name = "GetUserDefaultLangID", .arity = 0, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "returns the guest resource fallback language, English (United States)" },
    .{ .name = "GetSystemPowerStatus", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetSystemTimeAsFileTime", .convention = .void_call, .behaviour = .served, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "GetTempPathW", .convention = .zero_count, .behaviour = .served, .reviewed = true, .note = "returns characters written; zero means the call failed and GetLastError says why" },
    .{ .name = "GetThreadContext", .convention = .bool32, .behaviour = .refused_by_policy, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "GetThreadId", .convention = .zero_count, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetThreadPriority", .arity = 1, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "THREAD_PRIORITY_ERROR_RETURN is 0x7FFFFFFF; zero is THREAD_PRIORITY_NORMAL" },
    .{ .name = "GetTimeFormatEx", .arity = 6, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "formats the guest system time using the en-US time patterns exposed by the NLS runtime" },
    .{ .name = "GetTimeFormatW", .arity = 6, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "formats a validated guest SYSTEMTIME with the LCID and time patterns exposed by the NLS runtime" },
    .{ .name = "GetTickCount", .arity = 0, .convention = .zero_count, .behaviour = .served, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "GetTickCount64", .arity = 0, .convention = .zero_count, .behaviour = .served, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "GetTimeZoneInformation", .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "returns characters written; zero means the call failed and GetLastError says why" },
    .{ .name = "GetVersionExA", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GetVolumeInformationW", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GlobalAddAtomW", .arity = 1, .convention = .zero_count, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GlobalAlloc", .convention = .handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "GlobalDeleteAtom", .arity = 1, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "returns zero on success, so a zero here is the opposite of a refusal" },
    .{ .name = "GlobalFree", .convention = .handle, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "GlobalLock", .arity = 1, .convention = .handle, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "GlobalMemoryStatus", .arity = 1, .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "reports the configured guest backing arena, not host memory" },
    .{ .name = "GlobalMemoryStatusEx", .arity = 1, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "validates the structure size and reports the configured guest backing arena, not host memory" },
    .{ .name = "GlobalUnlock", .arity = 1, .convention = .handle, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "InitOnceBeginInitialize", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "InitOnceComplete", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "InitializeConditionVariable", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "InitializeCriticalSection", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "InitializeCriticalSectionAndSpinCount", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "InitializeCriticalSectionEx", .arity = 3, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "accepts only CRITICAL_SECTION_NO_DEBUG_INFO and initializes the guest structure" },
    .{ .name = "InitializeSListHead", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "zeros the 8-byte guest SLIST_HEADER on the PE32 path" },
    .{ .name = "InterlockedFlushSList", .arity = 1, .convention = .handle, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "atomically detaches and returns the prior first entry from the 16-byte x64 guest SLIST_HEADER" },
    .{ .name = "InterlockedPushEntrySList", .arity = 2, .convention = .handle, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "adds a 16-byte-aligned entry at the head and returns the previous first entry" },
    .{ .name = "InitializeSRWLock", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "IsDebuggerPresent", .arity = 0, .convention = .bool32, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "FALSE means no debugger, which is the answer" },
    .{ .name = "IsValidLocaleName", .arity = 1, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "checks locale names against the guest NLS runtime's explicitly exposed locale set" },
    .{ .name = "K32GetModuleBaseNameA", .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "returns the selected guest module's basename; a zero return means the process/module handle or output buffer was invalid" },
    .{ .name = "K32GetModuleBaseNameW", .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "returns the selected guest module's basename as UTF-16; a zero return means the process/module handle or output buffer was invalid" },
    .{ .name = "K32GetModuleInformation", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "LCIDToLocaleName", .arity = 4, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "maps only LCIDs represented by the guest NLS runtime to UTF-16 locale names" },
    .{ .name = "LeaveCriticalSection", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "LoadLibraryA", .convention = .handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "LoadLibraryExW", .convention = .handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "LoadLibraryW", .convention = .handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "LocalFree", .convention = .handle, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "MapViewOfFile", .convention = .handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "MapViewOfFileEx", .convention = .handle, .behaviour = .modelled, .reviewed = true },
    .{ .name = "MoveFileExA", .convention = .bool32, .behaviour = .refused_by_policy, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "MoveFileExW", .convention = .bool32, .behaviour = .refused_by_policy, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "MulDiv", .arity = 3, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "returns -1 on overflow, so zero is an ordinary result" },
    .{ .name = "MultiByteToWideChar", .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "returns characters written; zero means the call failed and GetLastError says why" },
    .{ .name = "OpenProcess", .convention = .handle, .behaviour = .refused_by_policy, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "OpenThread", .convention = .handle, .behaviour = .modelled, .reviewed = true, .note = "opens a second guest-only handle to a known owner or cooperative worker thread; no host thread handle is exposed" },
    .{ .name = "OutputDebugStringA", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "OutputDebugStringW", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "PeekNamedPipe", .convention = .bool32, .behaviour = .refused_by_policy, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "PostQueuedCompletionStatus", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "QueryPerformanceCounter", .convention = .bool32, .behaviour = .served, .reviewed = true },
    .{ .name = "QueryPerformanceFrequency", .convention = .bool32, .behaviour = .served, .reviewed = true },
    .{ .name = "QueueUserAPC", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "RaiseException", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "ReadFile", .convention = .bool32, .behaviour = .served, .reviewed = true },
    .{ .name = "ReleaseMutex", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "ReleaseSRWLockExclusive", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "ReleaseSemaphore", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "RemoveDirectoryW", .convention = .bool32, .behaviour = .refused_by_policy, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "RemoveVectoredContinueHandler", .arity = 1, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "RemoveVectoredExceptionHandler", .arity = 1, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "ResetEvent", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "ResumeThread", .arity = 1, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "returns the previous suspend count; (DWORD)-1 is failure" },
    .{ .name = "RtlCaptureContext", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "RtlCaptureStackBackTrace", .arity = 4, .convention = .zero_count, .behaviour = .refused_by_policy, .zero_is_an_answer = true, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "RtlDeleteFunctionTable", .convention = .void_call, .behaviour = .refused_by_policy, .zero_is_an_answer = true, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "RtlInstallFunctionTableCallback", .convention = .bool32, .behaviour = .refused_by_policy, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "RtlLookupFunctionEntry", .arity = 3, .convention = .handle, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "binary-searches the loaded PE64 exception directory; NULL is valid for leaf or generated code" },
    .{ .name = "RtlUnwindEx", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "RtlVirtualUnwind", .arity = 8, .convention = .handle, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "restores guest x64 register context from loaded PE unwind metadata" },
    .{ .name = "SetConsoleCtrlHandler", .arity = 2, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "records process-local control handlers and ignore-CTRL+C state; host console events are not forwarded to the guest" },
    .{ .name = "SetConsoleTextAttribute", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "SetEndOfFile", .convention = .bool32, .behaviour = .served, .reviewed = true },
    .{ .name = "SetEnvironmentVariableA", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "SetErrorMode", .arity = 1, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "returns the previous mode; zero is a valid previous mode" },
    .{ .name = "SetFileApisToANSI", .arity = 0, .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "selects the process ANSI file API code-page mode" },
    .{ .name = "SetFileApisToOEM", .arity = 0, .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "selects the process OEM file API code-page mode" },
    .{ .name = "SetEvent", .arity = 1, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "signals a guest-local event handle" },
    .{ .name = "SetFileAttributesW", .convention = .bool32, .behaviour = .refused_by_policy, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "SetFilePointer", .arity = 4, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "INVALID_SET_FILE_POINTER is 0xFFFFFFFF; offset zero is the start of the file" },
    .{ .name = "SetFilePointerEx", .convention = .bool32, .behaviour = .served, .reviewed = true },
    .{ .name = "SetLastError", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "SetPriorityClass", .convention = .bool32, .behaviour = .refused_by_policy, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "SetProcessAffinityMask", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "SetProcessPriorityBoost", .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "retains the guest process's priority-boost setting without changing macOS scheduling" },
    .{ .name = "SetThreadAffinityMask", .arity = 2, .convention = .zero_count, .behaviour = .refused_by_policy, .reviewed = true, .note = "returns the previous mask; zero is failure" },
    .{ .name = "SetThreadContext", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "SetThreadExecutionState", .arity = 1, .convention = .zero_count, .behaviour = .refused_by_policy, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "SetThreadPriority", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "SetUnhandledExceptionFilter", .convention = .handle, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "UnhandledExceptionFilter", .arity = 1, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "returns the signed exception disposition; zero is EXCEPTION_CONTINUE_SEARCH when no top-level filter is registered" },
    .{ .name = "SetWaitableTimer", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "SignalObjectAndWait", .arity = 4, .convention = .zero_count, .behaviour = .refused_by_policy, .zero_is_an_answer = true, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "Sleep", .arity = 1, .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "SleepConditionVariableCS", .convention = .bool32, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "FALSE with ERROR_TIMEOUT is the timeout path, not a failure" },
    .{ .name = "SleepConditionVariableSRW", .convention = .bool32, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "FALSE with ERROR_TIMEOUT is the timeout path, not a failure" },
    .{ .name = "SleepEx", .arity = 2, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "0 means the wait completed rather than being alerted" },
    .{ .name = "SuspendThread", .arity = 1, .convention = .zero_count, .behaviour = .refused_by_policy, .zero_is_an_answer = true, .reviewed = true, .note = "returns the previous suspend count; (DWORD)-1 is failure" },
    .{ .name = "TerminateProcess", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "TerminateThread", .convention = .bool32, .behaviour = .refused_by_policy, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "TlsAlloc", .arity = 0, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "TLS_OUT_OF_INDEXES is 0xFFFFFFFF; index 0 is valid, so zero is a real slot" },
    .{ .name = "TlsFree", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "TlsGetValue", .arity = 1, .convention = .handle, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "NULL is a legitimate stored value; the caller checks GetLastError to tell them apart" },
    .{ .name = "TlsSetValue", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "TryAcquireSRWLockExclusive", .arity = 1, .convention = .bool32, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "FALSE means the lock was held, which is the answer the caller asked for" },
    .{ .name = "TryEnterCriticalSection", .arity = 1, .convention = .bool32, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "FALSE means the lock was held, which is the answer the caller asked for" },
    .{ .name = "UnmapViewOfFile", .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "a BOOL where FALSE is failure; Rosette's memory is one flat permissive mapping, so these succeed" },
    .{ .name = "VerSetConditionMask", .arity = 3, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "VerifyVersionInfoA", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "VerifyVersionInfoW", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "VirtualAlloc", .convention = .handle, .behaviour = .served, .reviewed = true },
    .{ .name = "VirtualFree", .convention = .bool32, .behaviour = .served, .reviewed = true, .note = "a BOOL where FALSE is failure; Rosette's memory is one flat permissive mapping, so these succeed" },
    .{ .name = "VirtualProtect", .convention = .bool32, .behaviour = .served, .reviewed = true, .note = "a BOOL where FALSE is failure; Rosette's memory is one flat permissive mapping, so these succeed" },
    .{ .name = "VirtualQuery", .convention = .zero_count, .behaviour = .served, .reviewed = true, .note = "returns bytes written into MEMORY_BASIC_INFORMATION; zero is failure" },
    .{ .name = "WaitForMultipleObjects", .arity = 4, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "returns WAIT_OBJECT_0 + index, so zero is the first object signalling" },
    .{ .name = "WaitForMultipleObjectsEx", .arity = 4, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "returns WAIT_OBJECT_0 + index, so zero is the first object signalling" },
    .{ .name = "WaitForSingleObject", .arity = 2, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "completes signaled guest-local events and returns WAIT_TIMEOUT for unsignaled events without blocking the host" },
    .{ .name = "WaitForSingleObjectEx", .arity = 2, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "WAIT_OBJECT_0 is 0; WAIT_TIMEOUT is 258 and WAIT_FAILED is 0xFFFFFFFF" },
    .{ .name = "WaitNamedPipeW", .convention = .bool32, .behaviour = .refused_by_policy, .reviewed = true, .note = "Rosetta owns this ABI and returns the documented unavailable-capability value on macOS." },
    .{ .name = "WakeAllConditionVariable", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "WakeConditionVariable", .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
    .{ .name = "WideCharToMultiByte", .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "returns characters written; zero means the call failed and GetLastError says why" },
    .{ .name = "WriteConsoleW", .convention = .bool32, .behaviour = .modelled, .reviewed = true },
    .{ .name = "WriteFile", .convention = .bool32, .behaviour = .served, .reviewed = true },
    .{ .name = "__C_specific_handler", .arity = 4, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "returns an EXCEPTION_DISPOSITION; every value including zero is meaningful" },
    .{ .name = "lstrlenW", .arity = 1, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true },
};

pub const surface = export_contract.Surface{
    .dll_name = dll_name,
    .stem = stem,
    .exports = &exports,
};

/// Additional PE64 Kernel32 APIs implemented by the runtime but not imported
/// by the reference image used to generate `exports` above.
pub const pe64_runtime_exports = [_]export_contract.Export{
    .{ .name = "FindResourceA", .arity = 3, .convention = .handle, .behaviour = .modelled, .reviewed = true, .note = "returns the guest address of a matching IMAGE_RESOURCE_DATA_ENTRY" },
    .{ .name = "FindResourceW", .arity = 3, .convention = .handle, .behaviour = .modelled, .reviewed = true, .note = "returns the guest address of a matching IMAGE_RESOURCE_DATA_ENTRY" },
    .{ .name = "FindResourceExA", .arity = 4, .convention = .handle, .behaviour = .modelled, .reviewed = true, .note = "looks up an embedded resource by type, name, and language" },
    .{ .name = "FindResourceExW", .arity = 4, .convention = .handle, .behaviour = .modelled, .reviewed = true, .note = "looks up an embedded resource by type, name, and language" },
    .{ .name = "LoadResource", .arity = 2, .convention = .handle, .behaviour = .modelled, .reviewed = true, .note = "returns the checked guest address of resource bytes in the mapped image" },
    .{ .name = "LockResource", .arity = 1, .convention = .handle, .behaviour = .modelled, .reviewed = true, .note = "returns a validated guest pointer previously returned by LoadResource" },
    .{ .name = "SizeofResource", .arity = 2, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "returns the embedded resource byte count" },
    .{ .name = "FreeResource", .arity = 1, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "succeeds as the legacy no-op resource release operation" },
    .{ .name = "SetConsoleMode", .arity = 2, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "retains supported input/output mode flags for a valid console handle; redirected handles fail with ERROR_INVALID_HANDLE" },
    .{ .name = "ReadConsoleW", .arity = 5, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "reads UTF-8 terminal input into UTF-16 in processed line mode; raw mode and CONSOLE_READCONSOLE_CONTROL remain unsupported" },
    .{ .name = "GetNumberOfConsoleInputEvents", .arity = 2, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "counts unread keyboard INPUT_RECORD entries in the bounded console input buffer" },
    .{ .name = "PeekConsoleInputA", .arity = 4, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "copies unread input records without removing them; ANSI characters use the exposed OEM replacement behavior" },
    .{ .name = "PeekConsoleInputW", .arity = 4, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "copies unread Unicode input records without removing them" },
    .{ .name = "ReadConsoleInputA", .arity = 4, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "reads and removes queued keyboard input records; mouse and resize records are not generated by the headless terminal" },
    .{ .name = "ReadConsoleInputW", .arity = 4, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "reads and removes queued Unicode keyboard input records; mouse and resize records are not generated by the headless terminal" },
    .{ .name = "FlushConsoleInputBuffer", .arity = 1, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "discards queued terminal-derived input records for the guest console handle" },
    .{ .name = "Wow64EnableWow64FsRedirection", .arity = 1, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "returns FALSE with ERROR_INVALID_FUNCTION for the PE64 guest, which is not a WOW64 process" },
};

/// What this library's ABI says about one export, or null when the image does
/// not import it. Null is a real answer: it means the guest cannot reach this
/// name through the import table, whatever else it might do.
pub fn findExport(function_name: []const u8) ?export_contract.Export {
    if (surface.find(function_name)) |entry| return entry;
    for (pe64_runtime_exports) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, function_name)) return entry;
    }
    return null;
}

/// PE32-specific exports implemented by the runtime modules in this package.
/// This list stays separate from the generated x64 import surface so it does
/// not claim the PE64 runtime serves an API that only the PE32 path handles.
pub const pe32_runtime_exports = [_]export_contract.Export{
    .{ .name = "CompareStringEx", .arity = 9, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "PE32 provides stable en-US code-unit ordering and basic case-insensitive comparison flags" },
    .{ .name = "EnumSystemLocalesW", .arity = 2, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "enumerates the PE32 guest locale set exposed by the NLS runtime" },
    .{ .name = "FlsAlloc", .arity = 1, .convention = .handle, .behaviour = .modelled, .reviewed = true, .note = "allocates a Fiber Local Storage slot in the single-thread PE32 executor model and records its guest callback" },
    .{ .name = "FlsFree", .arity = 1, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "releases a guest FLS slot; callback invocation on thread teardown is outside the current single-thread model" },
    .{ .name = "FlsGetValue", .arity = 1, .convention = .handle, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "reads a guest FLS value from the current PE32 executor thread" },
    .{ .name = "FlsSetValue", .arity = 2, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "stores a guest FLS value in the current PE32 executor thread" },
    .{ .name = "GetLocaleInfoW", .arity = 4, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "returns the PE32 locale fields modeled by the Kernel32 NLS runtime" },
    .{ .name = "GetLocaleInfoEx", .arity = 4, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "returns the en-US locale fields explicitly modeled by the PE32 NLS runtime" },
    .{ .name = "GetUserDefaultLCID", .arity = 0, .convention = .zero_count, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "returns the PE32 environment's configured user locale identifier" },
    .{ .name = "IsValidLocale", .arity = 2, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "validates locale identifiers against the PE32 environment's installed locale set" },
    .{ .name = "IsValidLocaleName", .arity = 1, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "validates locale names against the PE32 environment's installed locale set" },
    .{ .name = "LCMapStringEx", .arity = 9, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "maps PE32 locale strings using the en-US case mapping flags implemented by the runtime" },
    .{ .name = "LocaleNameToLCID", .arity = 2, .convention = .zero_count, .behaviour = .modelled, .reviewed = true, .note = "maps the modeled en-US, invariant, and default locale names to LCIDs" },
};

pub fn findPe32RuntimeExport(function_name: []const u8) ?export_contract.Export {
    for (pe32_runtime_exports) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, function_name)) return entry;
    }
    return null;
}

test "the declared surface is complete, unique, and agrees with itself" {
    try std.testing.expect(exports.len != 0);
    try std.testing.expect(!export_contract.hasDuplicate(&exports));
    for (exports) |entry| {
        try std.testing.expect(entry.name.len != 0);
        if (entry.arity) |arity| try std.testing.expect(arity <= export_contract.max_declared_arity);
        // A name declared here must also be findable, or `findExport` and the
        // table would disagree about the same library.
        try std.testing.expect(findExport(entry.name) != null);
    }
    try std.testing.expectEqual(@as(?export_contract.Export, null), findExport("__not_in_this_dll__"));
    // Every degraded name is part of the surface: the two lists described the
    // same library and nothing compared them.
    for (degraded_imports) |name| {
        try std.testing.expect(findExport(name) != null);
    }
}
// --- end generated export table ---
