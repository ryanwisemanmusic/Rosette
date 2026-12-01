//! Fail-closed PE32 import routes for symbols without a behavioral thunk.
//! Exact x86 stack-word counts come from Win32 prototypes; fallback routing is not implementation.
const std = @import("std");
const Executor = @import("../instruction_operations.zig").Executor;
const abi = @import("../abi_handshake.zig");

pub const ReturnKind = enum { win32, status, hresult, wait_failed, void, terminate_thread };
pub const Spec = struct { name: []const u8, stack_words: u8, return_kind: ReturnKind };

const error_call_not_implemented: u32 = 120;
const error_not_supported: u32 = 50;
const e_not_implemented: u32 = 0x8000_4001;
const wait_failed: u32 = std.math.maxInt(u32);

const specs = [_]Spec{
    .{ .name = "ActivateKeyboardLayout", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "AddFontResourceW", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "AdjustWindowRectEx", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "Arc", .stack_words = 9, .return_kind = .win32 },
    .{ .name = "BringWindowToTop", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "CallNextHookEx", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "CharLowerBuffW", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "CharToOemBuffA", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "CharUpperBuffW", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "Chord", .stack_words = 9, .return_kind = .win32 },
    .{ .name = "CLSIDFromProgID", .stack_words = 2, .return_kind = .hresult },
    .{ .name = "CLSIDFromString", .stack_words = 2, .return_kind = .hresult },
    .{ .name = "CoCreateInstance", .stack_words = 5, .return_kind = .hresult },
    .{ .name = "CoDisconnectObject", .stack_words = 2, .return_kind = .hresult },
    .{ .name = "CoFreeUnusedLibraries", .stack_words = 0, .return_kind = .void },
    .{ .name = "CopyFileW", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "CoTaskMemFree", .stack_words = 0, .return_kind = .void },
    .{ .name = "CreateBitmap", .stack_words = 5, .return_kind = .win32 },
    .{ .name = "CreateDIBitmap", .stack_words = 6, .return_kind = .win32 },
    .{ .name = "CreateHalftonePalette", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "CreateIcon", .stack_words = 7, .return_kind = .win32 },
    .{ .name = "CreateMutexW", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "CreateNamedPipeW", .stack_words = 8, .return_kind = .win32 },
    .{ .name = "CreatePenIndirect", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "CreateRectRgn", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "CreateThread", .stack_words = 6, .return_kind = .win32 },
    .{ .name = "DefFrameProcW", .stack_words = 5, .return_kind = .win32 },
    .{ .name = "DefMDIChildProcW", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "DestroyIcon", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "DeviceIoControl", .stack_words = 8, .return_kind = .win32 },
    .{ .name = "DispatchMessageA", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "DrawFrameControl", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "DrawIcon", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "DrawIconEx", .stack_words = 9, .return_kind = .win32 },
    .{ .name = "Ellipse", .stack_words = 5, .return_kind = .win32 },
    .{ .name = "EnableScrollBar", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "EnableWindow", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "EnumCalendarInfoW", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "EnumCalendarInfoA", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "ExcludeClipRect", .stack_words = 5, .return_kind = .win32 },
    .{ .name = "ExitThread", .stack_words = 1, .return_kind = .terminate_thread },
    .{ .name = "ExitWindowsEx", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "ExtFloodFill", .stack_words = 5, .return_kind = .win32 },
    .{ .name = "ExtractIconW", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "ExtTextOutW", .stack_words = 8, .return_kind = .win32 },
    .{ .name = "FindWindowExW", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "FindWindowW", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "FindFirstFileA", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "FlushFileBuffers", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "FrameRgn", .stack_words = 5, .return_kind = .win32 },
    .{ .name = "GetActiveObject", .stack_words = 3, .return_kind = .hresult },
    .{ .name = "GetBitmapBits", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "GetBrushOrgEx", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "GetClassLongW", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "GetClipBox", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "GetComputerNameW", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "GetCurrentPositionEx", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "GetCursor", .stack_words = 0, .return_kind = .win32 },
    .{ .name = "GetDateFormatW", .stack_words = 6, .return_kind = .win32 },
    .{ .name = "GetDCEx", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "GetDCOrgEx", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "GetDiskFreeSpaceW", .stack_words = 5, .return_kind = .win32 },
    .{ .name = "GetErrorInfo", .stack_words = 2, .return_kind = .hresult },
    .{ .name = "GetIconInfo", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "GetKeyboardState", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "GetKeyNameTextW", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "GetKeyState", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "GetLastActivePopup", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "GetMessagePos", .stack_words = 0, .return_kind = .win32 },
    .{ .name = "GetOpenFileNameW", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "GetOverlappedResult", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "GetPaletteEntries", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "GetPrivateProfileStringW", .stack_words = 6, .return_kind = .win32 },
    .{ .name = "GetProfileStringW", .stack_words = 5, .return_kind = .win32 },
    .{ .name = "GetRgnBox", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "GetSaveFileNameW", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "GetScrollInfo", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "GetScrollPos", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "GetScrollRange", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "GetShortPathNameW", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "GetSystemPaletteEntries", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "GetTopWindow", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "GetUserNameW", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "GetWindowDC", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "GetWindowOrgEx", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "GetWindowTextW", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "ImageList_Add", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "ImageList_BeginDrag", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "ImageList_Create", .stack_words = 5, .return_kind = .win32 },
    .{ .name = "ImageList_Destroy", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "ImageList_DragEnter", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "ImageList_DragLeave", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "ImageList_DragMove", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "ImageList_DragShowNolock", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "ImageList_Draw", .stack_words = 6, .return_kind = .win32 },
    .{ .name = "ImageList_DrawEx", .stack_words = 10, .return_kind = .win32 },
    .{ .name = "ImageList_EndDrag", .stack_words = 0, .return_kind = .void },
    .{ .name = "ImageList_GetBkColor", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "ImageList_GetDragImage", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "ImageList_GetIconSize", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "ImageList_GetImageCount", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "ImageList_Read", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "ImageList_Remove", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "ImageList_SetBkColor", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "ImageList_SetIconSize", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "ImageList_SetImageCount", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "ImageList_Write", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "InflateRect", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "IntersectClipRect", .stack_words = 5, .return_kind = .win32 },
    .{ .name = "IntersectRect", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "IsChild", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "IsDBCSLeadByte", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "IsDialogMessageA", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "IsDialogMessageW", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "IsRectEmpty", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "IsWindowEnabled", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "IsZoomed", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "LineDDA", .stack_words = 6, .return_kind = .win32 },
    .{ .name = "LineTo", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "LoadBitmapW", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "LoadKeyboardLayoutW", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "LoadTypeLib", .stack_words = 2, .return_kind = .hresult },
    .{ .name = "lstrcmpW", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "MapVirtualKeyW", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "MessageBeep", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "MoveFileExW", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "MoveFileW", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "MoveToEx", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "OemToCharBuffA", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "OffsetRect", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "OpenMutexW", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "OpenProcess", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "PeekMessageA", .stack_words = 5, .return_kind = .win32 },
    .{ .name = "Pie", .stack_words = 9, .return_kind = .win32 },
    .{ .name = "Polyline", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "PtInRect", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "RectVisible", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "RegCreateKeyExW", .stack_words = 9, .return_kind = .status },
    .{ .name = "RegDeleteKeyW", .stack_words = 2, .return_kind = .status },
    .{ .name = "RegDeleteValueW", .stack_words = 2, .return_kind = .status },
    .{ .name = "RegEnumKeyExW", .stack_words = 8, .return_kind = .status },
    .{ .name = "RegEnumValueW", .stack_words = 8, .return_kind = .status },
    .{ .name = "RegFlushKey", .stack_words = 1, .return_kind = .status },
    .{ .name = "RegisterTypeLib", .stack_words = 3, .return_kind = .hresult },
    .{ .name = "RaiseException", .stack_words = 4, .return_kind = .void },
    .{ .name = "RtlUnwind", .stack_words = 4, .return_kind = .void },
    .{ .name = "RegQueryInfoKeyW", .stack_words = 12, .return_kind = .status },
    .{ .name = "ReleaseMutex", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "RemoveFontResourceW", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "ReplyMessage", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "RestoreDC", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "RoundRect", .stack_words = 7, .return_kind = .win32 },
    .{ .name = "SafeArrayCreate", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "SafeArrayGetElement", .stack_words = 3, .return_kind = .hresult },
    .{ .name = "SafeArrayGetLBound", .stack_words = 3, .return_kind = .hresult },
    .{ .name = "SafeArrayGetUBound", .stack_words = 3, .return_kind = .hresult },
    .{ .name = "SafeArrayPtrOfIndex", .stack_words = 3, .return_kind = .hresult },
    .{ .name = "SafeArrayPutElement", .stack_words = 3, .return_kind = .hresult },
    .{ .name = "SaveDC", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "ScrollWindow", .stack_words = 5, .return_kind = .win32 },
    .{ .name = "ScrollWindowEx", .stack_words = 8, .return_kind = .win32 },
    .{ .name = "SendMessageA", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "SendMessageTimeoutW", .stack_words = 7, .return_kind = .win32 },
    .{ .name = "SetDIBColorTable", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "SetFocus", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "SetNamedPipeHandleState", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "SetRect", .stack_words = 5, .return_kind = .win32 },
    .{ .name = "SetRectEmpty", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "SetScrollInfo", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "SetScrollPos", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "SetScrollRange", .stack_words = 5, .return_kind = .win32 },
    .{ .name = "SetThreadLocale", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "SetWindowsHookExW", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "SHBrowseForFolderW", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "SHChangeNotify", .stack_words = 4, .return_kind = .void },
    .{ .name = "ShellExecuteExW", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "ShellExecuteW", .stack_words = 6, .return_kind = .win32 },
    .{ .name = "SHGetMalloc", .stack_words = 1, .return_kind = .hresult },
    .{ .name = "SHGetPathFromIDListW", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "ShowOwnedPopups", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "ShowScrollBar", .stack_words = 3, .return_kind = .win32 },
    .{ .name = "SignalObjectAndWait", .stack_words = 4, .return_kind = .wait_failed },
    .{ .name = "StringFromCLSID", .stack_words = 2, .return_kind = .hresult },
    .{ .name = "SwitchToThread", .stack_words = 0, .return_kind = .win32 },
    .{ .name = "TerminateProcess", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "TrackPopupMenu", .stack_words = 7, .return_kind = .win32 },
    .{ .name = "TransactNamedPipe", .stack_words = 7, .return_kind = .win32 },
    .{ .name = "TranslateMDISysAccel", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "UnhookWindowsHookEx", .stack_words = 1, .return_kind = .win32 },
    .{ .name = "UnregisterClassW", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "VariantChangeType", .stack_words = 4, .return_kind = .hresult },
    .{ .name = "VariantChangeTypeEx", .stack_words = 5, .return_kind = .hresult },
    .{ .name = "VariantCopyInd", .stack_words = 2, .return_kind = .hresult },
    .{ .name = "VariantInit", .stack_words = 1, .return_kind = .void },
    .{ .name = "WaitForInputIdle", .stack_words = 2, .return_kind = .wait_failed },
    .{ .name = "WaitForMultipleObjectsEx", .stack_words = 5, .return_kind = .wait_failed },
    .{ .name = "WindowFromPoint", .stack_words = 2, .return_kind = .win32 },
    .{ .name = "WNetCloseEnum", .stack_words = 1, .return_kind = .status },
    .{ .name = "WNetEnumResourceW", .stack_words = 4, .return_kind = .status },
    .{ .name = "WNetGetConnectionW", .stack_words = 3, .return_kind = .status },
    .{ .name = "WNetGetUniversalNameW", .stack_words = 4, .return_kind = .status },
    .{ .name = "WNetOpenEnumW", .stack_words = 5, .return_kind = .status },
    .{ .name = "WritePrivateProfileStringW", .stack_words = 4, .return_kind = .win32 },
    .{ .name = "WriteProfileStringW", .stack_words = 3, .return_kind = .win32 },
};

