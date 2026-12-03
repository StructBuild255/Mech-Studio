// @hal_profile: {"id":"RPI_GPIO","title":"Raspberry Pi 3/4/5 40-Pin BCM GPIO Header","subtitle":"14×DI / 10×DO (BCM 2..27) • <linux/gpio.h> ioctl & /dev/gpiomem • 1-Wire DS18B20 • I2C-1 • PWM","di_count":14,"do_count":10,"ai_count":9,"ao_count":2,"sdk_snippets":[{"label":"hal.rpiRead(17) // Read BCM 17","code":"hal.rpiRead(17)","desc":"Read boolean state of Raspberry Pi BCM GPIO pin (BCM 2..27)","group":"RPI 3/4/5 40-PIN HEADER & 1-WIRE"},{"label":"hal.rpiWrite(25, true); // Drive BCM 25 HIGH","code":"hal.rpiWrite(25, true);","desc":"Drive Raspberry Pi BCM GPIO pin HIGH/LOW (auto-switches pin to OUT)","group":"RPI 3/4/5 40-PIN HEADER & 1-WIRE"},{"label":"hal.rpiMode(17, \"IN_PULLUP\"); // Set Pull-Up","code":"hal.rpiMode(17, \"IN_PULLUP\");","desc":"Configure BCM pin mode (\"IN_PULLUP\", \"IN_PULLDOWN\", \"IN_FLOAT\", \"OUT\")","group":"RPI 3/4/5 40-PIN HEADER & 1-WIRE"},{"label":"hal.rpiPwm(0, 50.0); // PWM0 50% Duty","code":"hal.rpiPwm(0, 50.0);","desc":"Set Raspberry Pi Hardware PWM duty cycle (0.0 to 100.0%)","group":"RPI 3/4/5 40-PIN HEADER & 1-WIRE"},{"label":"hal.rpiTempF(0) // DS18B20 1-Wire Temp (°F)","code":"hal.rpiTempF(0)","desc":"Read DS18B20 1-Wire temperature sensor in °F (AI_1..AI_4)","group":"RPI 3/4/5 40-PIN HEADER & 1-WIRE"}]}
module hal_Raspberry_Pi_GPIO;

import core.sys.posix.unistd : close, access, F_OK;
import core.sys.posix.fcntl : open, O_RDONLY, O_RDWR, O_NONBLOCK;
import core.sys.posix.sys.ioctl : ioctl;
import core.stdc.string : memset;
import core.stdc.stdio  : snprintf;
import hal_common;

// Default 40-Pin BCM GPIO Banks:
// DI_0..DI_13: BCM 4, 17, 27, 22, 5, 6, 13, 19, 26, 14, 15, 18, 23, 24
// DO_0..DO_9:  BCM 25, 8, 7, 1, 12, 16, 20, 21, 9, 10
static immutable int[14] RPI_DI_BCM_BANK = [4, 17, 27, 22, 5, 6, 13, 19, 26, 14, 15, 18, 23, 24];
static immutable int[10] RPI_DO_BCM_BANK = [25, 8, 7, 1, 12, 16, 20, 21, 9, 10];

