module shm_layout;

// Canonical single source of truth from Mech-ABI v0.5.4 (/dev/shm/mech_gvl v3)
import mech.abi : MECH_ABI_VERSION;
public import mech.abi.shm;

static assert(MECH_ABI_VERSION == "0.5.4", "Mech-ABI version mismatch");