pub fn fallbackSpecs() []const Spec {
    return specs[0..];
}

fn findSpec(name: []const u8) ?Spec {
    for (specs) |spec| if (std.mem.eql(u8, spec.name, name)) return spec;
    return null;
}

fn traceEnabled() bool {
    const value = std.c.getenv("ROSETTE_PE32_IMPORT_FALLBACK_TRACE") orelse return false;
    return value[0] != 0 and value[0] != '0';
}

fn failClosed(ex: *Executor) void {
    const spec = findSpec(ex.active_import_name) orelse {
        ex.terminated = true;
        return;
    };
    const frame = abi.CallFrame.raw(ex, spec.stack_words);
    const old_eax = ex.regs.eax;
    var result: u32 = 0;
    switch (spec.return_kind) {
        .win32 => ex.win32_last_error = error_call_not_implemented,
        .status => result = if (std.mem.startsWith(u8, spec.name, "WNet")) error_not_supported else error_call_not_implemented,
        .hresult => result = e_not_implemented,
        .wait_failed => {
            ex.win32_last_error = error_call_not_implemented;
            result = wait_failed;
        },
        .void => {
            ex.win32_last_error = error_call_not_implemented;
            result = old_eax;
        },
        .terminate_thread => {
            ex.terminated = true;
            result = old_eax;
        },
    }
    if (traceEnabled()) std.debug.print("PE32_IMPORT_FALLBACK name={s} argc={d} kind={s} result=0x{X:0>8} eip=0x{X:0>8}\n", .{ spec.name, spec.stack_words, @tagName(spec.return_kind), result, ex.regs.eip });
    frame.finish(result);
}

