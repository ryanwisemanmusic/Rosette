//! Guest-owned WinRT apartment initialization for the COM-base DLL surface.
//!
//! This models apartment reference counting only. It does not provide WinRT
//! activation factories, HSTRING storage, or host COM objects.

const hresult_s_ok: u32 = 0;
const hresult_s_false: u32 = 1;
const hresult_invalid_argument: u32 = 0x8007_0057;

pub fn initialize(apartment_count: *u32, init_type: u32) u32 {
    // RO_INIT_SINGLETHREADED and RO_INIT_MULTITHREADED are the only valid
    // initialization modes.
    if (init_type > 1) return hresult_invalid_argument;
    const previous_count = apartment_count.*;
    apartment_count.* +|= 1;
    return if (previous_count == 0) hresult_s_ok else hresult_s_false;
}

pub fn uninitialize(apartment_count: *u32) void {
    if (apartment_count.* != 0) apartment_count.* -= 1;
}
