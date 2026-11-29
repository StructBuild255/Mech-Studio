// @hal_profile: {"id":"GENERIC_LINUX_X86","title":"Generic Linux x86_64 Workstation / Industrial Server (4x DI / 4x DO / 1x AI / 1x AO • /dev/shm Backplane)","di_count":4,"do_count":4,"ai_count":1,"ao_count":1,"sdk_snippets":[{"label":"hal.profile()","code":"hal.profile()","desc":"Return active host hardware target profile string","group":"UNIVERSAL HOST HAL"}]}
module hal_Generic_Linux_X86;

extern(C) export int mech_board_init() nothrow @nogc {
    return 0;
}

extern(C) export void mech_board_scan(ubyte* di_state, const(ubyte)* do_state, double* ai_val, const(double)* ao_val) nothrow @nogc {
}

extern(C) export void mech_board_safe_off() nothrow @nogc {
}

extern(C) export void mech_board_deinit() nothrow @nogc {
}