pub fn register(ex: *Executor) usize {
    var installed: usize = 0;
    for (specs) |spec| {
        if (ex.import_table.get(spec.name) != null) continue;
        ex.import_table.put(spec.name, failClosed) catch continue;
        installed += 1;
    }
    return installed;
}

test "PE32 import fallbacks clean exact stdcall words and return failure by API family" {
    var ex = Executor.init(std.testing.allocator, 4096);
    defer ex.deinit();
    ex.regs.esp = 1044;
    _ = register(&ex);
    ex.push(0x1111_1111);
    ex.push(0x2222_2222);
    ex.push(0x3333_3333);
    ex.push(0x4444_4444);
    ex.push(0x5555_5555);
    ex.dispatch_import("GetDiskFreeSpaceW");
    try std.testing.expectEqual(@as(u32, 0), ex.regs.eax);
    try std.testing.expectEqual(@as(u32, 120), ex.win32_last_error);
    try std.testing.expectEqual(@as(u32, 1044), ex.regs.esp);
    ex.regs.esp = 1024;
    ex.win32_last_error = 77;
    ex.push(0);
    ex.push(0);
    ex.push(0);
    ex.dispatch_import("SafeArrayGetElement");
    try std.testing.expectEqual(e_not_implemented, ex.regs.eax);
    try std.testing.expectEqual(@as(u32, 77), ex.win32_last_error);
    try std.testing.expectEqual(@as(u32, 1024), ex.regs.esp);
}
