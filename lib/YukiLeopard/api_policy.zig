//! Static import-name risk classification for YukiLeopard.
//!
//! Imports describe capabilities a PE can request. Their presence is a
//! conservative review signal, not proof that code calls the API. Keep this
//! table separate from PE parsing so new families can be reviewed and tested
//! without growing the image parser.

const std = @import("std");

pub const ImportRisks = packed struct(u16) {
    filesystem_write: bool = false,
    process_control: bool = false,
    executable_memory: bool = false,
    device_io: bool = false,
    network: bool = false,
    registry: bool = false,
    dynamic_load: bool = false,
    remote_process_open: bool = false,
    remote_memory_write: bool = false,
    remote_execution_handoff: bool = false,
    filesystem_access: bool = false,
    process_inspection: bool = false,
    ordinal_import: bool = false,
    credential_access: bool = false,
    anti_analysis: bool = false,
    service_persistence: bool = false,

    /// A combination commonly used to inject code into another process.
    /// Import presence is a capability signal, not proof of a call.
    pub fn hasRemoteCodeInjectionCapability(self: ImportRisks) bool {
        return self.remote_process_open and self.remote_memory_write and self.remote_execution_handoff;
    }
};

pub fn classifyImport(name: []const u8, risks: *ImportRisks) void {
    if (anyPrefix(name, &.{
        "CreateFile",    "ReadFile",     "NtCreateFile",      "ZwCreateFile", "NtOpenFile",         "ZwOpenFile",
        "FindFirstFile", "FindNextFile", "GetFileAttributes", "GetFileSize",  "GetFileInformation", "GetFullPathName",
        "GetTempPath",   "SearchPath",
    }) or anyExact(name, &.{ "fopen", "_wfopen", "_fsopen", "open", "_open", "_wopen", "read", "_read", "stat", "_stat", "_wstat" })) {
        risks.filesystem_access = true;
    }
    if (anyPrefix(name, &.{
        "CreateFile",        "NtCreateFile",         "ZwCreateFile",         "WriteFile",       "DeleteFile",   "MoveFile",
        "SetFileAttributes", "CopyFile",             "WritePrivateProfile",  "CreateDirectory", "SetEndOfFile", "NtWriteFile",
        "ZwWriteFile",       "NtSetInformationFile", "ZwSetInformationFile",
    }) or anyExact(name, &.{ "fwrite", "_wfwrite", "fputs", "fputc", "write", "_write", "remove", "unlink", "_unlink", "rename", "mkdir", "_mkdir" })) {
        risks.filesystem_write = true;
    }
    if (anyPrefix(name, &.{
        "OpenProcess",         "NtOpenProcess",             "ZwOpenProcess",             "CreateProcess",    "CreateRemoteThread",
        "WriteProcessMemory",  "NtWriteVirtualMemory",      "ZwWriteVirtualMemory",      "TerminateProcess", "SuspendThread",
        "ResumeThread",        "OpenSCManager",             "CreateService",             "OpenService",      "StartService",
        "ChangeServiceConfig", "OpenProcessToken",          "AdjustTokenPrivileges",     "DuplicateToken",   "NtLoadDriver",
        "ZwLoadDriver",        "NtQueryInformationProcess", "ZwQueryInformationProcess", "ShellExecuteEx",   "SetWindowsHookEx",
    }) or anyExact(name, &.{ "WinExec", "system", "_wsystem", "ShellExecuteA", "ShellExecuteW" })) {
        risks.process_control = true;
    }
    if (anyPrefix(name, &.{
        "VirtualAlloc",           "VirtualProtect",          "WriteProcessMemory",      "NtWriteVirtualMemory",
        "ZwWriteVirtualMemory",   "NtAllocateVirtualMemory", "ZwAllocateVirtualMemory", "NtProtectVirtualMemory",
        "ZwProtectVirtualMemory", "NtMapViewOfSection",      "ZwMapViewOfSection",      "NtUnmapViewOfSection",
        "ZwUnmapViewOfSection",
    })) {
        risks.executable_memory = true;
    }
    if (anyPrefix(name, &.{ "DeviceIoControl", "NtDeviceIoControlFile", "ZwDeviceIoControlFile", "SetupDi", "CM_" })) {
        risks.device_io = true;
    }
    if (anyExact(name, &.{
        "socket",        "connect",       "send",        "recv", "sendto", "recvfrom",
        "gethostbyname", "gethostbyaddr", "gethostname",
    }) or anyPrefix(name, &.{
        "Internet",    "URLDownload", "URLOpen",   "WinHttp",      "Http",          "WSA",         "DnsQuery",
        "getaddrinfo", "RasDial",     "RasHangUp", "NetShareEnum", "NetServerEnum", "NetUserEnum", "NetUseEnum",
    })) {
        risks.network = true;
    }
    if (anyPrefix(name, &.{
        "RegOpen",          "RegCreate",        "RegSet",      "RegDelete",     "RegQuery",        "RegEnum",         "RegCloseKey",
        "RegFlushKey",      "RegNotify",        "RegConnect",  "RegLoad",       "RegSave",         "RegUnLoad",       "RegReplace",
        "RegRestore",       "RegOverride",      "RegCopy",     "RegRename",     "RegGetValue",     "RegDisable",      "NtOpenKey",
        "ZwOpenKey",        "NtCreateKey",      "ZwCreateKey", "NtSetValueKey", "ZwSetValueKey",   "NtDeleteKey",     "ZwDeleteKey",
        "NtDeleteValueKey", "ZwDeleteValueKey", "NtQueryKey",  "ZwQueryKey",    "NtQueryValueKey", "ZwQueryValueKey", "NtEnumerateKey",
        "ZwEnumerateKey",
    })) {
        risks.registry = true;
    }
    if (anyPrefix(name, &.{ "LoadLibrary", "GetProcAddress", "LdrLoadDll", "LdrGetProcedureAddress", "LoadPackagedLibrary" })) {
        risks.dynamic_load = true;
    }
    if (anyExact(name, &.{ "OpenProcess", "NtOpenProcess", "ZwOpenProcess" })) risks.remote_process_open = true;
    if (anyExact(name, &.{ "WriteProcessMemory", "NtWriteVirtualMemory", "ZwWriteVirtualMemory" })) risks.remote_memory_write = true;
    if (anyPrefix(name, &.{
        "CreateToolhelp32Snapshot",  "Process32",                "Module32",                 "EnumProcesses",             "GetModuleFileNameEx",
        "QueryFullProcessImageName", "NtQuerySystemInformation", "ZwQuerySystemInformation", "NtQueryInformationProcess", "ZwQueryInformationProcess",
    })) {
        risks.process_inspection = true;
    }
    if (anyPrefix(name, &.{ "CreateRemoteThread", "SetWindowsHookEx" }) or anyExact(name, &.{
        "NtCreateThreadEx", "ZwCreateThreadEx",   "RtlCreateUserThread",
        "QueueUserAPC",     "QueueUserAPC2",      "NtQueueApcThread",
        "ZwQueueApcThread", "NtQueueApcThreadEx", "ZwQueueApcThreadEx",
        "SetThreadContext", "NtSetContextThread", "ZwSetContextThread",
    })) {
        risks.remote_execution_handoff = true;
    }
    if (anyPrefix(name, &.{
        "CredRead",       "CredEnumerate",     "CredWrite",          "CredDelete",           "CredUnprotect",          "CredBackup",
        "CredRestore",    "CredGetTargetInfo", "CryptUnprotectData", "CryptUnprotectMemory", "LsaRetrievePrivateData", "LsaStorePrivateData",
        "VaultOpenVault", "VaultEnumerate",    "VaultGet",
    })) {
        risks.credential_access = true;
    }
    if (anyExact(name, &.{ "IsDebuggerPresent", "CheckRemoteDebuggerPresent" })) risks.anti_analysis = true;
    if (anyPrefix(name, &.{
        "CreateService",  "StartService",  "ChangeServiceConfig", "OpenSCManager", "OpenService",
        "ControlService", "DeleteService", "NtLoadDriver",        "ZwLoadDriver",
    })) {
        risks.service_persistence = true;
    }
}

fn anyPrefix(name: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |prefix| {
        if (name.len >= prefix.len and std.ascii.eqlIgnoreCase(name[0..prefix.len], prefix)) return true;
    }
    return false;
}

fn anyExact(name: []const u8, candidates: []const []const u8) bool {
    for (candidates) |candidate| {
        if (std.ascii.eqlIgnoreCase(name, candidate)) return true;
    }
    return false;
}