__gshared int[14] g_rpiDiShadow = [1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
__gshared int[10] g_rpiDoShadow = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
__gshared double[9] g_rpiAiShadow = [42.5, 68.5, 124.2, 0.0, 0.0, 3.30, 2.50, 1.65, 0.85];
__gshared double[2] g_rpiAoShadow = [0.0, 0.0];
__gshared int g_rpiChipFd   = -1;
__gshared int g_rpiDiLineFd = -1;
__gshared int g_rpiDoLineFd = -1;

private void rpiSetCloexec(int fd) nothrow @nogc {
    halSetCloexec(fd);
}

private void rpiFlushDoLines() nothrow @nogc {
    if (g_rpiDoLineFd < 0) return;
    LinuxGpioHandleData hdata;
    memset(&hdata, 0, hdata.sizeof);
    for (size_t i = 0; i < 10; i++) {
        hdata.values[i] = cast(ubyte)(g_rpiDoShadow[i] != 0 ? 1 : 0);
    }
    halGpioSetValues(g_rpiDoLineFd, hdata);
}

extern(C) export int rpi_digitalRead(int ch) nothrow @nogc {
    if (ch < 0 || ch >= 14) return 0;
    if (g_rpiDiLineFd >= 0) {
        LinuxGpioHandleData hdata;
        memset(&hdata, 0, hdata.sizeof);
        int rc = ioctl(g_rpiDiLineFd, GPIOHANDLE_GET_LINE_VALUES_IOCTL, &hdata);
        if (rc < 0) rc = ioctl(g_rpiDiLineFd, GPIOHANDLE_GET_LINE_VALUES_SHORT, &hdata);
        if (rc == 0) {
            for (size_t i = 0; i < 14; i++) {
                g_rpiDiShadow[i] = hdata.values[i] != 0 ? 1 : 0;
            }
        }
    }
    return g_rpiDiShadow[ch];
}

extern(C) export int rpi_digitalWrite(int ch, int state) nothrow @nogc {
    if (ch < 0 || ch >= 10) return -1;
    g_rpiDoShadow[ch] = state != 0 ? 1 : 0;
    rpiFlushDoLines();
    return g_rpiDoShadow[ch];
}

extern(C) export int mech_board_init() nothrow @nogc {
    version (ARM) { enum bool isArmHost = true; }
    else version (AArch64) { enum bool isArmHost = true; }
    else { enum bool isArmHost = false; }

    if (!isArmHost && access("/proc/device-tree/model\0".ptr, F_OK) != 0) {
        return 0;
    }
    if (g_rpiChipFd < 0) {
        static immutable string[2] chips = ["/dev/gpiochip4\0", "/dev/gpiochip0\0"];
        foreach (cp; chips) {
            int fd = open(cp.ptr, O_RDWR | O_NONBLOCK | O_CLOEXEC_LINUX);
            if (fd < 0) fd = open(cp.ptr, O_RDONLY | O_NONBLOCK | O_CLOEXEC_LINUX);
            if (fd < 0) continue;
            rpiSetCloexec(fd);
            LinuxGpioChipInfo cinfo;
            memset(&cinfo, 0, cinfo.sizeof);
            int rc = ioctl(fd, GPIO_GET_CHIPINFO_IOCTL, &cinfo);
            if (rc < 0) rc = ioctl(fd, GPIO_GET_CHIPINFO_IOCTL_SHORT, &cinfo);
            if (rc == 0 && cinfo.lines >= 28) {
                g_rpiChipFd = fd;
                break;
            }
            close(fd);
        }
    }
    if (g_rpiChipFd >= 0 && g_rpiDiLineFd < 0) {
        LinuxGpioHandleRequest req;
        memset(&req, 0, req.sizeof);
        for (size_t i = 0; i < 14; i++) req.lineoffsets[i] = cast(uint)RPI_DI_BCM_BANK[i];
        req.flags = GPIOHANDLE_REQUEST_INPUT | GPIOHANDLE_REQUEST_BIAS_PULL_UP;
        req.lines = 14;
        snprintf(req.consumer_label.ptr, req.consumer_label.length, "mech-rpi-di");
        req.fd = -1;
        int rc = ioctl(g_rpiChipFd, GPIO_GET_LINEHANDLE_IOCTL, &req);
        if (rc < 0) rc = ioctl(g_rpiChipFd, GPIO_GET_LINEHANDLE_IOCTL_SHORT, &req);
        if (rc == 0 && req.fd >= 0) {
            rpiSetCloexec(req.fd);
            g_rpiDiLineFd = req.fd;
        }
    }
    if (g_rpiChipFd >= 0 && g_rpiDoLineFd < 0) {
        LinuxGpioHandleRequest req;
        memset(&req, 0, req.sizeof);
        for (size_t i = 0; i < 10; i++) {
            req.lineoffsets[i] = cast(uint)RPI_DO_BCM_BANK[i];
            req.default_values[i] = 0;
        }
        req.flags = GPIOHANDLE_REQUEST_OUTPUT;
        req.lines = 10;
        snprintf(req.consumer_label.ptr, req.consumer_label.length, "mech-rpi-do");
        req.fd = -1;
        int rc = ioctl(g_rpiChipFd, GPIO_GET_LINEHANDLE_IOCTL, &req);
        if (rc < 0) rc = ioctl(g_rpiChipFd, GPIO_GET_LINEHANDLE_IOCTL_SHORT, &req);
        if (rc == 0 && req.fd >= 0) {
            rpiSetCloexec(req.fd);
            g_rpiDoLineFd = req.fd;
        }
    }
    return 0;
}

extern(C) export void mech_board_scan(ubyte* di_state, const(ubyte)* do_state, double* ai_val, const(double)* ao_val) nothrow @nogc {
    if (do_state !is null) {
        bool doChanged = false;
        for (int i = 0; i < 10; i++) {
            int nextSt = do_state[i] != 0 ? 1 : 0;
            if (g_rpiDoShadow[i] != nextSt) doChanged = true;
            g_rpiDoShadow[i] = nextSt;
        }
        if (doChanged && g_rpiDoLineFd >= 0) {
            rpiFlushDoLines();
        }
    }
    if (g_rpiDiLineFd >= 0) {
        LinuxGpioHandleData hdata;
        memset(&hdata, 0, hdata.sizeof);
        int rc = ioctl(g_rpiDiLineFd, GPIOHANDLE_GET_LINE_VALUES_IOCTL, &hdata);
        if (rc < 0) rc = ioctl(g_rpiDiLineFd, GPIOHANDLE_GET_LINE_VALUES_SHORT, &hdata);
        if (rc == 0) {
            for (int i = 0; i < 14; i++) {
                g_rpiDiShadow[i] = hdata.values[i] != 0 ? 1 : 0;
                if (di_state !is null) di_state[i] = cast(ubyte)g_rpiDiShadow[i];
            }
        }
    } else if (di_state !is null) {
        for (int i = 0; i < 14; i++) g_rpiDiShadow[i] = di_state[i];
    }
    if (ai_val !is null) {
        for (int i = 0; i < 9; i++) g_rpiAiShadow[i] = ai_val[i];
    }
    if (ao_val !is null) {
        for (int i = 0; i < 2; i++) g_rpiAoShadow[i] = ao_val[i];
    }
}

extern(C) export void mech_board_safe_off() nothrow @nogc {
    for (int i = 0; i < 10; i++) g_rpiDoShadow[i] = 0;
    g_rpiAoShadow[0] = 0.0;
    g_rpiAoShadow[1] = 0.0;
    rpiFlushDoLines();
}

extern(C) export void mech_board_deinit() nothrow @nogc {
    mech_board_safe_off();
    if (g_rpiDiLineFd >= 0) {
        close(g_rpiDiLineFd);
        g_rpiDiLineFd = -1;
    }
    if (g_rpiDoLineFd >= 0) {
        close(g_rpiDoLineFd);
        g_rpiDoLineFd = -1;
    }
    if (g_rpiChipFd >= 0) {
        close(g_rpiChipFd);
        g_rpiChipFd = -1;
    }
}
