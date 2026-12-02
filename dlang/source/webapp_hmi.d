module webapp_hmi;

import core.sync.mutex : Mutex;
import std.string : strip, toUpper, toLower, replace, indexOf, startsWith, endsWith;
import std.conv : to;
import std.json;
import std.format : format;
import std.math : fabs, round, pow, fmax, fmin, isFinite;
import std.process : spawnProcess, kill, Pid;
import shm_gvl;
import hmi.widget_spec : isInteractiveHmiWidgetType;

int inferHmiStepDecimals(double stepVal, int explicitPrecision = -1) pure nothrow @nogc {
    if (explicitPrecision >= 0) {
        return explicitPrecision > 6 ? 6 : explicitPrecision;
    }
    if (!isFinite(stepVal) || stepVal <= 0.0) return 1;
    double a = fabs(stepVal);
    for (int d = 0; d <= 6; ++d) {
        double scale = 1.0;
        for (int k = 0; k < d; ++k) scale *= 10.0;
        double scaled = a * scale;
        if (fabs(scaled - round(scaled)) < 1e-6) {
            return d;
        }
    }
    return 6;
}

double quantizeHmiSpinnerValue(double val, double stepVal, double minVal, double maxVal, int explicitPrecision = -1) pure nothrow @nogc {
    if (!isFinite(val)) return isFinite(minVal) ? minVal : 0.0;
    int dec = inferHmiStepDecimals(stepVal, explicitPrecision);
    if (dec < 6) dec = 6;
    double scale = 1.0;
    for (int k = 0; k < dec; ++k) scale *= 10.0;
    double q = round(val * scale) / scale;
    if (isFinite(minVal) && q < minVal) q = minVal;
    if (isFinite(maxVal) && q > maxVal) q = maxVal;
    if (fabs(q) < 1e-12) q = 0.0;
    return q;
}

string formatHmiNumericValue(double val, double stepVal = 1.0, int explicitPrecision = -1) {
    if (!isFinite(val)) return "--";
    int stepDec = inferHmiStepDecimals(stepVal, explicitPrecision);
    int maxDec = (explicitPrecision >= 0) ? stepDec : (stepDec > 6 ? stepDec : 6);
    double scale = 1.0;
    for (int k = 0; k < maxDec; ++k) scale *= 10.0;
    double q = round(val * scale) / scale;
    if (fabs(q) < 1e-12) q = 0.0;
    if (fabs(q - round(q)) < 1e-7 && explicitPrecision < 0 && stepDec == 0) {
        return format("%.0f", round(q));
    }
    string s = format("%.*f", maxDec, q);
    if (s.indexOf(".") >= 0) {
        int minKeepDec = (explicitPrecision >= 0) ? explicitPrecision : (stepDec > 0 ? stepDec : 0);
        size_t dotPos = cast(size_t)s.indexOf(".");
        size_t endPos = s.length;
        while (endPos > dotPos + 1 + cast(size_t)minKeepDec && s[endPos - 1] == '0') {
            endPos--;
        }
        if (endPos == dotPos + 1) endPos = dotPos;
        s = s[0 .. endPos];
    }
    if (s == "-0") s = "0";
    return s;
}

struct WebAppConfig {
    string app_id = "default_portal";
    string title = "MECH STUDIO // WEB OPERATOR PORTAL";
    int port = 12001;
    bool enabled = true;
    string serve_mode = "CANVAS_WEB_HMI"; // CANVAS_WEB_HMI or CUSTOM_HTML_APP
    string auth_mode = "OPEN";            // OPEN or RBAC
    int poll_ms = 250;
    int active_tab = 0;
    string html_code = "";
    string css_code = "";
    string js_code = "";
    string files_json = "{}";
    string updated_at = "";
    ulong request_count = 0;
    string last_client_ip = "";
    bool dirty = false;
}

__gshared WebAppConfig g_webapp;
__gshared Mutex g_webapp_mutex;
__gshared JSONValue g_hmi_cfg;
__gshared bool g_hmi_dirty = false;
__gshared bool g_hmi_running = false;
__gshared int g_hmi_pid = 0;
__gshared Mutex g_hmi_mutex;

void ensureWebappMutex() nothrow {
    if (g_webapp_mutex is null) {
        try { g_webapp_mutex = new Mutex(); } catch (Throwable) {}
    }
}

string defaultHmiWidgetsJsonStr() {
    return `[
    {"id": "w_temp", "type": "custom_speed_dial", "tab_index": 0, "label": "CHAMBER TEMP", "watch_global": "temp_f", "write_global": "", "unit": "°F", "min_val": 40, "max_val": 120, "warn_val": 85, "x": 20, "y": 55, "w": 220, "h": 195, "color": "#58a6ff", "zones": []},
    {"id": "w_rh", "type": "custom_readout", "tab_index": 0, "label": "REL HUMIDITY", "watch_global": "humidity", "write_global": "", "unit": "%", "min_val": 0, "max_val": 100, "warn_val": 80, "x": 255, "y": 55, "w": 180, "h": 92, "color": "#3fb950", "zones": []},
    {"id": "w_baro", "type": "custom_readout", "tab_index": 0, "label": "BAROMETER", "watch_global": "pressure_inhg", "write_global": "", "unit": "inHg", "min_val": 28, "max_val": 32, "warn_val": 31, "x": 255, "y": 158, "w": 180, "h": 92, "color": "#d2a8ff", "zones": []},
    {"id": "w_sp", "type": "gui_spinner", "tab_index": 0, "label": "TARGET SETPOINT", "watch_global": "target_temp_f", "write_global": "target_temp_f", "unit": "°F", "min_val": 50, "max_val": 100, "warn_val": 90, "step_val": 0.5, "x": 450, "y": 55, "w": 320, "h": 92, "color": "#58a6ff", "zones": []},
    {"id": "w_heat", "type": "gui_toggle_slider", "tab_index": 0, "label": "HEATER CONTACTOR", "watch_global": "heater_active", "write_global": "heater_active", "unit": "", "min_val": 0, "max_val": 1, "warn_val": 1, "x": 450, "y": 158, "w": 155, "h": 92, "color": "#3fb950", "zones": []},
    {"id": "w_cmd", "type": "gui_button", "tab_index": 0, "label": "RUN THERMOSTAT", "watch_global": "heater_mode", "write_global": "heater_mode", "set_value": "AUTO", "target_block": "thermostat_ctrl", "unit": "", "x": 615, "y": 158, "w": 155, "h": 92, "color": "#d29922", "zones": []},
    {"id": "w_fault", "type": "custom_readout", "tab_index": 0, "label": "SYSTEM FAULT MONITOR", "watch_global": "fault_msg", "write_global": "", "unit": "", "x": 20, "y": 265, "w": 750, "h": 75, "color": "#58a6ff", "zones": []},
    {"id": "w_do0", "type": "custom_led", "tab_index": 1, "label": "DO_0 HEATER RELAY", "watch_global": "heater_active", "write_global": "heater_active", "unit": "", "x": 20, "y": 55, "w": 235, "h": 85, "color": "#3fb950", "zones": []},
    {"id": "w_hi_alm", "type": "custom_led", "tab_index": 1, "label": "HIGH TEMP ALARM", "watch_global": "high_temp_alarm", "write_global": "", "unit": "", "x": 270, "y": 55, "w": 235, "h": 85, "color": "#ff7b72", "zones": []},
    {"id": "w_lo_alm", "type": "custom_led", "tab_index": 1, "label": "LOW TEMP ALARM", "watch_global": "low_temp_alarm", "write_global": "", "unit": "", "x": 520, "y": 55, "w": 235, "h": 85, "color": "#d29922", "zones": []},
    {"id": "w_cpu", "type": "gui_progress_bar", "tab_index": 2, "label": "HOST CPU LOAD", "watch_global": "sys_cpu_pct", "write_global": "", "unit": "%", "min_val": 0, "max_val": 100, "warn_val": 80, "x": 20, "y": 55, "w": 360, "h": 92, "color": "#58a6ff", "zones": []},
    {"id": "w_ticks", "type": "custom_readout", "tab_index": 2, "label": "REAL-TIME SCAN TICKS", "watch_global": "loop_ticks", "write_global": "", "unit": "ticks", "min_val": 0, "max_val": 100000, "warn_val": 99999, "x": 400, "y": 55, "w": 360, "h": 92, "color": "#3fb950", "zones": []}
  ]`;
}

string defaultHmiConfigJsonStr() {
    return `{
  "id": 1,
  "title": "MECH STUDIO // OPERATOR HMI",
  "base_w": 1024,
  "base_h": 600,
  "auto_scale": 1,
  "snap_grid": 10,
  "bg_color": "#0d1117",
  "bg_style": "blueprint",
  "grid_opacity": 0.45,
  "orientation": "NORMAL",
  "target_monitor": 0,
  "auto_start": 0,
  "was_running": 0,
  "layout_cleared": 0,
  "task_name": "hmi_ui_task",
  "enabled": 1,
  "custom_code": "// --- USER CUSTOM DRAW HOOK (Executed every frame at 60 FPS) ---\n// Access live globals via lock-free /dev/shm/mech_gvl\n",
  "tabs": ["MAIN OPS", "I/O & RELAYS", "DEVICE DIAG"],
  "widgets": ` ~ defaultHmiWidgetsJsonStr() ~ `
}`;
}

string stripHmiTabPrefix(string raw, size_t idx = 0) {
    string s = raw.strip();
    if (s.length == 0 || s.indexOf("[object Object]") >= 0) {
        return format("SCREEN %d", idx + 1);
    }
    auto colonIdx = s.indexOf(":");
    if (colonIdx > 0 && colonIdx <= 4) {
        bool allDigits = true;
        foreach (char c; s[0 .. colonIdx].strip()) {
            if (c < '0' || c > '9') { allDigits = false; break; }
        }
        if (allDigits) {
            s = s[colonIdx + 1 .. $].strip();
        }
    }
    return s.length > 0 ? s : format("SCREEN %d", idx + 1);
}

void normalizeHmiConfig(ref JSONValue cfg) {
    if (cfg.type != JSONType.object) {
        try { cfg = parseJSON(defaultHmiConfigJsonStr()); } catch (Exception) { cfg = parseJSON("{}"); }
        return;
    }
    if ("title" !in cfg || cfg["title"].type != JSONType.string || cfg["title"].str.strip().length == 0) {
        cfg["title"] = JSONValue("MECH STUDIO // OPERATOR HMI");
    }
    if ("base_w" !in cfg) {
        int bw = ("width" in cfg && cfg["width"].type == JSONType.integer) ? cast(int)cfg["width"].integer : 1024;
        cfg["base_w"] = JSONValue(bw);
    }
    if ("base_h" !in cfg) {
        int bh = ("height" in cfg && cfg["height"].type == JSONType.integer) ? cast(int)cfg["height"].integer : 600;
        cfg["base_h"] = JSONValue(bh);
    }
    if ("auto_scale" !in cfg) cfg["auto_scale"] = JSONValue(1);
    if ("snap_grid" !in cfg) cfg["snap_grid"] = JSONValue(10);
    if ("bg_color" !in cfg) cfg["bg_color"] = JSONValue("#0d1117");
    if ("bg_style" !in cfg) cfg["bg_style"] = JSONValue("blueprint");
    if ("bg_image" !in cfg || cfg["bg_image"].type != JSONType.string) cfg["bg_image"] = JSONValue("");
    if ("bg_opacity" !in cfg) cfg["bg_opacity"] = JSONValue(100);
    if ("grid_opacity" !in cfg) cfg["grid_opacity"] = JSONValue(0.45);
    bool hasOri = ("orientation" in cfg && (cfg["orientation"].type == JSONType.string || cfg["orientation"].type == JSONType.integer));
    bool hasRot = ("rotation" in cfg && (cfg["rotation"].type == JSONType.integer || cfg["rotation"].type == JSONType.string));
    string oriStr = "";
    int rotDeg = 0;
    if (hasOri) {
        oriStr = (cfg["orientation"].type == JSONType.string ? cfg["orientation"].str : cfg["orientation"].toString()).strip().toUpper();
    }
    if (hasRot) {
        try {
            rotDeg = cfg["rotation"].type == JSONType.integer ? cast(int)cfg["rotation"].integer : to!int(cfg["rotation"].str.strip());
        } catch (Exception) { rotDeg = 0; }
    }
    if (hasOri && oriStr.length > 0) {
        if (oriStr == "INVERTED" || oriStr == "90" || oriStr == "UPSIDE_DOWN") {
            oriStr = "INVERTED"; rotDeg = 90;
        } else if (oriStr == "LEFT" || oriStr == "180" || oriStr == "PORTRAIT") {
            oriStr = "LEFT"; rotDeg = 180;
        } else if (oriStr == "RIGHT" || oriStr == "270" || oriStr == "PORTRAIT_INVERTED") {
            oriStr = "RIGHT"; rotDeg = 270;
        } else {
            oriStr = "NORMAL"; rotDeg = 0;
        }
    } else if (hasRot) {
        rotDeg = ((rotDeg % 360) + 360) % 360;
        if (rotDeg == 90) oriStr = "INVERTED";
        else if (rotDeg == 180) oriStr = "LEFT";
        else if (rotDeg == 270) oriStr = "RIGHT";
        else { oriStr = "NORMAL"; rotDeg = 0; }
    } else {
        oriStr = "NORMAL";
        rotDeg = 0;
    }
    cfg["orientation"] = JSONValue(oriStr);
    cfg["rotation"] = JSONValue(rotDeg);
    {
        int bw = ("base_w" in cfg && cfg["base_w"].type == JSONType.integer) ? cast(int)cfg["base_w"].integer : 800;
        int bh = ("base_h" in cfg && cfg["base_h"].type == JSONType.integer) ? cast(int)cfg["base_h"].integer : 480;
        bool isVert = (oriStr == "LEFT" || oriStr == "RIGHT");
        if (isVert && bw > bh) {
            cfg["base_w"] = JSONValue(bh);
            cfg["base_h"] = JSONValue(bw);
        } else if (!isVert && bw < bh) {
            cfg["base_w"] = JSONValue(bh);
            cfg["base_h"] = JSONValue(bw);
        }
    }
    if ("target_monitor" !in cfg) cfg["target_monitor"] = JSONValue(0);
    if ("auto_start" !in cfg) cfg["auto_start"] = JSONValue(0);
    if ("task_name" !in cfg) cfg["task_name"] = JSONValue("hmi_ui_task");
    if ("enabled" !in cfg) cfg["enabled"] = JSONValue(1);
    if ("custom_code" !in cfg) cfg["custom_code"] = JSONValue("// --- USER CUSTOM DRAW HOOK ---\n");

    JSONValue[] normTabs;
    JSONValue[] hoistedWidgets;

    if ("tabs" in cfg && cfg["tabs"].type == JSONType.array) {
        foreach (idx, el; cfg["tabs"].array) {
            if (el.type == JSONType.string) {
                normTabs ~= JSONValue(stripHmiTabPrefix(el.str, idx));
            } else if (el.type == JSONType.object) {
                string ttitle = format("SCREEN %d", idx + 1);
                if ("title" in el && el["title"].type == JSONType.string) ttitle = el["title"].str;
                else if ("name" in el && el["name"].type == JSONType.string) ttitle = el["name"].str;
                else if ("label" in el && el["label"].type == JSONType.string) ttitle = el["label"].str;
                normTabs ~= JSONValue(stripHmiTabPrefix(ttitle, idx));
                if ("widgets" in el && el["widgets"].type == JSONType.array) {
                    foreach (w; el["widgets"].array) {
                        if (w.type == JSONType.object) {
                            JSONValue wc = parseJSON(w.toString());
                            wc["tab_index"] = JSONValue(cast(long)idx);
                            hoistedWidgets ~= wc;
                        }
                    }
                }
            }
        }
    }
    if (normTabs.length == 0) {
        normTabs = [JSONValue("MAIN OPS"), JSONValue("I/O & RELAYS"), JSONValue("DEVICE DIAG")];
    }
    cfg["tabs"] = JSONValue(normTabs);

    JSONValue[] rawWidgets;
    if ("widgets" in cfg && cfg["widgets"].type == JSONType.array && cfg["widgets"].array.length > 0) {
        rawWidgets = cfg["widgets"].array;
    } else if (hoistedWidgets.length > 0) {
        rawWidgets = hoistedWidgets;
    } else {
        bool cleared = false;
        if ("layout_cleared" in cfg) {
            if (cfg["layout_cleared"].type == JSONType.true_) cleared = true;
            else if (cfg["layout_cleared"].type == JSONType.integer && cfg["layout_cleared"].integer != 0) cleared = true;
        }
        if (!cleared) {
            try { rawWidgets = parseJSON(defaultHmiWidgetsJsonStr()).array; } catch (Exception) {}
        }
    }

    JSONValue[] normWidgets;
    foreach (idx, w; rawWidgets) {
        if (w.type != JSONType.object) continue;
        JSONValue nw = parseJSON(w.toString());
        if ("id" !in nw || nw["id"].type != JSONType.string || nw["id"].str.length == 0) {
            nw["id"] = JSONValue(format("w_%d", idx + 1));
        }
        string rawType = ("type" in nw && nw["type"].type == JSONType.string) ? nw["type"].str.strip() : "custom_readout";
        string upType = rawType.toUpper();
        string wtype = rawType;
        if (upType == "CIRCULAR_GAUGE" || upType == "GAUGE_RADIAL") wtype = "custom_speed_dial";
        else if (upType == "ALARM_BANNER") wtype = "custom_alarm_banner";
        else if (upType == "STATUS_BANNER") wtype = "gui_status_readout";
        else if (upType == "DIGITAL_READOUT" || upType == "VALUE_CARD") wtype = "custom_readout";
        else if (upType == "SETPOINT_NUDGE") wtype = "gui_spinner";
        else if (upType == "SLIDER_SP") wtype = "gui_slider_bar";
        else if (upType == "TOGGLE_SWITCH") wtype = "gui_toggle_slider";
        else if (upType == "BUTTON_CMD") wtype = "gui_button";
        else if (upType == "ALARM_PILL" || upType == "LED_STATUS") wtype = "custom_led";
        else if (upType == "PROGRESS_BAR") wtype = "gui_progress_bar";
        nw["type"] = JSONValue(wtype);

        if ("tab_index" !in nw) nw["tab_index"] = JSONValue(0);
        if ("label" !in nw || nw["label"].type != JSONType.string || nw["label"].str.indexOf("[object Object]") >= 0) {
            string lbl = ("title" in nw && nw["title"].type == JSONType.string) ? nw["title"].str : nw["id"].str;
            nw["label"] = JSONValue(lbl);
        }
        nw["title"] = nw["label"];

        string wg = "";
        if ("watch_global" in w && w["watch_global"].type == JSONType.string) {
            wg = w["watch_global"].str.strip();
        } else if ("bind_global" in nw && nw["bind_global"].type == JSONType.string && nw["bind_global"].str.length > 0) {
            wg = nw["bind_global"].str.strip();
        } else if ("bound_global" in nw && nw["bound_global"].type == JSONType.string && nw["bound_global"].str.length > 0) {
            wg = nw["bound_global"].str.strip();
        } else if ("global" in nw && nw["global"].type == JSONType.string && nw["global"].str.length > 0) {
            wg = nw["global"].str.strip();
        }
        nw["watch_global"] = JSONValue(wg);
        nw["bound_global"] = JSONValue(wg);
        nw["bind_global"] = JSONValue(wg);
        nw["global"] = JSONValue(wg);

        string wrg = "";
        if ("write_global" in w && w["write_global"].type == JSONType.string) {
            wrg = w["write_global"].str.strip();
        } else if ("target_global" in nw && nw["target_global"].type == JSONType.string && nw["target_global"].str.length > 0) {
            wrg = nw["target_global"].str.strip();
        } else if ("watch_global" !in w && isInteractiveHmiWidgetType(wtype)) {
            wrg = wg;
        }
        nw["write_global"] = JSONValue(wrg);
        nw["target_global"] = JSONValue(wrg);
        if ("unit" !in nw || nw["unit"].type != JSONType.string) nw["unit"] = JSONValue("");
        if ("min_val" !in nw) nw["min_val"] = JSONValue(0);
        if ("max_val" !in nw) nw["max_val"] = JSONValue(100);
        if ("warn_val" !in nw) nw["warn_val"] = JSONValue(80);
        if ("x" !in nw) nw["x"] = JSONValue(20);
        if ("y" !in nw) nw["y"] = JSONValue(55);
        if ("w" !in nw) nw["w"] = JSONValue(200);
        if ("h" !in nw) nw["h"] = JSONValue(95);
        if ("color" !in nw || nw["color"].type != JSONType.string || !nw["color"].str.startsWith("#")) {
            string c = ("color" in nw && nw["color"].type == JSONType.string) ? nw["color"].str.toUpper() : "";
            string hex = "#58a6ff";
            if (c == "GREEN") hex = "#3fb950";
            else if (c == "AMBER") hex = "#d29922";
            else if (c == "CORAL" || c == "RED") hex = "#ff7b72";
            else if (c == "PURPLE") hex = "#d2a8ff";
            nw["color"] = JSONValue(hex);
        }
        if ("zones" !in nw || nw["zones"].type != JSONType.array) nw["zones"] = parseJSON("[]");

        string onBlk = ("on_target_block" in nw && nw["on_target_block"].type == JSONType.string) ? nw["on_target_block"].str.strip() : "";
        if (onBlk.length == 0 && "on_block" in nw && nw["on_block"].type == JSONType.string) onBlk = nw["on_block"].str.strip();
        nw["on_target_block"] = JSONValue(onBlk);
        nw["on_block"] = JSONValue(onBlk);

        string offBlk = ("off_target_block" in nw && nw["off_target_block"].type == JSONType.string) ? nw["off_target_block"].str.strip() : "";
        if (offBlk.length == 0 && "off_block" in nw && nw["off_block"].type == JSONType.string) offBlk = nw["off_block"].str.strip();
        nw["off_target_block"] = JSONValue(offBlk);
        nw["off_block"] = JSONValue(offBlk);

        string onVal = ("on_value" in nw && nw["on_value"].type == JSONType.string) ? nw["on_value"].str : "";
        if (onVal.length == 0 && "on_val" in nw && nw["on_val"].type == JSONType.string) onVal = nw["on_val"].str;
        if (onVal.length == 0) onVal = "1";
        nw["on_value"] = JSONValue(onVal);
        nw["on_val"] = JSONValue(onVal);

        string offVal = ("off_value" in nw && nw["off_value"].type == JSONType.string) ? nw["off_value"].str : "";
        if (offVal.length == 0 && "off_val" in nw && nw["off_val"].type == JSONType.string) offVal = nw["off_val"].str;
        if (offVal.length == 0) offVal = "0";
        nw["off_value"] = JSONValue(offVal);
        nw["off_val"] = JSONValue(offVal);

        if ("on_label" !in nw || nw["on_label"].type != JSONType.string || nw["on_label"].str.strip().length == 0) nw["on_label"] = JSONValue("ON");
        if ("off_label" !in nw || nw["off_label"].type != JSONType.string || nw["off_label"].str.strip().length == 0) nw["off_label"] = JSONValue("OFF");
        string defOnCol = (wtype == "gui_latch_btn") ? "#10b981" : "#3fb950";
        string defOffCol = (wtype == "gui_latch_btn") ? "#1e293b" : "#48566a";
        if ("on_color" !in nw || nw["on_color"].type != JSONType.string || !nw["on_color"].str.startsWith("#")) nw["on_color"] = JSONValue(defOnCol);
        if ("off_color" !in nw || nw["off_color"].type != JSONType.string || !nw["off_color"].str.startsWith("#")) nw["off_color"] = JSONValue(defOffCol);

        normWidgets ~= nw;
    }
    cfg["widgets"] = JSONValue(normWidgets);
}

string defaultCustomHtmlTemplate() {
    return `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Mech Studio Custom Web HMI</title>
  <link rel="stylesheet" href="/app/style.css">
</head>
<body>
  <div class="portal-shell">
    <header class="portal-header">
      <div>
        <h1>MECH STUDIO // LIVE OPERATOR WEB APP</h1>
        <p class="subtitle">Real-time Lock-Free Shared Memory GVL Bridge (<code>window.mech.g.*</code>)</p>
      </div>
      <span id="conn-pill" class="pill online">LIVE BRIDGE</span>
    </header>
    <main class="grid">
      <div class="card">
        <div class="label">PROCESS TEMPERATURE</div>
        <div class="value"><span data-gvl="temp_f" data-fixed="1">--</span> °F</div>
      </div>
      <div class="card">
        <div class="label">TARGET SETPOINT</div>
        <div class="value"><span data-gvl="target_temp_f" data-fixed="1">--</span> °F</div>
        <div class="btn-row">
          <button onclick="mech.set('target_temp_f', Number(mech.g.target_temp_f || 70) - 1)">- 1.0°F</button>
          <button onclick="mech.set('target_temp_f', Number(mech.g.target_temp_f || 70) + 1)">+ 1.0°F</button>
        </div>
      </div>
      <div class="card">
        <div class="label">HEATER CONTACTOR</div>
        <div class="value" data-gvl="heater_active">false</div>
        <div class="btn-row">
          <button onclick="mech.toggle('heater_active')">Toggle Heater</button>
          <button onclick="mech.call('thermostat_ctrl')">Run thermostat_ctrl()</button>
        </div>
      </div>
    </main>
  </div>
  <script src="/_mech/bridge.js"></script>
  <script src="/app/app.js"></script>
</body>
</html>`;
}

string defaultCustomCssTemplate() {
    return `body {
  margin: 0;
  background: #06090e;
  color: #e6edf3;
  font-family: "JetBrains Mono", Consolas, monospace;
}
.portal-shell {
  max-width: 1080px;
  margin: 0 auto;
  padding: 24px;
}
.portal-header {
  display: flex;
  justify-content: space-between;
  align-items: center;
  border-bottom: 1px solid #263244;
  padding-bottom: 16px;
  margin-bottom: 24px;
}
h1 { margin: 0; font-size: 18px; color: #58a6ff; }
.subtitle { margin: 4px 0 0; font-size: 12px; color: #7d8998; }
.pill { padding: 4px 10px; border-radius: 999px; font-size: 11px; font-weight: bold; background: rgba(63,185,80,0.15); color: #3fb950; border: 1px solid rgba(63,185,80,0.4); }
.grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(280px, 1fr)); gap: 16px; }
.card { background: #0b1017; border: 1px solid #263244; border-radius: 14px; padding: 20px; }
.label { font-size: 11px; color: #7d8998; text-transform: uppercase; letter-spacing: 0.08em; }
.value { font-size: 32px; font-weight: 800; color: #79c0ff; margin: 12px 0; }
.btn-row { display: flex; gap: 8px; }
button { background: #111823; color: #e6edf3; border: 1px solid #263244; border-radius: 8px; padding: 8px 12px; font-family: inherit; font-weight: bold; cursor: pointer; }
button:hover { border-color: #58a6ff; color: #58a6ff; }
`;
}

string defaultCustomJsTemplate() {
    return `// Live GVL subscription via window.mech
mech.onUpdate((g, state) => {
  const pill = document.getElementById('conn-pill');
  if (pill) {
    pill.textContent = 'LIVE • TICKS #' + (g.loop_ticks ?? 0);
  }
});
`;
}

void initWebAppAndHmi() {
    if (g_hmi_mutex is null) {
        g_hmi_mutex = new Mutex();
    }
    ensureWebappMutex();
    try {
        g_hmi_cfg = parseJSON(defaultHmiConfigJsonStr());
    } catch (Exception) {
        g_hmi_cfg = parseJSON("{}");
    }
    synchronized (g_webapp_mutex) {
        g_webapp.html_code = defaultCustomHtmlTemplate();
        g_webapp.css_code = defaultCustomCssTemplate();
        g_webapp.js_code = defaultCustomJsTemplate();
    }
}

string generateMechBridgeJs() {
    ensureWebappMutex();
    int pollMs = 250;
    synchronized (g_webapp_mutex) {
        pollMs = g_webapp.poll_ms >= 50 ? g_webapp.poll_ms : 250;
    }
    return format(`(function() {
  const _cache = {};
  const _listeners = [];
  let _rawState = {};

  function applyDomBindings() {
    document.querySelectorAll('[data-gvl]').forEach(el => {
      const key = el.getAttribute('data-gvl');
      if (!key) return;
      let val = resolveKeyInMap(_cache, key);
      if (val === undefined) return;
      const fixed = el.getAttribute('data-fixed');
      if (fixed !== null && fixed !== '' && !isNaN(Number(val))) {
        val = Number(val).toFixed(Number(fixed));
      }
      if (el.tagName === 'INPUT' || el.tagName === 'SELECT' || el.tagName === 'TEXTAREA') {
        if (document.activeElement !== el) el.value = val;
      } else {
        el.textContent = val;
      }
    });
  }

  async function pollState() {
    try {
      const r = await fetch('/_mech/state', {
        cache: 'no-store',
        headers: { 'X-Mech-Hmi-Poll': '1' }
      });
      if (!r.ok) return;
      const data = await r.json();
      _rawState = data;
      if (data && data.globals_map) {
        Object.assign(_cache, data.globals_map);
      }
      applyDomBindings();
      try {
        window.dispatchEvent(new CustomEvent('mech:state', {
          detail: {
            g: window.mech.g,
            io: _rawState.hal_io || {},
            sys: _rawState.telemetry || {},
            raw: _rawState
          }
        }));
      } catch (e) {}
      _listeners.forEach(fn => {
        try { fn(window.mech.g, _rawState); } catch (e) {}
      });
    } catch (e) {}
  }

  const _famProxies = {};
  function getFamilyProxy(famProp) {
    const fLow = String(famProp).toLowerCase();
    if (!_famProxies[fLow]) {
      _famProxies[fLow] = new Proxy({}, {
        get(_t, tagProp) {
          if (typeof tagProp !== 'string') return undefined;
          return resolveKeyInMap(_cache, fLow + '.' + tagProp);
        },
        set(_t, tagProp, value) {
          if (typeof tagProp !== 'string') return false;
          window.mech.set(fLow + '.' + tagProp, value);
          return true;
        }
      });
    }
    return _famProxies[fLow];
  }

  const gProxy = new Proxy(_cache, {
    get(target, prop) {
      if (typeof prop !== 'string') return undefined;
      const direct = resolveKeyInMap(target, prop);
      if (direct !== undefined) return direct;
      const prefixUp = prop.toUpperCase() + '.';
      for (const k of Object.keys(target)) {
        if (k.toUpperCase().startsWith(prefixUp)) return getFamilyProxy(prop);
      }
      return undefined;
    },
    set(_target, prop, value) {
      if (typeof prop === 'string') {
        window.mech.set(prop, value);
        return true;
      }
      return false;
    }
  });

  function resolveKeyInMap(obj, rawName) {
    if (!obj || !rawName) return undefined;
    let s = String(rawName).trim();
    if (s in obj) return obj[s];
    const pIdx = s.indexOf('(');
    if (pIdx > 0 && !s.toLowerCase().startsWith('peer:')) {
      s = s.slice(0, pIdx).trim();
      if (s in obj) return obj[s];
    }
    const clean = (s.startsWith('g.') || s.startsWith('G.')) ? s.slice(2).trim() : s;
    if (clean in obj) return obj[clean];
    const low = clean.toLowerCase();
    for (const k of Object.keys(obj)) {
      if (k.toLowerCase() === low) return obj[k];
    }
    const dot = clean.indexOf('.');
    if (dot > 0 && !clean.toLowerCase().startsWith('peer:')) {
      const fam = clean.slice(0, dot).trim().toUpperCase();
      if (fam === 'GENERAL') {
        const bare = clean.slice(dot + 1).trim();
        if (bare in obj) return obj[bare];
        const bareLow = bare.toLowerCase();
        for (const k of Object.keys(obj)) {
          if (k.toLowerCase() === bareLow) return obj[k];
        }
      }
    }
    return undefined;
  }

  function syncOptimisticCache(name, value) {
    if (!name) return;
    const raw = String(name).trim();
    _cache[raw] = value;
    const clean = (raw.startsWith('g.') || raw.startsWith('G.')) ? raw.slice(2).trim() : raw;
    const low = clean.toLowerCase();
    for (const k of Object.keys(_cache)) {
      if (k.toLowerCase() === low) _cache[k] = value;
    }
    const dot = clean.indexOf('.');
    if (dot > 0 && clean.slice(0, dot).trim().toUpperCase() === 'GENERAL') {
      const bare = clean.slice(dot + 1).trim();
      if (bare in _cache) _cache[bare] = value;
    }
  }

  window.mech = {
    g: gProxy,
    get(name, fallback = null) {
      const v = resolveKeyInMap(_cache, name);
      return (v !== undefined) ? v : fallback;
    },
    meta(name) {
      if (!_rawState || !_rawState.globals_telemetry) return null;
      return resolveKeyInMap(_rawState.globals_telemetry, name) || null;
    },
    async claimSession(takeover = true) {
      const r = await fetch('/api/hmi/session/claim', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' },
        body: JSON.stringify({ takeover: Boolean(takeover) })
      });
      let data = {};
      try { data = await r.json(); } catch (_) {}
      return { ok: r.ok && data.ok !== false, status: r.status, data };
    },
    async set(name, value) {
      const prevVal = resolveKeyInMap(_cache, name);
      syncOptimisticCache(name, value);
      applyDomBindings();
      let r = await fetch('/api/gvl/set', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' },
        body: JSON.stringify({ name, value })
      });
      let data = {};
      try { data = await r.json(); } catch (_) {}
      if (r.status === 401 && data && data.code === 'OPERATOR_SESSION_EXPIRED') {
        const cl = await this.claimSession(false);
        if (cl.ok) {
          r = await fetch('/api/gvl/set', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' },
            body: JSON.stringify({ name, value })
          });
          try { data = await r.json(); } catch (_) { data = {}; }
        }
      }
      if (!r.ok || (data && data.ok === false)) {
        if (prevVal !== undefined) {
          syncOptimisticCache(name, prevVal);
          applyDomBindings();
        }
        try {
          window.dispatchEvent(new CustomEvent('mech:action_error', {
            detail: {
              status: r.status,
              code: (data && data.code) || '',
              error: (data && data.error) || ('Action denied (HTTP ' + r.status + ')')
            }
          }));
        } catch (_) {}
      }
      return data;
    },
    async setGlobal(name, value) {
      return this.set(name, value);
    },
    async toggle(name) {
      const curVal = resolveKeyInMap(_cache, name);
      const cur = Boolean(curVal === true || curVal === 1 || String(curVal).toLowerCase() === 'true' || String(curVal) === '1');
      return this.set(name, !cur);
    },
    async call(blockName, kwargs = {}) {
      const r = await fetch('/api/block/run', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' },
        body: JSON.stringify({ name: blockName, kwargs })
      });
      return r.json();
    },
    async callBlock(blockName, args = [], kwargs = {}) {
      const extraKw = (args && typeof args === 'object' && !Array.isArray(args)) ? args : kwargs;
      return this.call(blockName, extraKw || {});
    },
    async hmiAction(id, action = 'SET_GLOBAL', value = 1) {
      const r = await fetch('/api/hmi/action', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' },
        body: JSON.stringify({ id, action, value })
      });
      return r.json();
    },
    async dio(point, state) {
      const r = await fetch('/api/hal/io/toggle', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' },
        body: JSON.stringify({ point, state })
      });
      return r.json();
    },
    onUpdate(fn) {
      if (typeof fn === 'function') _listeners.push(fn);
    },
    refresh: pollState
  };

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', pollState);
  } else {
    pollState();
  }
  if (typeof document !== 'undefined' && typeof document.addEventListener === 'function') {
    document.addEventListener('visibilitychange', () => {
      if (!document.hidden) pollState();
    });
  }
  setInterval(() => {
    if (typeof document !== 'undefined' && document.hidden) return;
    pollState();
  }, %d);
})();
`, pollMs);
}

private string escHtmlServer(string s) pure {
    return s.replace("&", "&amp;")
            .replace("<", "&lt;")
            .replace(">", "&gt;")
            .replace("\"", "&quot;")
            .replace("'", "&#39;");
}

private string escInlineScriptJson(string s) pure {
    return s.replace("</", "<\\/").replace("<!--", "<\\!--");
}

private int resolveRequestedScreenIdx(ref JSONValue cfg, string reqScreen) nothrow {
    try {
        string s = reqScreen.strip();
        if (s.length == 0) {
            if ("active_tab_idx" in cfg && cfg["active_tab_idx"].type == JSONType.integer) {
                return cast(int)cfg["active_tab_idx"].integer;
            }
            return 0;
        }
        int numTabs = ("tabs" in cfg && cfg["tabs"].type == JSONType.array)
            ? cast(int)cfg["tabs"].array.length
            : 1;
        if (numTabs < 1) numTabs = 1;
        try {
            int idx = to!int(s);
            if (idx >= 0 && idx < numTabs) return idx;
        } catch (Exception) {}

        string sLow = s.toLower();
        if ("tabs" in cfg && cfg["tabs"].type == JSONType.array) {
            foreach (ti, tv; cfg["tabs"].array) {
                if (tv.type != JSONType.string) continue;
                string rawT = tv.str.strip();
                string rawLow = rawT.toLower();
                auto col = rawLow.indexOf(":");
                string cleanLow = (col >= 0 && col + 1 < cast(ptrdiff_t)rawLow.length)
                    ? rawLow[cast(size_t)(col + 1) .. $].strip()
                    : rawLow;
                if (rawLow == sLow || cleanLow == sLow || format("screen %d", ti + 1) == sLow || format("screen_%d", ti) == sLow) {
                    return cast(int)ti;
                }
            }
        }
    } catch (Throwable) {}
    return 0;
}

string renderCanvasWebHmiHtml(string requestedScreen = "") {
    string hmiJsonStr;
    int initialScreenIdx = 0;
    synchronized (g_hmi_mutex) {
        normalizeHmiConfig(g_hmi_cfg);
        initialScreenIdx = resolveRequestedScreenIdx(g_hmi_cfg, requestedScreen);
        hmiJsonStr = escInlineScriptJson(g_hmi_cfg.toString());
    }
    ensureWebappMutex();
    string title;
    synchronized (g_webapp_mutex) {
        title = g_webapp.title.length ? g_webapp.title : "MECH STUDIO // WEB OPERATOR HMI";
    }
    string safeTitle = escHtmlServer(title);
    return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>` ~ safeTitle ~ `</title>
<style>
  * { box-sizing: border-box; user-select: none; }
  html, body { margin: 0; padding: 0; width: 100vw; height: 100vh; max-height: 100vh; background: #06090e; color: #e6edf3; font-family: "JetBrains Mono", Consolas, monospace; display: flex; flex-direction: column; overflow: hidden; }
  header { background: #04070b; border-bottom: 1px solid #1b2432; padding: 5px 14px; display: flex; align-items: center; justify-content: space-between; flex-wrap: wrap; gap: 8px; z-index: 10; flex-shrink: 0; }
  .brand { display: flex; align-items: center; gap: 8px; font-weight: 800; font-size: 11px; color: #58a6ff; letter-spacing: 0.06em; }
  .status-bar { display: flex; align-items: center; gap: 10px; font-size: 11px; font-weight: 700; }
  .zoom-pill { display: inline-flex; align-items: center; gap: 3px; background: #0d1117; border: 1px solid #30363d; border-radius: 6px; padding: 2px; }
  .zoom-btn { background: transparent; color: #8b949e; border: 1px solid transparent; border-radius: 4px; padding: 2px 7px; font-family: inherit; font-size: 10.5px; font-weight: 800; cursor: pointer; transition: all 0.12s; }
  .zoom-btn:hover { color: #e6edf3; border-color: #3b4b66; }
  .zoom-btn.active { background: rgba(88,166,255,0.2); color: #58a6ff; border-color: #58a6ff; }
  .toast-pill { padding: 3px 10px; border-radius: 999px; background: rgba(63,185,80,0.16); border: 1px solid rgba(63,185,80,0.45); color: #3fb950; font-size: 10px; display: none; }
  .err-banner { background: linear-gradient(90deg, #3d1116 0%, #240b0e 100%); border-bottom: 2px solid #f85149; color: #ffa198; padding: 6px 14px; font-size: 11px; font-weight: 800; display: none; align-items: center; justify-content: space-between; gap: 10px; z-index: 25; flex-shrink: 0; }
  .err-banner-btn { background: #da3633; color: #ffffff; border: 1px solid #ff7b72; border-radius: 4px; padding: 3px 10px; font-family: inherit; font-size: 10.5px; font-weight: 900; cursor: pointer; letter-spacing: 0.04em; }
  .err-banner-btn:hover { background: #f85149; }
  .stage-wrap { flex: 1; min-height: 0; min-width: 0; display: flex; align-items: flex-start; justify-content: center; padding: 12px; overflow: auto; position: relative; }
  .stage-sizer { position: relative; flex-shrink: 0; display: flex; justify-content: center; align-items: flex-start; }
  .canvas-stage { position: relative; background: #0d1117; border: 2px solid #30363d; border-radius: 6px; box-shadow: 0 20px 50px rgba(0,0,0,0.75); overflow: hidden; transform-origin: top center; flex-shrink: 0; }
  .stage-blueprint { background-image: linear-gradient(to right, rgba(88,166,255,0.22) 1px, transparent 1px), linear-gradient(to bottom, rgba(88,166,255,0.22) 1px, transparent 1px), linear-gradient(to right, rgba(88,166,255,0.09) 1px, transparent 1px), linear-gradient(to bottom, rgba(88,166,255,0.09) 1px, transparent 1px); background-size: 100px 100px, 100px 100px, 20px 20px, 20px 20px; }
  .stage-dots { background-image: radial-gradient(circle, rgba(88,166,255,0.45) 1.2px, transparent 1.2px); background-size: 20px 20px; }
  .stage-tabbar { position: absolute; left: 0; top: 0; right: 0; height: 64px; background: #161b22; border-bottom: 2px solid #30363d; display: flex; align-items: stretch; padding: 6px 8px; gap: 8px; z-index: 20; }
  .stage-tab { flex: 1 1 0; min-width: 0; min-height: 52px; padding: 6px 12px; border-radius: 8px; font-family: inherit; font-size: 17px; font-weight: 800; letter-spacing: 0.04em; cursor: pointer; border: 1.5px solid #30363d; background: #0d1117; color: #8b949e; display: flex; align-items: center; justify-content: center; text-align: center; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; transition: all 0.12s; }
  .stage-tab:hover { border-color: #58a6ff; color: #e6edf3; }
  .stage-tab.active { background: #242c38; border: 2px solid #58a6ff; color: #ffffff; box-shadow: 0 0 16px rgba(88,166,255,0.38); }
  .w-card { position: absolute; background: rgba(13, 17, 23, 0.94); border: 1px solid #30363d; border-radius: 8px; padding: 8px; display: flex; flex-direction: column; justify-content: space-between; overflow: hidden; box-shadow: 0 6px 18px rgba(0,0,0,0.45); transition: border-color 0.12s; }
  .w-card.interactive { cursor: pointer; }
  .w-card.interactive:hover { border-color: #58a6ff; }
  .w-head { display: flex; align-items: center; justify-content: space-between; gap: 6px; }
  .w-title { font-size: 11px; color: #e6edf3; font-weight: 800; text-transform: uppercase; letter-spacing: 0.04em; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .w-sub { font-size: 9.5px; color: #79c0ff; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .w-val { font-size: 22px; font-weight: 900; color: #79c0ff; }
  .w-btn { background: linear-gradient(180deg, #2c3645 0%, #161c24 100%); color: #79c0ff; border: 1px solid #48566a; border-radius: 5px; padding: 4px 10px; font-family: inherit; font-weight: 800; font-size: 15px; cursor: pointer; box-shadow: inset 0 1px 1px rgba(255,255,255,0.14), 0 2px 4px rgba(0,0,0,0.6); }
  .w-btn:hover { border-color: #58a6ff; color: #ffffff; }
  .w-btn:active { background: rgba(88,166,255,0.25); }
</style>
</head>
<body>
  <header>
    <div class="brand">
      <span>⚡</span>
      <span id="hmi-title">` ~ safeTitle ~ `</span>
    </div>
    <div class="status-bar">
      <span id="hmi-toast" class="toast-pill"></span>
      <div class="zoom-pill" title="Viewport Zoom & Auto-Fit">
        <button id="zoom-btn-fit" class="zoom-btn active" onclick="setZoomMode('fit')">Fit</button>
        <button id="zoom-btn-100" class="zoom-btn" onclick="setZoomMode('100')">100%</button>
        <button class="zoom-btn" onclick="stepZoom(-0.1)">−</button>
        <button class="zoom-btn" onclick="stepZoom(0.1)">+</button>
        <span id="zoom-pct-label" style="font-size:10px;color:#38bdf8;padding:0 5px;min-width:38px;text-align:center;">100%</span>
      </div>
      <span style="color:#3fb950;" id="hmi-live-status">● IO: LIVE</span>
    </div>
  </header>
  <div id="hmi-error-banner" class="err-banner">
    <span id="hmi-error-msg"></span>
    <div style="display:flex;align-items:center;gap:6px;flex-shrink:0;">
      <button id="hmi-takeover-btn" class="err-banner-btn" style="display:none;" onclick="claimHmiOperatorControl()">TAKE CONTROL</button>
      <button class="zoom-btn" style="color:#ffa198;border-color:#ff7b72;" onclick="hideHmiErrorBanner()">✕</button>
    </div>
  </div>
  <div class="stage-wrap" id="hmi-stage-wrap">
    <div class="stage-sizer" id="hmi-stage-sizer">
      <div id="hmi-stage" class="canvas-stage stage-blueprint">
        <div id="hmi-stage-bg" style="position:absolute;inset:0;pointer-events:none;z-index:0;"></div>
        <div id="hmi-stage-tabbar" class="stage-tabbar"></div>
        <div id="hmi-stage-widgets" style="position:absolute;inset:0;z-index:10;"></div>
      </div>
    </div>
  </div>
  <script src="/_mech/bridge.js"></script>
  <script>
    let HMI_CFG = ` ~ hmiJsonStr ~ `;
    const INITIAL_SCREEN_IDX = ` ~ to!string(initialScreenIdx) ~ `;
    function _resolveScreenParam(raw) {
      if (raw === null || raw === undefined || String(raw).trim() === '') return -1;
      const s = String(raw).trim();
      const tabs = Array.isArray(HMI_CFG.tabs) && HMI_CFG.tabs.length ? HMI_CFG.tabs : ['0: MAIN OPS'];
      if (/^\d+$/.test(s)) {
        const n = Number(s);
        if (n >= 0 && n < tabs.length) return n;
      }
      const low = s.toLowerCase();
      for (let i = 0; i < tabs.length; i++) {
        const t = String(tabs[i] || '').trim().toLowerCase();
        const clean = t.replace(/^\d+\s*:\s*/, '').trim();
        if (t === low || clean === low || ('screen ' + (i + 1)) === low || ('screen_' + i) === low) return i;
      }
      return -1;
    }
    const _urlParams = new URLSearchParams(window.location.search);
    const _hashMatch = String(window.location.hash || '').match(/(?:screen|tab)=([^&]+)/i);
    const _clientScreenRaw = _urlParams.has('screen') ? _urlParams.get('screen')
                           : (_urlParams.has('tab') ? _urlParams.get('tab')
                           : (_hashMatch ? decodeURIComponent(_hashMatch[1]) : ''));
    const _parsedClientIdx = _resolveScreenParam(_clientScreenRaw);
    let activeTabIdx = _parsedClientIdx >= 0 ? _parsedClientIdx : INITIAL_SCREEN_IDX;
    const _localState = {};
    const _sparkHistory = {};
    const _armedUntil = {};
    const _pulsedUntil = {};
    const _pulseTimers = {};
    let _editingSpinnerWid = '';
    const _spinnerDraft = {};
    let _openDropdownId = '';
    let _toastTimer = null;
    let _tabsSig = '';
    let _bgSig = '';
    let _activeMomentaryHold = null;
    let _activePointerDownWid = '';
    let _activePointerDownTs = 0;

    async function _releaseGlobalMomentary() {
      _activePointerDownWid = '';
      if (!_activeMomentaryHold) return;
      const hold = _activeMomentaryHold;
      _activeMomentaryHold = null;
      _localState[hold.wid] = 0;
      try {
        await mech.set(hold.writeBind, hold.relVal);
      } catch (_) {}
      renderStage(true);
    }
    window.addEventListener('pointerup', _releaseGlobalMomentary);
    window.addEventListener('pointercancel', _releaseGlobalMomentary);
    window.addEventListener('blur', _releaseGlobalMomentary);

    function formatTagRef(t) {
      if (!t) return '';
      let s = String(t).trim();
      if (s.toLowerCase().startsWith('peer:')) return s;
      if (s.startsWith('g.') || s.startsWith('G.')) s = s.slice(2).trim();
      return 'g.' + s;
    }

    function staleBadgeHtml(bind) {
      if (!bind || !mech || typeof mech.meta !== 'function') return '';
      const m = mech.meta(bind);
      if (!m) return '';
      const q = String(m.quality || 'GOOD').toUpperCase();
      if (q === 'FAULT') {
        return '<span style="padding:1px 4px;border-radius:3px;background:#3d1116;border:1px solid #f85149;color:#ff7b72;font-size:8px;font-weight:900;letter-spacing:0.04em;flex-shrink:0;">FAULT</span>';
      }
      if (q !== 'GOOD' || m.stale || m.online === false) {
        return '<span style="padding:1px 4px;border-radius:3px;background:#3b260b;border:1px solid #d29922;color:#f0b72f;font-size:8px;font-weight:900;letter-spacing:0.04em;flex-shrink:0;">STALE</span>';
      }
      return '';
    }

    function parseDropdownOptions(w) {
      if (!w) return ['OFF', 'MANUAL', 'AUTO'];
      if (Array.isArray(w.options) && w.options.length > 0) {
        return w.options.map(o => typeof o === 'object' && o !== null ? String(o.value ?? o.label ?? '') : String(o)).filter(Boolean);
      }
      if (Array.isArray(w.items) && w.items.length > 0) {
        return w.items.map(o => String(o)).filter(Boolean);
      }
      const csv = String(w.options_csv || (typeof w.options === 'string' ? w.options : '') || (typeof w.items === 'string' ? w.items : '') || '').trim();
      if (csv) {
        const parts = csv.split(/[;,|]/).map(s => s.trim()).filter(Boolean);
        if (parts.length > 0) return parts;
      }
      return ['OFF', 'MANUAL', 'AUTO'];
    }

    if (Array.isArray(HMI_CFG.widgets)) {
      HMI_CFG.widgets.forEach(w => {
        if (w && w.id && w.state !== undefined) {
          _localState[w.id] = w.state;
        }
      });
    }

    function showToast(msg, color = '#3fb950') {
      const el = document.getElementById('hmi-toast');
      if (!el) return;
      el.textContent = msg;
      el.style.color = color;
      el.style.borderColor = color;
      el.style.display = 'inline-block';
      if (_toastTimer) clearTimeout(_toastTimer);
      _toastTimer = setTimeout(() => { el.style.display = 'none'; }, 2600);
    }

    let _pendingRetryPayload = null;
    function showHmiErrorBanner(msg, code = '', retryPayload = null) {
      _pendingRetryPayload = retryPayload;
      const bar = document.getElementById('hmi-error-banner');
      const txt = document.getElementById('hmi-error-msg');
      const btn = document.getElementById('hmi-takeover-btn');
      if (!bar || !txt) return;
      txt.textContent = '⚠ ' + String(msg || 'Action denied');
      if (btn) {
        const showTake = (code === 'OPERATOR_SESSION_LOCKED' || code === 'OPERATOR_SESSION_EXPIRED');
        btn.style.display = showTake ? 'inline-block' : 'none';
      }
      bar.style.display = 'flex';
      applyAutoScale();
    }

    function hideHmiErrorBanner() {
      const bar = document.getElementById('hmi-error-banner');
      if (bar && bar.style.display !== 'none') {
        bar.style.display = 'none';
        _pendingRetryPayload = null;
        applyAutoScale();
      }
    }

    async function claimHmiOperatorControl() {
      try {
        const cl = await mech.claimSession(true);
        if (!cl.ok) {
          const em = (cl.data && cl.data.error) || ('Session takeover failed (HTTP ' + cl.status + ')');
          showHmiErrorBanner(em, (cl.data && cl.data.code) || '');
          showToast(em, '#f85149');
          return;
        }
        const retry = _pendingRetryPayload;
        hideHmiErrorBanner();
        showToast('OperatorSession claimed on this terminal', '#3fb950');
        if (retry) {
          await sendHmiAction(Object.assign({}, retry, { takeover: true }));
        }
      } catch (err) {
        showToast('Takeover error: ' + err.message, '#f85149');
      }
    }

    window.addEventListener('mech:action_error', (ev) => {
      const d = (ev && ev.detail) || {};
      showHmiErrorBanner(d.error || 'Action denied', d.code || '', null);
      showToast(d.error || 'Action denied', '#f85149');
    });

    async function sendHmiAction(payload) {
      let r = await fetch('/api/hmi/action', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' },
        body: JSON.stringify(payload)
      });
      let data = {};
      try { data = await r.json(); } catch (_) {}
      if (r.status === 401 && data && data.code === 'OPERATOR_SESSION_EXPIRED') {
        const cl = await mech.claimSession(false);
        if (cl.ok) {
          r = await fetch('/api/hmi/action', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' },
            body: JSON.stringify(payload)
          });
          try { data = await r.json(); } catch (_) { data = {}; }
        }
      }
      if (!r.ok || !data || data.ok === false) {
        const errMsg = (data && data.error) || ('Action denied (HTTP ' + r.status + ')');
        const errCode = (data && data.code) || '';
        showHmiErrorBanner(errMsg, errCode, payload);
        showToast(errMsg, '#f85149');
        return { ok: false, status: r.status, data };
      }
      hideHmiErrorBanner();
      return { ok: true, status: r.status, data };
    }

    function getTabs() {
      const cleanTab = (raw, idx) => {
        const s = String(raw || '').replace(/^\s*\d+\s*:\s*/, '').trim();
        return s || ('SCREEN ' + (idx + 1));
      };
      if (Array.isArray(HMI_CFG.tabs) && HMI_CFG.tabs.length) {
        return HMI_CFG.tabs.map((t, idx) => cleanTab(typeof t === 'string' ? t : (t.title || t.name || ''), idx));
      }
      return ['MAIN OPS', 'I/O & RELAYS', 'DEVICE DIAG'];
    }

    function getTabWidgets(tabIdx) {
      if (Array.isArray(HMI_CFG.widgets)) {
        return HMI_CFG.widgets.filter(w => Number(w.tab_index || 0) === tabIdx);
      }
      if (Array.isArray(HMI_CFG.tabs) && HMI_CFG.tabs[tabIdx] && Array.isArray(HMI_CFG.tabs[tabIdx].widgets)) {
        return HMI_CFG.tabs[tabIdx].widgets;
      }
      return [];
    }

    function resolveColor(c, fallback = '#58a6ff') {
      const m = { CYAN: '#58a6ff', GREEN: '#3fb950', AMBER: '#d29922', CORAL: '#ff7b72', PURPLE: '#d2a8ff', BLUE: '#58a6ff', RED: '#f85149' };
      const mapped = m[String(c || '').toUpperCase()];
      if (mapped) return mapped;
      const raw = String(c || '').trim();
      return /^#[0-9a-fA-F]{3,8}$/.test(raw) ? raw : fallback;
    }

    function getReadGlobal(w) {
      if (!w) return '';
      if (w.watch_global !== undefined) return String(w.watch_global || '').trim();
      return String(w.bind_global || w.bound_global || w.global || '').trim();
    }

    function getWriteGlobal(w) {
      if (!w) return '';
      const wr = String(w.write_global ?? w.target_global ?? '').trim();
      if (wr) return wr;
      return getReadGlobal(w);
    }

    function getActiveZone(w, numV) {
      if (!w || !Array.isArray(w.zones) || w.zones.length === 0 || isNaN(numV)) return null;
      for (let i = 0; i < w.zones.length; i++) {
        const z = w.zones[i];
        if (numV >= Number(z.min ?? 0) && numV <= Number(z.max ?? 100)) return z;
      }
      return null;
    }

    function getEffectiveColor(w, numV) {
      const az = getActiveZone(w, numV);
      if (az && az.color) return resolveColor(az.color);
      const wt = String(w.type || '').toLowerCase();
      if (wt.includes('toggle') || wt === 'gui_check_box' || wt === 'gui_latch_btn') {
        return isWidgetToggleOn(w)
          ? resolveColor(w.on_color || w.color || '#3fb950', '#3fb950')
          : resolveColor(w.off_color || '#48566a', '#48566a');
      }
      if (w.warn_val !== undefined && w.warn_val !== '' && !isNaN(numV) && numV >= Number(w.warn_val)) {
        const minV = Number(w.min_val ?? 0), maxV = Number(w.max_val ?? 100);
        if (Number(w.warn_val) > minV && Number(w.warn_val) < maxV) return '#ff7b72';
      }
      return resolveColor(w.color, '#58a6ff');
    }

    function getScaleTicks(w) {
      const min = Number(w.min_val ?? 0);
      const max = Number(w.max_val ?? 100);
      const span = max - min;
      return [1, 0.75, 0.5, 0.25, 0].map(p => {
        const v = min + span * p;
        return Math.abs(v - Math.round(v)) < 0.05 ? String(Math.round(v)) : v.toFixed(1);
      });
    }

    function getSubLabelText(w, pct, numV) {
      const mode = String(w.sub_label_mode || 'PCT').toUpperCase();
      if (mode === 'HIDE') return '';
      if (mode === 'CUSTOM') return String(w.sub_label_text || '');
      if (mode === 'MIN_MAX') return String(w.min_val ?? 0) + '..' + String(w.max_val ?? 100);
      return Math.round(pct * 100) + '%';
    }

    function parseBoolLike(v, onVal = '1') {
      if (v === undefined || v === null || v === '--' || v === '') return false;
      if (typeof v === 'boolean') return v;
      if (typeof v === 'number') return v > 0;
      const s = String(v).trim().toLowerCase();
      if (onVal !== undefined && String(onVal).trim().toLowerCase() === s) return true;
      return s === '1' || s === 'true' || s === 'on' || s === 'high' || Number(s) > 0;
    }

    function isWidgetToggleOn(w) {
      if (!w) return false;
      const onVal = w.on_value ?? w.on_val ?? '1';
      const bind = getReadGlobal(w);
      if (bind) {
        const gv = mech.get(bind, null);
        if (gv !== null && gv !== undefined) return parseBoolLike(gv, onVal);
      }
      if (w.id && _localState[w.id] !== undefined) {
        return parseBoolLike(_localState[w.id], onVal);
      }
      if (w.state !== undefined) return parseBoolLike(w.state, onVal);
      return false;
    }

    function getToggleSubtitle(w) {
      const bind = getReadGlobal(w) || getWriteGlobal(w);
      const onB = w.on_target_block || w.on_block || w.target_block || '';
      const offB = w.off_target_block || w.off_block || '';
      if (bind && (onB || offB)) return formatTagRef(bind) + ' • ' + (onB || offB) + '()';
      if (bind) return formatTagRef(bind);
      if (onB && offB) return 'ON:' + onB + ' OFF:' + offB;
      if (onB) return 'ON: ' + onB + '()';
      if (offB) return 'OFF: ' + offB + '()';
      return 'LATCH SWITCH';
    }

    async function fireToggleWidget(w) {
      const prevOn = isWidgetToggleOn(w);
      const nextOn = !prevOn;
      const valToWrite = nextOn ? String(w.on_value ?? w.on_val ?? '1') : String(w.off_value ?? w.off_val ?? '0');
      const prevVal = prevOn ? String(w.on_value ?? w.on_val ?? '1') : String(w.off_value ?? w.off_val ?? '0');
      const blkToRun = nextOn ? (w.on_target_block || w.on_block || w.target_block || '') : (w.off_target_block || w.off_block || w.target_block || '');
      const writeBind = getWriteGlobal(w);
      _localState[w.id] = nextOn ? 1 : 0;
      w.state = _localState[w.id];
      renderStage();

      try {
        if (writeBind) {
          syncOptimisticCache(writeBind, valToWrite);
        }
        const actRes = await sendHmiAction({
          id: w.id,
          bind_global: writeBind || '',
          value: valToWrite,
          toggle_state: nextOn ? 'ON' : 'OFF',
          target_block: blkToRun || '',
          skip_block: false
        });
        if (!actRes.ok) {
          _localState[w.id] = prevOn ? 1 : 0;
          w.state = _localState[w.id];
          if (writeBind) syncOptimisticCache(writeBind, prevVal);
          renderStage(true);
          return null;
        }
        if (blkToRun) {
          showToast('⚡ ' + (nextOn ? 'ON' : 'OFF') + ' → ' + blkToRun + '()', nextOn ? '#3fb950' : '#58a6ff');
          return actRes.data;
        } else {
          showToast((w.label || w.id) + ': ' + (nextOn ? 'ON' : 'OFF'), nextOn ? '#3fb950' : '#8b949e');
        }
      } catch (err) {
        _localState[w.id] = prevOn ? 1 : 0;
        w.state = _localState[w.id];
        if (writeBind) syncOptimisticCache(writeBind, prevVal);
        renderStage(true);
        showHmiErrorBanner('Action error: ' + err.message);
        showToast('Action error: ' + err.message, '#f85149');
      }
    }

    function renderTabs() {
      const stageTabBar = document.getElementById('hmi-stage-tabbar');
      if (!stageTabBar) return;
      const tabs = getTabs();
      if (activeTabIdx < 0 || activeTabIdx >= tabs.length) activeTabIdx = 0;
      const nextSig = JSON.stringify(tabs);
      if (nextSig !== _tabsSig || stageTabBar.children.length !== tabs.length) {
        _tabsSig = nextSig;
        stageTabBar.innerHTML = '';
        tabs.forEach((tTitle, idx) => {
          const tb = document.createElement('button');
          tb.type = 'button';
          tb.className = 'stage-tab' + (idx === activeTabIdx ? ' active' : '');
          tb.textContent = tTitle;
          const selectTab = (ev) => {
            if (ev && ev.type === 'pointerdown' && ev.button !== undefined && ev.button !== 0) return;
            if (ev) {
              ev.preventDefault();
              ev.stopPropagation();
            }
            if (activeTabIdx !== idx) {
              if (_activeMomentaryHold) _releaseGlobalMomentary();
              _editingSpinnerWid = '';
              activeTabIdx = idx;
              try { history.replaceState(null, '', window.location.pathname + '?screen=' + idx); } catch (_) {}
              renderTabs();
              renderStage(true);
            }
          };
          tb.onpointerdown = selectTab;
          tb.onclick = selectTab;
          stageTabBar.appendChild(tb);
        });
      } else {
        Array.from(stageTabBar.children).forEach((tb, idx) => {
          tb.className = 'stage-tab' + (idx === activeTabIdx ? ' active' : '');
        });
      }
    }

    let zoomMode = 'fit'; // 'fit' (default) | '100' | 'manual'
    let manualZoom = 1.0;
    let currentScale = 1.0;

    let _queueData = { job_code: '', has_active: false, active_id: 0, target_pos: 0, summary: { total: 0, done: 0 }, items: [] };
    let _queueRev = 0;
    let _queueFetchInFlight = false;
    const _queueBarcodeDraft = {};
    const _queueScrollTop = {};
    const _queueAddOpen = {};
    const _queueAddDraft = {};
    let _wedgeBuf = '';
    let _wedgeLastMs = 0;

    function escHtml(s) {
      return String(s ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;').replace(/'/g, '&#39;');
    }

    async function fetchQueueState() {
      if (_queueFetchInFlight) return;
      _queueFetchInFlight = true;
      try {
        const res = await fetch('/api/queue', { cache: 'no-store' });
        if (res.ok) {
          const data = await res.json();
          if (data && data.ok) {
            _queueData = data;
            _queueRev = Number(data.queue_rev || 0);
            renderStage();
          }
        }
      } catch (e) {}
      _queueFetchInFlight = false;
    }

    async function queueApiPost(path, payload, toastOk = '') {
      try {
        const res = await fetch(path, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' },
          body: JSON.stringify(payload || {})
        });
        const data = await res.json();
        if (data && data.ok) {
          _queueData = data;
          _queueRev = Number(data.queue_rev || 0);
          renderStage();
          if (toastOk) showToast(toastOk, '#3fb950');
          return data;
        }
        if (data && data.error) showToast(data.error, '#f85149');
      } catch (err) {
        showToast('Queue error: ' + err.message, '#f85149');
      }
      return null;
    }

    function hasActiveTabBarcodeWidget() {
      return getTabWidgets(activeTabIdx).some(w => {
        const t = String((w && w.type) || '').toLowerCase();
        return (t === 'job_table' || t === 'custom_job_table' || t === 'table') && w.barcode_scan !== false && w.barcode_scan !== 0 && w.barcode_scan !== '0';
      });
    }

    window.addEventListener('keydown', (ev) => {
      const ae = document.activeElement;
      if (ae && (ae.tagName === 'INPUT' || ae.tagName === 'TEXTAREA' || ae.tagName === 'SELECT')) return;
      if (!hasActiveTabBarcodeWidget()) return;
      const now = Date.now();
      if (now - _wedgeLastMs > 1500) _wedgeBuf = '';
      if (ev.key === 'Escape') {
        _wedgeBuf = '';
        return;
      }
      if (ev.key === 'Enter') {
        const code = _wedgeBuf.trim();
        _wedgeBuf = '';
        if (code.length >= 2) {
          ev.preventDefault();
          queueApiPost('/api/queue/scan', { barcode: code }, '▮▯ Scanned: ' + code);
        }
        return;
      }
      if (ev.key && ev.key.length === 1 && !ev.ctrlKey && !ev.metaKey && !ev.altKey) {
        _wedgeBuf += ev.key;
        _wedgeLastMs = now;
      }
    });

    function isUpsideDown() {
      const ori = String(HMI_CFG.orientation || '').trim().toUpperCase();
      return ori === 'INVERTED' || ori === '90' || ori === 'RIGHT' || ori === '270';
    }

    function setZoomMode(mode) {
      zoomMode = mode;
      if (mode === '100') manualZoom = 1.0;
      applyAutoScale();
    }

    function stepZoom(delta) {
      if (zoomMode === 'fit') {
        manualZoom = currentScale;
      }
      zoomMode = 'manual';
      manualZoom = Math.max(0.25, Math.min(2.5, Math.round((manualZoom + delta) * 20) / 20));
      applyAutoScale();
    }

    function applyAutoScale() {
      const wrap = document.getElementById('hmi-stage-wrap');
      const sizer = document.getElementById('hmi-stage-sizer');
      const stage = document.getElementById('hmi-stage');
      const hdr = document.querySelector('header');
      if (!wrap || !stage) return;
      const bw = Number(HMI_CFG.base_w || HMI_CFG.width || 1024);
      const bh = Number(HMI_CFG.base_h || HMI_CFG.height || 600);
      const flip180 = isUpsideDown();
      stage.style.width = bw + 'px';
      stage.style.height = bh + 'px';

      const headerAndTabsH = hdr ? hdr.offsetHeight : 36;
      const viewportW = Math.max(320, window.innerWidth || wrap.clientWidth || bw);
      const viewportH = Math.max(240, window.innerHeight || (wrap.clientHeight + headerAndTabsH) || bh);
      const fitScale = Math.max(0.25, Math.min(1.5, Math.min((viewportW - 24) / bw, (viewportH - headerAndTabsH - 24) / bh)));

      if (zoomMode === 'fit') {
        currentScale = fitScale;
        wrap.style.overflow = 'hidden';
      } else if (zoomMode === '100') {
        currentScale = 1.0;
        wrap.style.overflow = 'auto';
      } else {
        currentScale = Math.max(0.25, Math.min(2.5, manualZoom));
        wrap.style.overflow = 'auto';
      }

      if (sizer) {
        sizer.style.width = Math.ceil(bw * currentScale) + 'px';
        sizer.style.height = Math.ceil(bh * currentScale) + 'px';
      }
      stage.style.transformOrigin = 'top center';
      stage.style.transform = 'scale(' + currentScale.toFixed(4) + ')' + (flip180 ? ' translateY(100%) rotate(180deg)' : '');

      const btnFit = document.getElementById('zoom-btn-fit');
      const btn100 = document.getElementById('zoom-btn-100');
      const pctLbl = document.getElementById('zoom-pct-label');
      if (btnFit) btnFit.className = 'zoom-btn' + (zoomMode === 'fit' ? ' active' : '');
      if (btn100) btn100.className = 'zoom-btn' + (zoomMode === '100' ? ' active' : '');
      if (pctLbl) pctLbl.textContent = Math.round(currentScale * 100) + '%';
    }

    function renderStage(forceRebuild = false) {
      const stage = document.getElementById('hmi-stage');
      const bgLayer = document.getElementById('hmi-stage-bg');
      const widgetsLayer = document.getElementById('hmi-stage-widgets');
      if (!stage || !widgetsLayer) return;
      let focusBarcodeWid = '';
      let focusSelStart = null, focusSelEnd = null;
      const ae = document.activeElement;
      if (ae && ae.dataset && ae.dataset.queueBarcode) {
        focusBarcodeWid = ae.dataset.queueBarcode;
        _queueBarcodeDraft[focusBarcodeWid] = ae.value;
        try { focusSelStart = ae.selectionStart; focusSelEnd = ae.selectionEnd; } catch (e) {}
      }
      widgetsLayer.querySelectorAll('[data-queue-scroll]').forEach(sc => {
        _queueScrollTop[sc.dataset.queueScroll] = sc.scrollTop;
      });
      const bgStyle = HMI_CFG.bg_style || 'blueprint';
      const bgImage = String(HMI_CFG.bg_image || '').trim();
      const bgOp = Math.max(0, Math.min(1, Number(HMI_CFG.bg_opacity ?? 100) / 100));
      stage.style.backgroundColor = HMI_CFG.bg_color || '#0d1117';
      stage.className = 'canvas-stage ' + (bgStyle === 'dots' ? 'stage-dots' : ((bgStyle === 'solid' || bgStyle === 'image' || bgImage) ? '' : 'stage-blueprint'));
      applyAutoScale();

      if (bgLayer) {
        const nextBgSig = bgStyle + '|' + bgImage + '|' + bgOp.toFixed(3);
        if (nextBgSig !== _bgSig) {
          _bgSig = nextBgSig;
          bgLayer.innerHTML = '';
          if (bgImage && bgStyle !== 'solid') {
            const bgImgEl = document.createElement('img');
            bgImgEl.src = bgImage;
            bgImgEl.style.cssText = 'position:absolute;inset:0;width:100%;height:100%;object-fit:cover;pointer-events:none;z-index:0;opacity:' + bgOp.toFixed(3) + ';';
            bgLayer.appendChild(bgImgEl);
            if (bgStyle === 'blueprint' || bgStyle === 'grid' || bgStyle === 'image_grid') {
              const gridEl = document.createElement('div');
              gridEl.className = 'stage-blueprint';
              gridEl.style.cssText = 'position:absolute;inset:0;pointer-events:none;z-index:1;';
              bgLayer.appendChild(gridEl);
            }
          }
        }
      }

      renderTabs();

      const nowMs = Date.now();
      const preserveWid = (!forceRebuild && _activeMomentaryHold && _activeMomentaryHold.wid)
        ? String(_activeMomentaryHold.wid)
        : ((!forceRebuild && _activePointerDownWid && (nowMs - _activePointerDownTs) < 650) ? String(_activePointerDownWid) : '');
      const activeEditWid = (!forceRebuild && _editingSpinnerWid && widgetsLayer.querySelector('[data-spinner-input="' + String(_editingSpinnerWid).replace(/\\/g, '\\\\').replace(/"/g, '\\"') + '"]'))
        ? String(_editingSpinnerWid)
        : '';

      Array.from(widgetsLayer.children).forEach(ch => {
        const cwid = ch.getAttribute('data-wid');
        if ((!preserveWid || cwid !== preserveWid) && (!activeEditWid || cwid !== activeEditWid)) {
          widgetsLayer.removeChild(ch);
        }
      });

      const widgets = getTabWidgets(activeTabIdx);
      widgets.forEach(w => {
        const widKey = String(w.id || '');
        if (widKey && (widKey === preserveWid || widKey === activeEditWid) && widgetsLayer.querySelector('[data-wid="' + widKey.replace(/\\/g, '\\\\').replace(/"/g, '\\"') + '"]')) {
          return;
        }
        const el = document.createElement('div');
        el.className = 'w-card';
        if (widKey) el.setAttribute('data-wid', widKey);
        el.addEventListener('pointerdown', () => {
          if (widKey) {
            _activePointerDownWid = widKey;
            _activePointerDownTs = Date.now();
          }
        }, true);
        const wx = Number(w.x ?? 20), wy = Math.max(66, Number(w.y ?? 68)), ww = Number(w.w || 200), wh = Number(w.h || 95);
        el.style.left = wx + 'px';
        el.style.top = wy + 'px';
        el.style.width = ww + 'px';
        el.style.height = wh + 'px';
        el.style.zIndex = (w.type === 'gui_group_box' || w.type === 'gui_panel') ? '5' : '15';

        const bind = getReadGlobal(w);
        const writeBind = getWriteGlobal(w);
        const lbl = w.label || w.title || w.id;
        const rawVal = bind
          ? mech.get(bind, (w.id && _localState[w.id] !== undefined) ? _localState[w.id] : 50)
          : ((w.id && _localState[w.id] !== undefined) ? _localState[w.id] : 50);
        const numV = !isNaN(Number(rawVal)) ? Number(rawVal) : Number(w.min_val || 0);
        const minV = Number(w.min_val ?? 0);
        const maxV = Number(w.max_val ?? 100);
        const pct = Math.max(0, Math.min(1, (numV - minV) / Math.max(1e-6, maxV - minV)));
        const wt = (w.type || 'custom_readout').toLowerCase();
        const col = resolveColor(w.color, '#58a6ff');
        const effCol = getEffectiveColor(w, numV);
        const titleFs = Number(w.title_font_size || w.font_size || (wt.includes('tank') ? 11 : (wt === 'gui_spinner' ? 10 : 12)));
        const valFs = Number(w.value_font_size || (wt.includes('readout') ? Math.max(16, Math.min(32, Math.round(wh * 0.36))) : (wt === 'gui_spinner' ? 16 : 13)));
        const subFs = Number(w.sub_font_size || 10);
        const inferWidgetDecimals = (wk) => {
          const explicitDec = (wk && wk.decimals !== undefined && wk.decimals !== '' && !isNaN(Number(wk.decimals)))
            ? Number(wk.decimals)
            : ((wk && wk.precision !== undefined && wk.precision !== '' && !isNaN(Number(wk.precision))) ? Number(wk.precision) : NaN);
          if (!isNaN(explicitDec)) {
            return Math.max(0, Math.min(6, Math.round(explicitDec)));
          }
          const st = Math.abs(Number(wk && (wk.step_val || wk.step || wk.set_value || 0)));
          if (st > 0 && isFinite(st)) {
            for (let d = 0; d <= 6; d++) {
              const p10 = Math.pow(10, d);
              if (Math.abs(st * p10 - Math.round(st * p10)) < 1e-6) return d;
            }
            return 6;
          }
          return -1;
        };
        const formatWidgetNumber = (nv, wk) => {
          const expDec = inferWidgetDecimals(wk);
          const maxDec = expDec >= 0 ? Math.max(expDec, 6) : 6;
          const p10 = Math.pow(10, maxDec);
          let q = Math.round(nv * p10) / p10;
          if (Math.abs(q) < 1e-12) q = 0;
          let s = q.toFixed(maxDec);
          const minKeep = expDec > 0 ? expDec : 0;
          const dot = s.indexOf('.');
          if (dot >= 0) {
            let end = s.length;
            while (end > dot + 1 + minKeep && s[end - 1] === '0') end--;
            if (end === dot + 1) end = dot;
            s = s.slice(0, end);
          }
          return s === '-0' ? '0' : s;
        };
        const disp = (!isNaN(Number(rawVal)) && String(rawVal).trim() !== '' && typeof rawVal !== 'boolean')
          ? formatWidgetNumber(Number(rawVal), w)
          : String(rawVal ?? '--');
        const safeLbl = escHtml(lbl);
        const safeDisp = escHtml(disp);
        const safeUnit = w.unit ? escHtml(w.unit) : '';

        if (wt === 'gui_toggle' || wt === 'gui_toggle_slider' || wt === 'toggle_switch') {
          el.classList.add('interactive');
          const isOn = isWidgetToggleOn(w);
          const onCol = resolveColor(w.on_color || w.color || '#3fb950', '#3fb950');
          const offCol = resolveColor(w.off_color || '#48566a', '#48566a');
          const subTxt = getToggleSubtitle(w);
          const pillW = Math.max(54, Math.min(84, Math.round(ww * 0.35)));
          const pillH = Math.max(26, Math.min(40, Math.round(wh * 0.56)));
          const knobD = Math.max(20, Math.min(32, Math.round(wh * 0.44)));
          el.style.background = 'linear-gradient(180deg, #1c222b 0%, #12161c 100%)';
          el.style.borderColor = isOn ? onCol : '#30363d';
          el.style.flexDirection = 'row';
          el.style.alignItems = 'center';
          el.style.gap = '8px';
          el.innerHTML =
            '<div style="min-width:0;flex:1;display:flex;flex-direction:column;justify-content:center;">' +
              '<div style="display:flex;align-items:center;gap:6px;"><div class="w-title" style="font-size:' + titleFs + 'px;flex:1;">' + safeLbl + '</div>' + staleBadgeHtml(bind) + '</div>' +
              '<div class="w-sub" style="font-size:' + Math.max(8, subFs - 2) + 'px;margin-top:2px;">' + escHtml(subTxt) + '</div>' +
            '</div>' +
            '<div style="width:' + pillW + 'px;height:' + pillH + 'px;border-radius:999px;border:1px solid #3b4b66;background:#07090d;padding:2px;display:flex;align-items:center;justify-content:' + (isOn ? 'flex-end' : 'flex-start') + ';position:relative;flex-shrink:0;">' +
              (isOn ? '<span style="font-size:' + Math.max(8, subFs - 2) + 'px;font-weight:800;color:#3fb950;margin-right:auto;padding-left:6px;">' + escHtml(w.on_label || 'ON') + '</span>' : '') +
              '<div style="width:' + knobD + 'px;height:' + knobD + 'px;border-radius:999px;background:' + (isOn ? onCol : offCol) + ';border:1px solid rgba(255,255,255,0.4);box-shadow:' + (isOn ? '0 0 10px ' + onCol : 'none') + ';display:flex;align-items:center;justify-content:center;flex-shrink:0;">' +
                '<div style="width:6px;height:6px;border-radius:999px;background:#ffffff;"></div>' +
              '</div>' +
              (!isOn ? '<span style="font-size:' + Math.max(8, subFs - 2) + 'px;font-weight:800;color:#8b949e;margin-left:auto;padding-right:6px;">' + escHtml(w.off_label || 'OFF') + '</span>' : '') +
            '</div>';
          el.onclick = () => fireToggleWidget(w);
        } else if (wt === 'gui_latch_btn') {
          el.classList.add('interactive');
          const isOn = isWidgetToggleOn(w);
          const onCol = resolveColor(w.on_color || '#10b981', '#10b981');
          const offCol = resolveColor(w.off_color || '#1e293b', '#1e293b');
          const subTxt = getToggleSubtitle(w);
          const faceLbl = isOn ? (w.on_label || 'ON') : (w.off_label || 'OFF');
          el.style.padding = '6px';
          el.style.background = '#0d1117';
          el.style.borderColor = isOn ? onCol : '#30363d';
          el.style.boxShadow = isOn ? ('0 0 14px ' + onCol + '44') : '0 4px 12px rgba(0,0,0,0.6)';
          el.style.gap = '6px';
          el.innerHTML =
            '<div style="padding:2px 6px;background:#080b10;border-radius:4px;border:1px solid #21262d;display:flex;align-items:center;justify-content:space-between;gap:6px;flex-shrink:0;">' +
              '<span class="w-title" style="font-size:' + titleFs + 'px;">' + safeLbl + '</span>' +
              '<div style="display:flex;align-items:center;gap:4px;">' + staleBadgeHtml(bind) + '<span class="w-sub" style="font-size:' + Math.max(8, subFs - 2) + 'px;">' + escHtml(subTxt) + '</span></div>' +
            '</div>' +
            '<div style="flex:1;width:100%;border-radius:6px;border:2px solid ' + (isOn ? 'rgba(255,255,255,0.45)' : '#48566a') + ';background:' + (isOn ? onCol : offCol) + ';box-shadow:' + (isOn ? 'inset 0 2px 4px rgba(255,255,255,0.35), 0 0 16px ' + onCol + '88' : 'inset 0 2px 3px rgba(255,255,255,0.1), inset 0 -2px 4px rgba(0,0,0,0.6)') + ';display:flex;align-items:center;justify-content:center;padding:4px 8px;">' +
              '<span style="font-weight:900;font-size:' + Math.max(14, valFs) + 'px;letter-spacing:0.08em;text-transform:uppercase;color:' + (isOn ? '#04130d' : '#e6edf3') + ';">' + escHtml(faceLbl) + '</span>' +
            '</div>';
          el.onclick = () => fireToggleWidget(w);
        } else if (wt === 'gui_check_box') {
          el.classList.add('interactive');
          const isOn = isWidgetToggleOn(w);
          const onCol = resolveColor(w.on_color || w.color || '#58a6ff', '#58a6ff');
          const subTxt = getToggleSubtitle(w);
          const boxD = Math.max(22, Math.min(30, Math.round(wh * 0.42)));
          el.style.background = 'linear-gradient(180deg, #1c222b 0%, #12161c 100%)';
          el.style.borderColor = isOn ? onCol : '#30363d';
          el.innerHTML =
            '<div style="display:flex;align-items:center;gap:10px;height:100%;width:100%;">' +
              '<div style="width:' + boxD + 'px;height:' + boxD + 'px;border-radius:5px;border:2px solid ' + (isOn ? onCol : '#48566a') + ';background:#07090d;box-shadow:' + (isOn ? '0 0 10px ' + onCol + '55' : 'inset 0 2px 4px rgba(0,0,0,0.7)') + ';display:flex;align-items:center;justify-content:center;flex-shrink:0;">' +
                (isOn ? '<svg viewBox="0 0 16 16" style="width:70%;height:70%;"><path d="M2.5 8.5 L6.2 12.2 L13.5 4.2" fill="none" stroke="' + onCol + '" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"/></svg>' : '') +
              '</div>' +
              '<div style="min-width:0;flex:1;display:flex;flex-direction:column;justify-content:center;">' +
                '<div style="display:flex;align-items:center;gap:6px;"><span class="w-title" style="font-size:' + titleFs + 'px;flex:1;">' + safeLbl + '</span>' + staleBadgeHtml(bind) + '</div>' +
                '<div class="w-sub" style="font-size:' + Math.max(8, subFs - 2) + 'px;margin-top:2px;">' + escHtml(subTxt) + '</div>' +
              '</div>' +
            '</div>';
          el.onclick = () => fireToggleWidget(w);
        } else if (wt === 'custom_hoa_switch' || wt === 'hoa_switch') {
          el.classList.add('interactive');
          const offVal = String(w.off_value ?? w.off_val ?? '0');
          const handVal = String(w.hand_value ?? w.hand_val ?? '1');
          const autoVal = String(w.auto_value ?? w.auto_val ?? '2');
          const curStr = String(rawVal ?? '0').trim();
          const curUpper = curStr.toUpperCase();
          let activePos = 0; // 0=OFF, 1=HAND, 2=AUTO
          if (curStr === handVal || curUpper === 'HAND' || curUpper === 'MANUAL' || curStr === '1') activePos = 1;
          else if (curStr === autoVal || curUpper === 'AUTO' || curStr === '2') activePos = 2;
          else if (curStr === offVal || curUpper === 'OFF' || curStr === '0') activePos = 0;
          const borderCols = ['#6e7681', '#d29922', '#3fb950'];
          el.style.padding = '5px 6px';
          el.style.background = 'linear-gradient(180deg, #1c222b 0%, #10141a 100%)';
          el.style.borderColor = borderCols[activePos];
          const segDefs = [
            { pos: 1, key: 'HAND', label: String(w.hand_label || 'HAND'), val: handVal, col: '#d29922', blk: w.hand_target_block || w.target_block || '' },
            { pos: 0, key: 'OFF',  label: String(w.off_label  || 'OFF'),  val: offVal,  col: '#8b949e', blk: w.off_target_block  || w.target_block || '' },
            { pos: 2, key: 'AUTO', label: String(w.auto_label || 'AUTO'), val: autoVal, col: '#3fb950', blk: w.auto_target_block || w.target_block || '' }
          ];
          const segHtml = segDefs.map(sg => {
            const sel = activePos === sg.pos;
            return '<button data-hoa="' + escHtml(sg.key) + '" style="flex:1;min-width:0;border-radius:4px;border:1px solid ' + (sel ? sg.col : '#30363d') + ';background:' + (sel ? sg.col + '33' : '#090d12') + ';color:' + (sel ? '#ffffff' : '#8b949e') + ';font-weight:900;font-size:' + Math.max(10, valFs - 2) + 'px;letter-spacing:0.06em;cursor:pointer;box-shadow:' + (sel ? '0 0 10px ' + sg.col + '55' : 'none') + ';display:flex;align-items:center;justify-content:center;">' + escHtml(sg.label) + '</button>';
          }).join('');
          el.innerHTML =
            '<div class="w-head" style="margin-bottom:4px;">' +
              '<span class="w-title" style="font-size:' + titleFs + 'px;">' + safeLbl + '</span>' +
              '<div style="display:flex;align-items:center;gap:4px;">' + staleBadgeHtml(bind) + '<span class="w-sub" style="font-size:' + Math.max(8, subFs - 2) + 'px;">' + escHtml(writeBind ? formatTagRef(writeBind) : (bind ? formatTagRef(bind) : 'H-O-A')) + '</span></div>' +
            '</div>' +
            '<div style="flex:1;display:flex;gap:4px;align-items:stretch;min-height:28px;">' + segHtml + '</div>';
          el.querySelectorAll('button[data-hoa]').forEach(btn => {
            btn.onclick = async (ev) => {
              ev.stopPropagation();
              const k = btn.getAttribute('data-hoa');
              const sg = segDefs.find(x => x.key === k) || segDefs[1];
              _localState[w.id] = sg.val;
              if (writeBind) syncOptimisticCache(writeBind, sg.val);
              renderStage();
              await fetch('/api/hmi/action', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' },
                body: JSON.stringify({ id: w.id, bind_global: writeBind || '', value: sg.val, hoa_pos: sg.key, target_block: sg.blk || '', skip_block: false })
              });
              showToast((w.label || w.id) + ' → ' + sg.label + ' (' + sg.val + ')', sg.col);
              renderStage();
            };
          });
        } else if (wt === 'gui_dropdown_box' || wt === 'dropdown') {
          el.classList.add('interactive');
          const opts = parseDropdownOptions(w);
          const curVal = (rawVal !== undefined && rawVal !== null && String(rawVal).trim() !== '' && rawVal !== 50)
            ? String(rawVal)
            : String(_localState[w.id] ?? opts[0] ?? 'OFF');
          const isOpen = (_openDropdownId === w.id);
          if (isOpen) el.style.zIndex = '80';
          el.style.overflow = 'visible';
          el.style.background = 'linear-gradient(180deg, #1c222b 0%, #12161c 100%)';
          el.style.borderColor = isOpen ? col : '#3b4b66';
          let menuHtml = '';
          if (isOpen) {
            menuHtml = '<div style="position:absolute;left:0;right:0;top:calc(100% + 3px);background:#0d1117;border:1px solid ' + col + ';border-radius:6px;box-shadow:0 10px 24px rgba(0,0,0,0.85);z-index:90;overflow:hidden;">' +
              opts.map(opt => {
                const activeOpt = String(opt) === curVal;
                return '<div data-dd-opt="' + escHtml(opt) + '" style="padding:8px 10px;min-height:36px;display:flex;align-items:center;justify-content:space-between;background:' + (activeOpt ? col + '26' : '#0d1117') + ';color:' + (activeOpt ? '#ffffff' : '#c9d1d9') + ';border-bottom:1px solid #21262d;font-weight:' + (activeOpt ? '800' : '600') + ';font-size:' + Math.max(11, valFs - 1) + 'px;cursor:pointer;">' +
                  '<span>' + escHtml(opt) + '</span>' + (activeOpt ? '<span style="color:' + col + ';">✓</span>' : '') +
                '</div>';
              }).join('') +
            '</div>';
          }
          el.innerHTML =
            '<div class="w-head" style="margin-bottom:3px;">' +
              '<span class="w-title" style="font-size:' + titleFs + 'px;">' + safeLbl + '</span>' +
              '<div style="display:flex;align-items:center;gap:4px;">' + staleBadgeHtml(bind) + '<span class="w-sub" style="font-size:' + Math.max(8, subFs - 2) + 'px;">' + escHtml(writeBind ? formatTagRef(writeBind) : (bind ? formatTagRef(bind) : 'SELECT')) + '</span></div>' +
            '</div>' +
            '<div style="flex:1;min-height:28px;padding:0 10px;border-radius:5px;background:#07090d;border:1px solid ' + (isOpen ? col : '#30363d') + ';display:flex;align-items:center;justify-content:space-between;gap:8px;">' +
              '<span style="font-weight:800;font-size:' + Math.max(12, valFs - 1) + 'px;color:#e6edf3;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;">' + escHtml(curVal) + '</span>' +
              '<span style="color:' + col + ';font-size:11px;font-weight:900;">' + (isOpen ? '▲' : '▼') + '</span>' +
            '</div>' + menuHtml;
          el.onclick = (ev) => {
            ev.stopPropagation();
            _openDropdownId = (_openDropdownId === w.id) ? '' : w.id;
            renderStage();
          };
          el.querySelectorAll('[data-dd-opt]').forEach(optEl => {
            optEl.onclick = async (ev) => {
              ev.stopPropagation();
              const chosen = optEl.getAttribute('data-dd-opt') || '';
              _openDropdownId = '';
              _localState[w.id] = chosen;
              if (writeBind) syncOptimisticCache(writeBind, chosen);
              renderStage();
              const blk = w.target_block || w.on_target_block || '';
              await fetch('/api/hmi/action', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' },
                body: JSON.stringify({ id: w.id, bind_global: writeBind || '', value: chosen, target_block: blk || '', skip_block: false })
              });
              showToast((w.label || w.id) + ': ' + chosen, col);
              renderStage();
            };
          });
        } else if (wt === 'custom_alarm_banner' || wt === 'alarm_banner') {
          const sRaw = String(rawVal ?? '').trim();
          const sLow = sRaw.toLowerCase();
          const bindClean = String(bind || '').replace(/^[gG]\./, '').trim();
          let axisSpotlightName = String(w.axis_name || '').trim().toUpperCase();
          if (!axisSpotlightName && bindClean.toUpperCase().startsWith('AXIS.')) {
            const rest = bindClean.slice(5);
            const dot = rest.indexOf('.');
            if (dot > 0) axisSpotlightName = rest.slice(0, dot).toUpperCase();
          }

          let tone = 'ok';
          let badgeTxt = w.ok_label || '● NOMINAL';
          let detailTxt = String(w.nominal_text || (sRaw && sRaw !== '0' && sLow !== 'false' ? sRaw : 'ALL INTERLOCKS HEALTHY'));

          const boolTag = (t) => {
            const v = mech.get(t, false);
            return Boolean(v === true || v === 1 || String(v).toLowerCase() === 'true' || String(v) === '1');
          };
          const describeCia402Web = (errCode, swVal) => {
            const sw16 = Number(swVal || 0) & 0xFFFF;
            const swSt = ((sw16 & 0x004F) === 0x000F)
              ? 'CiA 402 Fault Reaction Active'
              : (((sw16 & 0x004F) === 0x0008) ? 'CiA 402 Fault Latched' : 'CiA 402 Drive Fault');
            const u16 = Number(errCode || 0) & 0xFFFF;
            if (u16 === 0xFF01) return 'BUS LOSS / DISARMED';
            if (u16 === 0xFF11) return 'PP Setpoint Ack Timeout';
            if (u16 === 0xFF12) return 'Homing Error / Timeout';
            if (u16 === 0x2310 || u16 === 0x2320) return 'Phase Overcurrent · ' + swSt;
            if (u16 === 0x3210) return 'DC Bus Overvoltage · ' + swSt;
            if (u16 === 0x3220) return 'DC Bus Undervoltage · ' + swSt;
            if (u16 === 0x4210 || u16 === 0x4310) return 'Drive Overtemperature · ' + swSt;
            if (u16 === 0x7300 || u16 === 0x7305) return 'Encoder / Feedback Fault · ' + swSt;
            if (u16 === 0x8611) return 'Following Error · ' + swSt;
            return swSt;
          };

          if (axisSpotlightName) {
            const pfx = 'AXIS.' + axisSpotlightName + '.';
            const motIdx = (w.motion_axis_idx !== undefined && w.motion_axis_idx !== '') ? Number(w.motion_axis_idx) : 0;
            const busUp = motIdx < 0 ? false : (mech.get('MOTION.ECAT.BusUp', null) === null ? true : boolTag('MOTION.ECAT.BusUp'));
            const isEn = boolTag(pfx + 'IsEnabled');
            const isFlt = boolTag(pfx + 'IsFaulted');
            const fltCode = Number(mech.get(pfx + 'FaultCode', 0) || 0);
            const swVal = motIdx >= 0 ? Number(mech.get('MOTION.AXIS' + motIdx + '.Statusword', 0) || 0) : 0;
            const isHomed = boolTag(pfx + 'IsHomed');
            const reqHome = Boolean(w.require_homing);
            const actPos = Number(mech.get(pfx + 'ActualPos', 0) || 0);
            const sMin = Number(w.soft_min ?? 0);
            const sMax = Number(w.soft_max ?? 96);
            const atTgt = boolTag(pfx + 'AtTarget');
            const isBusy = boolTag(pfx + 'IsBusy');
            const limNeg = boolTag(pfx + 'LimNeg');
            const limPos = boolTag(pfx + 'LimPos');
            const estop = boolTag(pfx + 'EStop');
            const uCode = fltCode & 0xFFFF;

            if (estop || fltCode === -2) {
              tone = 'fault'; badgeTxt = '▲ E-STOP';
              detailTxt = 'E-STOP ACTIVE — Release E-Stop & press Fault Reset';
            } else if (isFlt || fltCode !== 0) {
              tone = 'fault';
              if (uCode === 0xFF01) {
                badgeTxt = '▲ FAULT 0xFF01';
                detailTxt = 'BUS LOSS / DISARMED — Check cable & press Fault Reset';
              } else {
                const hex = '0x' + uCode.toString(16).toUpperCase().padStart(4, '0');
                badgeTxt = '▲ FAULT ' + hex;
                detailTxt = '0x603F=' + hex + ' (' + describeCia402Web(fltCode, swVal) + ') — Clear fault & press Fault Reset';
              }
            } else if (motIdx < 0) {
              tone = 'warn'; badgeTxt = '○ UNWIRED';
              detailTxt = 'UNWIRED — Connect Drive IN on Patchbay to enable motion';
            } else if (limNeg) {
              tone = 'warn'; badgeTxt = '⚠ HW LIMIT −';
              detailTxt = 'HARDWARE LIMIT MIN — Negative switch active; jog + away';
            } else if (limPos) {
              tone = 'warn'; badgeTxt = '⚠ HW LIMIT +';
              detailTxt = 'HARDWARE LIMIT MAX — Positive switch active; jog − away';
            } else if (reqHome && !isHomed) {
              tone = 'warn'; badgeTxt = '⚠ UNHOMED';
              detailTxt = 'UNHOMED — Home required before move';
            } else if ((sMax - sMin) > 1e-6 && (!reqHome || isHomed) && isEn && actPos <= sMin + 1e-6) {
              tone = 'warn'; badgeTxt = '⚠ SOFT LIMIT MIN';
              detailTxt = 'SOFT LIMIT MIN — At lower travel bound (' + sMin + ')';
            } else if ((sMax - sMin) > 1e-6 && (!reqHome || isHomed) && isEn && actPos >= sMax - 1e-6) {
              tone = 'warn'; badgeTxt = '⚠ SOFT LIMIT MAX';
              detailTxt = 'SOFT LIMIT MAX — At upper travel bound (' + sMax + ')';
            } else if (isEn) {
              tone = 'ok'; badgeTxt = '● READY / ARMED';
              detailTxt = 'READY / ARMED — ' + (atTgt ? 'At target position' : (isBusy ? 'Motion active' : 'Holding torque active'));
            } else if (!busUp) {
              tone = 'warn'; badgeTxt = '○ STANDBY';
              detailTxt = 'BUS STANDBY — Waiting for EtherCAT OP before arming';
            } else {
              tone = 'idle'; badgeTxt = '○ SAFE';
              detailTxt = 'SAFE / DISARMED — Toggle Torque ARMED to enable';
            }
          } else {
            let faulted = false;
            if (bind) {
              if (!isNaN(Number(sRaw)) && sRaw !== '') {
                if (w.warn_val !== undefined && w.warn_val !== '' && Number(w.warn_val) > 0) faulted = Number(sRaw) >= Number(w.warn_val);
                else faulted = Math.abs(Number(sRaw)) > 1e-9;
              } else if (sLow && sLow !== '0' && sLow !== 'false' && sLow !== 'ok' && sLow !== 'nominal' && sLow !== 'normal' && sLow !== 'none' && sLow !== 'clear' && sLow !== 'ready' && sLow !== '--') {
                faulted = true;
              }
            }
            if (faulted) {
              tone = 'fault';
              badgeTxt = w.alarm_label || '▲ FAULT';
              detailTxt = (sRaw && sRaw !== '1' && sLow !== 'true') ? sRaw : String(w.alarm_text || 'ACTIVE ALARM CONDITION');
            }
          }

          const bgCol = tone === 'fault'
            ? 'linear-gradient(90deg, #2d0f13 0%, #1c0b0e 100%)'
            : (tone === 'warn'
              ? 'linear-gradient(90deg, #271d09 0%, #191206 100%)'
              : (tone === 'idle'
                ? 'linear-gradient(90deg, #0b1626 0%, #08101c 100%)'
                : 'linear-gradient(90deg, #091912 0%, #07110d 100%)'));
          const bdCol = tone === 'fault' ? '#ff7b72' : (tone === 'warn' ? '#f0b429' : (tone === 'idle' ? '#58a6ff' : '#3fb950'));
          const txtCol = tone === 'fault' ? '#ffa198' : (tone === 'warn' ? '#fbbf24' : (tone === 'idle' ? '#79c0ff' : '#7ee787'));
          el.style.background = bgCol;
          el.style.border = '2px solid ' + bdCol;
          el.style.flexDirection = 'row';
          el.style.alignItems = 'center';
          el.style.gap = '10px';
          el.style.boxShadow = tone === 'fault' ? '0 0 16px rgba(248,81,73,0.35)' : '0 4px 12px rgba(0,0,0,0.5)';
          el.innerHTML =
            '<div style="padding:4px 8px;border-radius:4px;background:' + bdCol + '24;border:1px solid ' + bdCol + ';color:' + bdCol + ';font-weight:900;font-size:' + Math.max(10, titleFs) + 'px;letter-spacing:0.06em;white-space:nowrap;flex-shrink:0;">' + escHtml(badgeTxt) + '</div>' +
            '<div style="min-width:0;flex:1;display:flex;flex-direction:column;justify-content:center;">' +
              '<div style="display:flex;align-items:center;gap:6px;"><span class="w-title" style="font-size:' + titleFs + 'px;color:#e6edf3;">' + safeLbl + '</span>' + staleBadgeHtml(bind) + '</div>' +
              '<div style="font-size:' + Math.max(10, valFs - 3) + 'px;font-weight:700;color:' + txtCol + ';overflow:hidden;text-overflow:ellipsis;white-space:nowrap;">' + escHtml(detailTxt) + '</div>' +
            '</div>' +
            (bind ? '<span class="w-sub" style="font-size:9px;flex-shrink:0;">' + escHtml(formatTagRef(bind)) + '</span>' : '');
        } else if (wt === 'custom_sparkline' || wt === 'sparkline') {
          const histLen = Math.max(8, Math.min(240, Number(w.history_len || 60)));
          const wid = w.id || bind || 'spark';
          if (!Array.isArray(_sparkHistory[wid])) _sparkHistory[wid] = [];
          const arr = _sparkHistory[wid];
          if (arr.length === 0 && !isNaN(numV)) arr.push(numV);
          let lo = minV, hi = maxV;
          const autoScale = (w.auto_scale_y === undefined) ? true : Boolean(w.auto_scale_y);
          if (autoScale && arr.length > 0) {
            lo = Math.min(...arr);
            hi = Math.max(...arr);
            if (Math.abs(hi - lo) < 1e-6) { lo -= 1; hi += 1; }
            else { const pad = (hi - lo) * 0.1; lo -= pad; hi += pad; }
          }
          const spanY = Math.max(1e-6, hi - lo);
          const pts = arr.map((v, idx) => {
            const x = arr.length <= 1 ? 200 : (idx / (arr.length - 1)) * 200;
            const y = 56 - Math.max(0, Math.min(1, (v - lo) / spanY)) * 50;
            return x.toFixed(1) + ',' + y.toFixed(1);
          }).join(' ');
          const areaPts = arr.length > 1 ? ('0,58 ' + pts + ' 200,58') : '';
          const lw = Math.max(1.2, Math.min(5, Number(w.line_width || 2.0)));
          el.style.background = '#07090d';
          el.style.borderColor = '#30363d';
          el.innerHTML =
            '<div class="w-head">' +
              '<span class="w-title" style="font-size:' + titleFs + 'px;color:#8b949e;">' + safeLbl + '</span>' +
              '<div style="display:flex;align-items:center;gap:5px;">' + staleBadgeHtml(bind) +
                '<span style="font-weight:900;font-size:' + Math.max(12, valFs - 2) + 'px;color:' + effCol + ';">' + safeDisp + (safeUnit ? ' ' + safeUnit : '') + '</span>' +
              '</div>' +
            '</div>' +
            '<svg viewBox="0 0 200 60" preserveAspectRatio="none" style="width:100%;flex:1;min-height:0;background:#05070b;border:1px solid #161b22;border-radius:4px;">' +
              '<line x1="0" y1="30" x2="200" y2="30" stroke="#161b22" stroke-width="1" stroke-dasharray="3 3"/>' +
              (areaPts ? '<polygon points="' + areaPts + '" fill="' + effCol + '" fill-opacity="0.14"/>' : '') +
              (pts ? '<polyline points="' + pts + '" fill="none" stroke="' + effCol + '" stroke-width="' + lw + '" stroke-linecap="round" stroke-linejoin="round"/>' : '') +
            '</svg>' +
            '<div style="display:flex;justify-content:space-between;font-size:8.5px;color:#6e7681;">' +
              '<span>LO ' + lo.toFixed(1) + '</span><span>' + escHtml(bind ? formatTagRef(bind) : 'TREND') + ' (' + arr.length + '/' + histLen + ')</span><span>HI ' + hi.toFixed(1) + '</span>' +
            '</div>';
        } else if (wt === 'gui_button' || wt === 'button_cmd' || wt === 'custom_commit_btn') {
          el.classList.add('interactive');
          const blk = w.target_block || w.on_target_block || w.on_block || '';
          const setVal = w.set_value ?? w.cmd_val ?? w.on_value ?? '1';
          const relVal = w.release_value ?? w.off_value ?? w.off_val ?? '0';
          const isMomentary = Boolean(w.momentary);
          const pulseMs = Math.max(0, Number(w.pulse_ms || 0));
          const isCommit = (wt === 'custom_commit_btn');
          const armed = isCommit && (_armedUntil[w.id] && Date.now() < _armedUntil[w.id]);
          const isHeld = isMomentary && Boolean(_localState[w.id] === 1 || parseBoolLike(rawVal, setVal));
          const isPulsing = pulseMs > 0 && Boolean((_pulsedUntil[w.id] && Date.now() < _pulsedUntil[w.id]) || _localState[w.id] === 1);
          const isActiveFace = isHeld || isPulsing;
          const btnCol = armed ? '#f85149' : (isActiveFace ? '#3fb950' : col);
          const faceTitle = armed ? ('CONFIRM: ' + lbl) : lbl;
          const sub = armed
            ? 'TAP AGAIN WITHIN 3s TO EXECUTE'
            : (isMomentary
              ? ('HOLD • ' + (bind ? formatTagRef(bind) : 'MOMENTARY'))
              : (pulseMs > 0
                ? ((isPulsing ? '● PULSING • ' : 'PULSE • ') + (bind ? formatTagRef(bind) : 'TRIGGER'))
                : (blk ? ('▶ ' + blk) : (bind ? formatTagRef(bind) : (isCommit ? '2-STEP COMMIT' : 'PUSHBUTTON')))));
          el.style.padding = '4px';
          el.style.background = 'linear-gradient(180deg, #21262d 0%, #14181f 100%)';
          el.style.borderColor = armed ? '#f85149' : (isActiveFace ? '#3fb950' : '#3b4b66');
          el.innerHTML =
            '<div style="width:64px;height:4px;border-radius:999px;margin:2px auto 0;background:' + btnCol + ';box-shadow:0 0 8px ' + btnCol + ';"></div>' +
            '<div style="flex:1;width:100%;margin-top:3px;border-radius:4px;background:' + (armed ? 'linear-gradient(180deg, #49161b 0%, #2a0d11 100%)' : (isActiveFace ? 'linear-gradient(180deg, #123822 0%, #0b2416 100%)' : 'linear-gradient(180deg, #2c3645 0%, #1a212b 100%)')) + ';border:1px solid ' + (armed ? '#ff7b72' : (isActiveFace ? '#3fb950' : '#48566a')) + ';display:flex;flex-direction:column;align-items:center;justify-content:center;padding:2px 6px;">' +
              '<span class="w-title" style="font-size:' + titleFs + 'px;text-align:center;color:' + (armed ? '#ffa198' : '#e6edf3') + ';">' + escHtml(faceTitle) + '</span>' +
              '<span class="w-sub" style="font-size:' + Math.max(8, subFs - 2) + 'px;margin-top:2px;">' + escHtml(sub) + '</span>' +
            '</div>';
          if (isMomentary && writeBind) {
            el.onpointerdown = async (ev) => {
              if (ev.button !== undefined && ev.button !== 0) return;
              ev.preventDefault();
              ev.stopPropagation();
              _activeMomentaryHold = { wid: w.id, writeBind, relVal };
              _localState[w.id] = 1;
              el.style.borderColor = '#3fb950';
              const innerFace = el.children.length > 1 ? el.children[1] : null;
              if (innerFace) {
                innerFace.style.background = 'linear-gradient(180deg, #123822 0%, #0b2416 100%)';
                innerFace.style.borderColor = '#3fb950';
              }
              try { el.setPointerCapture(ev.pointerId); } catch (_) {}
              await mech.set(writeBind, setVal);
            };
            el.onpointerup = (ev) => {
              ev.stopPropagation();
              _releaseGlobalMomentary();
            };
            el.onpointercancel = () => { _releaseGlobalMomentary(); };
          } else if (pulseMs > 0 && !isCommit) {
            el.onpointerdown = async (ev) => {
              if (ev.button !== undefined && ev.button !== 0) return;
              ev.preventDefault();
              ev.stopPropagation();
              const holdMs = Math.max(200, pulseMs);
              _pulsedUntil[w.id] = Date.now() + holdMs;
              _localState[w.id] = 1;
              if (_pulseTimers[w.id]) {
                clearTimeout(_pulseTimers[w.id]);
                delete _pulseTimers[w.id];
              }
              el.style.borderColor = '#3fb950';
              const topBar = el.children.length > 0 ? el.children[0] : null;
              const innerFace = el.children.length > 1 ? el.children[1] : null;
              if (topBar) {
                topBar.style.background = '#3fb950';
                topBar.style.boxShadow = '0 0 10px #3fb950';
              }
              if (innerFace) {
                innerFace.style.background = 'linear-gradient(180deg, #123822 0%, #0b2416 100%)';
                innerFace.style.borderColor = '#3fb950';
              }
              if (writeBind) syncOptimisticCache(writeBind, setVal);
              const pulseRes = await sendHmiAction({
                id: w.id,
                bind_global: writeBind || '',
                value: setVal,
                target_block: blk || '',
                skip_block: false,
                pulse_ms: holdMs,
                release_value: relVal
              }).catch(() => ({ ok: false }));
              if (!pulseRes.ok) {
                _pulsedUntil[w.id] = 0;
                _localState[w.id] = 0;
                if (writeBind) syncOptimisticCache(writeBind, relVal);
                renderStage(true);
                return;
              }
              showToast('⚡ ' + (w.label || w.id), '#3fb950');
              _pulseTimers[w.id] = setTimeout(() => {
                delete _pulseTimers[w.id];
                _pulsedUntil[w.id] = 0;
                _localState[w.id] = 0;
                if (writeBind) syncOptimisticCache(writeBind, relVal);
                renderStage(true);
              }, holdMs);
            };
          } else {
            el.onclick = async () => {
              if (isCommit && !(_armedUntil[w.id] && Date.now() < _armedUntil[w.id])) {
                _armedUntil[w.id] = Date.now() + 3000;
                showToast('ARMED: Tap again within 3s to confirm', '#d29922');
                renderStage();
                setTimeout(() => { renderStage(); }, 3050);
                return;
              }
              _armedUntil[w.id] = 0;
              if (writeBind) syncOptimisticCache(writeBind, setVal);
              const effPulseMs = pulseMs > 0 ? Math.max(200, pulseMs) : 0;
              const actResp = await sendHmiAction({
                id: w.id,
                bind_global: writeBind || '',
                value: setVal,
                target_block: blk || '',
                skip_block: false,
                pulse_ms: effPulseMs,
                release_value: relVal
              });
              if (!actResp.ok) {
                if (writeBind) syncOptimisticCache(writeBind, relVal);
                renderStage(true);
                return;
              }
              if (blk && actResp.ok) {
                showToast('⚡ Executed ' + blk + '()', col);
              }
              if (effPulseMs > 0 && writeBind) {
                setTimeout(() => {
                  syncOptimisticCache(writeBind, relVal);
                  renderStage();
                }, effPulseMs);
              }
              renderStage();
            };
          }
        } else if (wt === 'gui_spinner' || wt === 'setpoint_nudge') {
          const step = Number(w.step_val || w.step || w.set_value || 1);
          const tagTxt = writeBind ? formatTagRef(writeBind) : (bind ? formatTagRef(bind) : 'SETPOINT');
          const isEditingThis = Boolean(widKey && _editingSpinnerWid === widKey);
          const draftStr = isEditingThis
            ? String(_spinnerDraft[widKey] ?? formatWidgetNumber(numV, w))
            : '';
          el.style.padding = '0';
          el.style.background = 'linear-gradient(180deg, #1c222b 0%, #12161c 100%)';
          el.style.borderColor = isEditingThis ? col : '#3b4b66';
          el.innerHTML =
            '<div style="padding:2px 8px;background:#0d1117;border-bottom:1px solid #21262d;display:flex;align-items:center;justify-content:space-between;gap:4px;">' +
              '<span class="w-title" style="font-size:' + titleFs + 'px;color:#8b949e;">' + safeLbl + '</span>' +
              '<div style="display:flex;align-items:center;gap:4px;">' + staleBadgeHtml(bind) + '<span class="w-sub" style="font-size:' + Math.max(8, subFs - 2) + 'px;">' + escHtml(tagTxt) + '</span></div>' +
            '</div>' +
            '<div style="flex:1;display:flex;align-items:stretch;padding:4px;gap:4px;background:#11151c;min-height:0;">' +
              '<button class="w-btn" data-dir="-1" style="width:44px;flex-shrink:0;">−</button>' +
              '<div data-spinner-box="' + escHtml(widKey) + '" title="Click to type exact value" style="flex:1;min-width:0;padding:0 6px;border-radius:4px;background:#07090d;border:1px solid ' + (isEditingThis ? col : '#21262d') + ';box-shadow:inset 0 2px 6px rgba(0,0,0,0.85);display:flex;align-items:center;justify-content:center;overflow:hidden;cursor:text;">' +
                (isEditingThis
                  ? '<input type="number" step="any" data-spinner-input="' + escHtml(widKey) + '" value="' + escHtml(draftStr) + '" style="width:100%;height:100%;background:transparent;border:0;outline:none;text-align:center;font-family:inherit;font-weight:900;font-size:' + valFs + 'px;color:#ffffff;" />'
                  : '<span style="font-weight:800;font-size:' + valFs + 'px;color:' + col + ';text-shadow:0 0 8px ' + col + '55;white-space:nowrap;">' + safeDisp + (safeUnit ? ' ' + safeUnit : '') + '</span>') +
              '</div>' +
              '<button class="w-btn" data-dir="1" style="width:44px;flex-shrink:0;">+</button>' +
            '</div>' +
            '<div style="height:3px;width:100%;background:#07090d;border-top:1px solid #21262d;overflow:hidden;">' +
              '<div style="height:100%;width:' + Math.round(pct * 100) + '%;background:' + col + ';box-shadow:0 0 6px ' + col + ';"></div>' +
            '</div>';

          const commitSpinnerNumber = async (rawEntered, dirLabel) => {
            const parsed = Number(String(rawEntered ?? '').trim());
            if (isNaN(parsed) || String(rawEntered ?? '').trim() === '') return;
            const stepDec = Math.max(6, inferWidgetDecimals(w));
            const qScale = Math.pow(10, stepDec);
            const next = Math.max(minV, Math.min(maxV, Math.round(parsed * qScale) / qScale));
            _localState[w.id] = next;
            if (writeBind) syncOptimisticCache(writeBind, next);
            const blk = dirLabel === 'inc'
              ? (w.inc_target_block || w.target_block || '')
              : (dirLabel === 'dec' ? (w.dec_target_block || w.target_block || '') : (w.target_block || ''));
            const spRes = await sendHmiAction({ id: w.id, bind_global: writeBind || '', value: next, direction: dirLabel, target_block: blk || '', skip_block: false }).catch(() => ({ ok: false }));
            if (!spRes.ok) return undefined;
            return next;
          };

          const valBox = el.querySelector('[data-spinner-box]');
          const numInp = el.querySelector('[data-spinner-input]');
          if (numInp) {
            let doneEdit = false;
            const finishEdit = async (applyVal) => {
              if (doneEdit) return;
              doneEdit = true;
              const entered = numInp.value;
              _editingSpinnerWid = '';
              delete _spinnerDraft[widKey];
              if (applyVal) {
                const applied = await commitSpinnerNumber(entered, 'set');
                if (applied !== undefined) {
                  const unitSuffix = w.unit ? (' ' + String(w.unit)) : '';
                  showToast((w.label || w.id) + ' = ' + applied + unitSuffix, col);
                }
              }
              renderStage(true);
            };
            numInp.oninput = () => { _spinnerDraft[widKey] = numInp.value; };
            numInp.onkeydown = (ev) => {
              ev.stopPropagation();
              if (ev.key === 'Enter') {
                ev.preventDefault();
                finishEdit(true);
              } else if (ev.key === 'Escape') {
                ev.preventDefault();
                finishEdit(false);
              }
            };
            numInp.onblur = () => { finishEdit(true); };
            setTimeout(() => {
              try { numInp.focus(); numInp.select(); } catch (_) {}
            }, 0);
          } else if (valBox && widKey) {
            valBox.onclick = (ev) => {
              ev.stopPropagation();
              _editingSpinnerWid = widKey;
              _spinnerDraft[widKey] = formatWidgetNumber(numV, w);
              renderStage(true);
            };
          }

          el.querySelectorAll('button').forEach(btn => {
            btn.onclick = async (ev) => {
              ev.stopPropagation();
              _editingSpinnerWid = '';
              delete _spinnerDraft[widKey];
              const d = Number(btn.getAttribute('data-dir'));
              await commitSpinnerNumber(numV + d * step, d > 0 ? 'inc' : 'dec');
              renderStage(true);
            };
          });
        } else if (wt === 'gui_slider_bar' || wt === 'gui_slider' || wt === 'slider_sp') {
          el.classList.add('interactive');
          el.style.background = 'linear-gradient(180deg, #1c222b 0%, #12161c 100%)';
          el.innerHTML =
            '<div class="w-head">' +
              '<span class="w-title" style="font-size:' + titleFs + 'px;">' + safeLbl + '</span>' +
              '<div style="display:flex;align-items:center;gap:4px;">' + staleBadgeHtml(bind) + '<span style="padding:1px 6px;border-radius:4px;background:#090d12;border:1px solid #3b4b66;color:#79c0ff;font-weight:800;font-size:' + valFs + 'px;">' + safeDisp + (safeUnit ? ' ' + safeUnit : '') + '</span></div>' +
            '</div>' +
            '<div style="position:relative;width:100%;margin:auto 0;">' +
              '<div style="width:100%;height:10px;background:#07090d;border:1px solid #30363d;border-radius:999px;overflow:hidden;">' +
                '<div style="height:100%;width:' + Math.round(pct * 100) + '%;background:linear-gradient(90deg, ' + effCol + '88, ' + effCol + ');border-radius:999px;"></div>' +
              '</div>' +
              '<div style="width:16px;height:16px;border-radius:999px;background:linear-gradient(180deg, #e6edf3, #8b949e);border:2px solid #58a6ff;position:absolute;top:5px;transform:translateY(-50%);left:calc(' + Math.round(pct * 100) + '% - 8px);"></div>' +
              '<div style="display:flex;justify-content:space-between;font-size:' + Math.max(7, subFs - 4) + 'px;color:#8b949e;padding-top:4px;">' +
                '<span>| 0%</span><span>| 25%</span><span>| 50%</span><span>| 75%</span><span>| 100%</span>' +
              '</div>' +
            '</div>';
          el.onclick = async (ev) => {
            const r = el.getBoundingClientRect();
            const p = Math.max(0, Math.min(1, (ev.clientX - r.left - 12) / Math.max(1, r.width - 24)));
            const sStep = Number(w.step_val || w.step || 0) > 0 ? Number(w.step_val || w.step) : 0.1;
            const rawVal = minV + p * (maxV - minV);
            const qVal = minV + Math.round((rawVal - minV) / sStep) * sStep;
            const nv = Math.max(minV, Math.min(maxV, Math.round(qVal * 1000000) / 1000000));
            _localState[w.id] = nv;
            if (writeBind) syncOptimisticCache(writeBind, nv);
            await sendHmiAction({ id: w.id, bind_global: writeBind || '', value: nv, target_block: w.target_block || '', skip_block: false }).catch(() => {});
            renderStage();
          };
        } else if (wt === 'custom_tank_bar' || wt === 'gui_tank' || wt === 'gui_level' || wt === 'gui_bar') {
          const az = getActiveZone(w, numV);
          const azCol = az ? resolveColor(az.color, '#3fb950') : '#3fb950';
          const tkLabels = getScaleTicks(w);
          const subLbl = getSubLabelText(w, pct, numV);
          el.style.borderRadius = '12px';
          el.style.background = 'linear-gradient(180deg, #1a202c 0%, #0d1117 100%)';
          el.style.border = '2px solid ' + effCol;
          el.style.padding = '8px';

          let zoneStripsHtml = '';
          let zoneLinesHtml = '';
          if (Array.isArray(w.zones) && w.zones.length > 0) {
            const span = Math.max(1e-6, maxV - minV);
            w.zones.forEach(z => {
              const bPct = Math.max(0, Math.min(100, Math.round(((Number(z.min ?? minV) - minV) / span) * 100)));
              const tPct = Math.max(0, Math.min(100, Math.round(((Number(z.max ?? maxV) - minV) / span) * 100)));
              const hPct = Math.max(2, tPct - bPct);
              const zc = resolveColor(z.color, '#3fb950');
              zoneStripsHtml += '<div style="position:absolute;right:0;bottom:' + bPct + '%;height:' + hPct + '%;width:4px;background:' + zc + ';"></div>';
              zoneLinesHtml += '<div style="position:absolute;left:0;right:0;bottom:' + tPct + '%;border-top:1px dashed ' + zc + 'aa;z-index:5;display:flex;align-items:center;padding-left:4px;">' +
                '<span style="font-size:6.5px;font-weight:800;color:' + zc + ';background:rgba(7,9,13,0.85);padding:0 2px;margin-top:-8px;">' + escHtml(z.label || 'Z') + ':' + escHtml(z.max) + '</span></div>';
            });
          } else if (w.warn_val !== undefined && w.warn_val !== '') {
            const wPct = Math.max(2, Math.min(98, Math.round(((Number(w.warn_val) - minV) / Math.max(1e-6, maxV - minV)) * 100)));
            zoneLinesHtml = '<div style="position:absolute;left:0;right:0;bottom:' + wPct + '%;border-top:1px dashed #ff7b72;z-index:5;display:flex;justify-content:flex-end;padding-right:4px;">' +
              '<span style="font-size:7px;font-weight:800;color:#ff7b72;background:rgba(7,9,13,0.85);padding:0 2px;margin-top:-9px;">W:' + escHtml(w.warn_val) + '</span></div>';
          }

          el.innerHTML =
            '<div style="background:#080b10;border:1px solid #30363d;border-radius:4px;padding:3px 8px;display:flex;align-items:center;justify-content:space-between;gap:4px;flex-shrink:0;">' +
              '<span class="w-title" style="font-size:' + titleFs + 'px;">' + safeLbl + '</span>' +
              '<div style="display:flex;align-items:center;gap:4px;">' + staleBadgeHtml(bind) +
                (az ? '<span style="padding:1px 5px;border-radius:3px;border:1px solid ' + azCol + '88;background:' + azCol + '22;color:' + azCol + ';font-size:8.5px;font-weight:800;">' + escHtml(az.label || 'ZONE') + '</span>' : '') +
              '</div>' +
            '</div>' +
            '<div style="position:relative;flex:1;width:100%;margin:6px 0;border-radius:8px;background:#07090d;border:1px solid #30363d;overflow:hidden;display:flex;">' +
              '<div style="width:36px;height:100%;display:flex;flex-direction:column;justify-content:space-between;padding:4px 2px;font-size:8px;color:#8b949e;border-right:1px solid #21262d;background:rgba(13,17,23,0.85);position:relative;flex-shrink:0;">' +
                tkLabels.map(tk => '<span style="white-space:nowrap;overflow:hidden;">- ' + escHtml(tk) + '</span>').join('') +
                zoneStripsHtml +
              '</div>' +
              '<div style="flex:1;height:100%;position:relative;overflow:hidden;">' +
                '<div style="position:absolute;bottom:0;left:0;right:0;height:' + Math.max(2, Math.round(pct * 100)) + '%;background:linear-gradient(180deg, ' + effCol + 'cc 0%, ' + effCol + '38 100%);transition:height 0.18s;">' +
                  '<div style="width:100%;height:2px;background:#ffffff;box-shadow:0 0 8px ' + effCol + ';"></div>' +
                '</div>' +
                zoneLinesHtml +
                '<div style="position:absolute;right:0;top:25%;width:10px;border-top:1px solid rgba(110,118,129,0.8);"><span style="position:absolute;right:12px;top:-6px;font-size:6.5px;color:#8b949e;">75%</span></div>' +
                '<div style="position:absolute;right:0;top:50%;width:14px;border-top:1px solid #8b949e;"><span style="position:absolute;right:16px;top:-6px;font-size:6.5px;color:#8b949e;">50%</span></div>' +
                '<div style="position:absolute;right:0;top:75%;width:10px;border-top:1px solid rgba(110,118,129,0.8);"><span style="position:absolute;right:12px;top:-6px;font-size:6.5px;color:#8b949e;">25%</span></div>' +
              '</div>' +
            '</div>' +
            '<div style="background:#06080c;border:1px solid #21262d;border-radius:6px;padding:4px 8px;display:flex;justify-content:space-between;align-items:center;flex-shrink:0;gap:4px;">' +
              (subLbl ? '<span style="font-weight:800;font-size:' + subFs + 'px;color:' + effCol + ';">' + escHtml(subLbl) + '</span>' : '<span></span>') +
              '<span style="font-weight:800;font-size:' + valFs + 'px;color:#e6edf3;margin-left:auto;">' + safeDisp + (safeUnit ? ' ' + safeUnit : '') + '</span>' +
            '</div>';
        } else if (wt === 'gui_progress_bar') {
          const subLbl = getSubLabelText(w, pct, numV);
          el.innerHTML =
            '<div class="w-head"><span class="w-title" style="font-size:' + titleFs + 'px;">' + safeLbl + '</span><div style="display:flex;align-items:center;gap:4px;">' + staleBadgeHtml(bind) + '<span style="font-size:' + valFs + 'px;font-weight:900;color:' + effCol + ';">' + safeDisp + (safeUnit ? ' ' + safeUnit : '') + '</span></div></div>' +
            '<div style="width:100%;height:14px;background:#07090d;border:1px solid #21262d;border-radius:4px;overflow:hidden;margin:auto 0;">' +
              '<div style="height:100%;width:' + Math.round(pct * 100) + '%;background:linear-gradient(90deg, ' + effCol + '88, ' + effCol + ');box-shadow:0 0 10px ' + effCol + ';transition:width 0.15s;"></div>' +
            '</div>' +
            '<div style="display:flex;justify-content:space-between;font-size:' + subFs + 'px;">' +
              '<span style="color:#79c0ff;font-weight:800;">' + escHtml(subLbl) + '</span>' +
              '<span style="color:#8b949e;">' + safeDisp + ' ' + safeUnit + '</span>' +
            '</div>';
        } else if (wt === 'custom_led' || wt === 'gui_led') {
          const isOn = bind ? isWidgetToggleOn(w) : true;
          const lampD = Math.max(18, Math.min(34, Math.round(wh * 0.42)));
          el.style.background = 'linear-gradient(180deg, #1c222b 0%, #12161c 100%)';
          el.style.flexDirection = 'row';
          el.style.alignItems = 'center';
          el.style.gap = '12px';
          el.innerHTML =
            '<div style="border-radius:999px;padding:3px;background:linear-gradient(135deg, #6e7681, #30363d, #161b22);border:2px solid rgba(139,148,158,0.7);box-shadow:' + (isOn ? '0 0 14px ' + col + '88' : 'none') + ';flex-shrink:0;">' +
              '<div style="border-radius:999px;padding:2px;background:#090d12;border:1px solid #48566a;">' +
                '<div style="width:' + lampD + 'px;height:' + lampD + 'px;border-radius:999px;background:' + (isOn ? 'radial-gradient(circle at 35% 35%, #ffffff 0%, ' + col + ' 55%, #0d1117 100%)' : 'radial-gradient(circle at 35% 35%, #30363d 0%, #161b22 70%, #090d12 100%)') + ';display:flex;align-items:center;justify-content:center;">' +
                  '<div style="width:6px;height:6px;border-radius:999px;background:' + (isOn ? 'rgba(255,255,255,0.8)' : 'rgba(255,255,255,0.2)') + ';"></div>' +
                '</div>' +
              '</div>' +
            '</div>' +
            '<div style="min-width:0;flex:1;overflow:hidden;">' +
              '<div style="display:flex;align-items:center;gap:6px;"><div class="w-title" style="font-size:' + titleFs + 'px;flex:1;">' + safeLbl + '</div>' + staleBadgeHtml(bind) + '</div>' +
              '<div class="w-sub" style="font-size:' + subFs + 'px;margin-top:2px;">' + escHtml(bind ? formatTagRef(bind) : 'STATUS LAMP') + '</div>' +
            '</div>';
        } else if (wt === 'custom_speed_dial' || wt === 'gui_gauge') {
          const angRad = (135 + 270 * pct) * Math.PI / 180;
          const nx2 = (70 + 37 * Math.cos(angRad)).toFixed(1);
          const ny2 = (64 + 37 * Math.sin(angRad)).toFixed(1);
          const subLbl = getSubLabelText(w, pct, numV);
          el.style.borderRadius = '12px';
          el.style.background = 'linear-gradient(180deg, #161b22 0%, #0a0d12 100%)';
          el.innerHTML =
            '<svg viewBox="0 0 140 128" style="width:100%;flex:1;min-height:0;">' +
              '<circle cx="70" cy="64" r="57" fill="#07090d" stroke="#30363d" stroke-width="2"/>' +
              '<circle cx="70" cy="64" r="53" fill="none" stroke="#21262d" stroke-width="1" stroke-dasharray="2 4"/>' +
              '<circle cx="70" cy="64" r="45" fill="none" stroke="#161b22" stroke-width="8" stroke-dasharray="212 400" transform="rotate(135 70 64)"/>' +
              '<circle cx="70" cy="64" r="45" fill="none" stroke="#d29922" stroke-opacity="0.4" stroke-width="8" stroke-dasharray="35 400" stroke-dashoffset="-141" transform="rotate(135 70 64)"/>' +
              '<circle cx="70" cy="64" r="45" fill="none" stroke="#ff7b72" stroke-opacity="0.6" stroke-width="8" stroke-dasharray="35 400" stroke-dashoffset="-176" transform="rotate(135 70 64)"/>' +
              '<circle cx="70" cy="64" r="45" fill="none" stroke="' + effCol + '" stroke-width="8" stroke-dasharray="' + (212 * pct).toFixed(1) + ' 400" transform="rotate(135 70 64)" stroke-linecap="round"/>' +
              '<path d="M41.7,92.3 L36.5,97.5 M32.0,76.4 L25.3,78.5 M30.2,57.7 L23.3,56.6 M36.9,40.5 L31.0,36.5 M50.9,28.4 L47.5,22.5 M70.0,24.0 L70.0,17.0 M89.1,28.4 L92.5,22.5 M103.1,40.5 L109.0,36.5 M109.8,57.7 L116.7,56.6 M108.0,76.4 L114.7,78.5 M98.3,92.3 L103.5,97.5" stroke="#8b949e" stroke-width="1.6" stroke-linecap="round"/>' +
              '<text x="28" y="111" text-anchor="middle" fill="#8b949e" font-family="monospace" font-size="8.5">' + minV + '</text>' +
              '<text x="112" y="111" text-anchor="middle" fill="#8b949e" font-family="monospace" font-size="8.5">' + maxV + '</text>' +
              '<line x1="70" y1="64" x2="' + nx2 + '" y2="' + ny2 + '" stroke="#ff7b72" stroke-width="3" stroke-linecap="round"/>' +
              '<circle cx="70" cy="64" r="6" fill="#30363d" stroke="#e6edf3" stroke-width="1.5"/>' +
              '<text x="70" y="102" text-anchor="middle" fill="' + effCol + '" font-family="monospace" font-size="' + Math.min(18, Math.max(10, valFs)) + '" font-weight="bold">' + safeDisp + ' ' + escHtml(w.unit || '%') + '</text>' +
            '</svg>' +
            '<div style="width:100%;display:flex;justify-content:space-between;align-items:center;padding:0 4px;gap:4px;">' +
              (subLbl ? '<span style="color:#79c0ff;font-weight:800;font-size:' + subFs + 'px;">' + escHtml(subLbl) + '</span>' : '') +
              '<span class="w-title" style="font-size:' + titleFs + 'px;color:#8b949e;text-align:center;flex:1;">' + safeLbl + '</span>' +
              staleBadgeHtml(bind) +
            '</div>';
        } else if (wt === 'gui_group_box' || wt === 'gui_panel') {
          el.style.background = 'rgba(22, 27, 34, 0.2)';
          el.style.border = '1px dashed ' + col;
          el.style.overflow = 'visible';
          el.innerHTML =
            '<div style="position:absolute;top:-11px;left:12px;padding:1px 8px;border-radius:4px;background:#0d1117;border:1px solid ' + col + ';color:' + col + ';font-size:' + titleFs + 'px;font-weight:800;text-transform:uppercase;display:flex;align-items:center;gap:6px;">' +
              '<span style="width:6px;height:6px;border-radius:999px;background:' + col + ';"></span>' +
              '<span>' + safeLbl + '</span>' +
            '</div>';
        } else if (wt === 'gui_label') {
          el.style.background = 'transparent';
          el.style.border = 'none';
          el.style.borderBottom = '2px solid ' + col;
          el.style.borderRadius = '0';
          el.style.boxShadow = 'none';
          el.style.flexDirection = 'row';
          el.style.alignItems = 'center';
          el.style.gap = '8px';
          el.style.padding = '0 4px';
          el.innerHTML =
            '<div style="width:8px;height:16px;border-radius:2px;background:' + col + ';flex-shrink:0;"></div>' +
            '<span class="w-title" style="font-size:' + titleFs + 'px;color:' + col + ';">' + safeLbl + '</span>';
        } else if (wt === 'gui_status_readout') {
          const sTxt = String(rawVal ?? '--').trim();
          const sUp = sTxt.toUpperCase();
          const isBad = sUp.includes('FAULT') || sUp.includes('ERR') || sUp.includes('TRIP') || sUp.includes('ALARM') || sUp === 'OFFLINE';
          const isWarn = sUp.includes('WARN') || sUp.includes('HOLD') || sUp.includes('MANUAL') || sUp.includes('PAUS');
          const stCol = isBad ? '#ff7b72' : (isWarn ? '#d29922' : resolveColor(w.color, '#3fb950'));
          el.style.background = '#07090d';
          el.style.borderLeft = '4px solid ' + stCol;
          el.innerHTML =
            '<div class="w-head" style="border-bottom:1px solid #21262d;padding-bottom:4px;">' +
              '<span class="w-title" style="font-size:' + titleFs + 'px;color:#8b949e;flex:1;min-width:0;">' + safeLbl + '</span>' +
              '<div style="display:flex;align-items:center;gap:4px;">' + staleBadgeHtml(bind) + '<span class="w-sub" style="font-size:10px;color:#38bdf8;font-family:monospace;">' + escHtml(bind ? formatTagRef(bind) : 'STATUS') + '</span></div>' +
            '</div>' +
            '<div style="flex:1;margin:4px 0;padding:0 10px;border-radius:5px;background:' + stCol + '18;border:1px solid ' + stCol + '66;display:flex;align-items:center;justify-content:center;gap:8px;overflow:hidden;min-height:0;">' +
              '<span style="width:9px;height:9px;border-radius:999px;background:' + stCol + ';box-shadow:0 0 8px ' + stCol + ';flex-shrink:0;"></span>' +
              '<span style="font-weight:900;font-size:' + Math.max(13, valFs - 2) + 'px;color:' + stCol + ';letter-spacing:0.05em;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;">' + escHtml(sTxt || '--') + (safeUnit ? ' ' + safeUnit : '') + '</span>' +
            '</div>';
        } else if (wt === 'job_table' || wt === 'custom_job_table' || wt === 'table') {
          const borderCol = resolveColor(w.color, '#38bdf8');
          const showCtrl = (w.show_controls !== false && w.show_controls !== 0 && w.show_controls !== '0');
          const scanEn = (w.barcode_scan !== false && w.barcode_scan !== 0 && w.barcode_scan !== '0');
          const qItems = Array.isArray(_queueData.items) ? _queueData.items : [];
          const jobCode = _queueData.job_code || (qItems.length ? 'BATCH' : 'EMPTY');
          const unitSuffix = w.unit ? (' ' + escHtml(w.unit)) : '';
          const wid = String(w.id || 'job_table');
          const draftVal = _queueBarcodeDraft[wid] !== undefined ? _queueBarcodeDraft[wid] : '';

          el.style.background = '#090d14';
          el.style.border = '2px solid ' + borderCol;
          el.style.padding = '8px';
          el.style.display = 'flex';
          el.style.flexDirection = 'column';
          el.style.gap = '6px';
          el.style.overflow = 'hidden';

          const rowsHtml = qItems.length === 0
            ? '<div style="padding:18px 10px;text-align:center;color:#8b949e;font-family:monospace;font-size:12px;">Queue empty — scan barcode (e.g. JOB-101) or load via /api/queue/load</div>'
            : qItems.map((qr, idx) => {
                const st = String(qr.status || 'PENDING').toUpperCase();
                const isAct = (st === 'ACTIVE');
                const isDone = (st === 'DONE');
                const rowBg = isAct ? 'rgba(56,189,248,0.20)' : (isDone ? 'rgba(63,185,80,0.07)' : (idx % 2 === 1 ? 'rgba(255,255,255,0.02)' : 'transparent'));
                const borderL = isAct ? '4px solid #38bdf8' : '4px solid transparent';
                const txtDec = isDone ? 'line-through' : 'none';
                const partCol = isAct ? '#ffffff' : (isDone ? '#6e7681' : '#e6edf3');
                const posStr = Number(qr.target_pos || 0).toFixed(6).replace(/\.?0+$/, '') + unitSuffix;
                const badgeBg = isAct ? 'rgba(56,189,248,0.28)' : (isDone ? 'rgba(63,185,80,0.22)' : '#161b22');
                const badgeBd = isAct ? '#38bdf8' : (isDone ? '#3fb950' : '#30363d');
                const badgeFg = isAct ? '#79c0ff' : (isDone ? '#3fb950' : '#8b949e');
                return '<div data-qrow-id="' + Number(qr.id) + '" style="display:grid;grid-template-columns:34px minmax(80px,1fr) 92px 68px 78px;align-items:center;gap:6px;padding:7px 8px;background:' + rowBg + ';border-left:' + borderL + ';border-bottom:1px solid #1c2533;cursor:pointer;min-height:36px;font-family:monospace;font-size:12px;">' +
                  '<span style="color:#8b949e;font-weight:700;">' + Number(qr.seq_order || (idx + 1)) + '</span>' +
                  '<span style="color:' + partCol + ';font-weight:' + (isAct ? '800' : '600') + ';text-decoration:' + txtDec + ';overflow:hidden;text-overflow:ellipsis;white-space:nowrap;font-family:sans-serif;">' + escHtml(qr.part_name) + '</span>' +
                  '<span style="text-align:right;color:' + (isDone ? '#6e7681' : '#79c0ff') + ';font-weight:800;text-decoration:' + txtDec + ';">' + posStr + '</span>' +
                  '<span style="text-align:center;color:' + (isAct ? '#f0b429' : '#c9d1d9') + ';font-weight:800;">' + Number(qr.qty_done || 0) + '/' + Number(qr.qty_req || 1) + '</span>' +
                  '<span style="text-align:right;"><span style="display:inline-block;padding:2px 6px;border-radius:4px;background:' + badgeBg + ';border:1px solid ' + badgeBd + ';color:' + badgeFg + ';font-size:10px;font-weight:900;">' + escHtml(st) + '</span></span>' +
                '</div>';
              }).join('');

          const scanBarHtml = scanEn
            ? '<div style="display:flex;align-items:center;gap:6px;flex-shrink:0;">' +
                '<input data-queue-barcode="' + escHtml(wid) + '" value="' + escHtml(draftVal) + '" placeholder="▮▯ Scan barcode or type preset (e.g. JOB-101) + Enter..." style="flex:1;min-width:0;height:30px;padding:0 8px;border-radius:5px;border:1px solid #30363d;background:#070a10;color:#79c0ff;font-family:monospace;font-size:11.5px;font-weight:700;outline:none;" />' +
                '<button data-qact="scan" style="height:30px;padding:0 10px;border-radius:5px;border:1px solid #38bdf8;background:#0c2d48;color:#79c0ff;font-weight:800;font-size:11px;cursor:pointer;flex-shrink:0;">SCAN</button>' +
              '</div>'
            : '';

          const actTargetStr = Number(_queueData.target_pos || 0).toFixed(6).replace(/\.?0+$/, '') + unitSuffix;
          const footerHtml = showCtrl
            ? '<div style="display:flex;align-items:center;justify-content:space-between;gap:6px;flex-shrink:0;padding-top:2px;">' +
                '<div style="padding:5px 8px;border-radius:5px;background:#0d131d;border:1px solid #243247;font-family:monospace;font-size:11.5px;font-weight:800;color:#79c0ff;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;">TARGET: <span style="color:#ffffff;">' + actTargetStr + '</span></div>' +
                '<div style="display:flex;align-items:center;gap:6px;flex-shrink:0;">' +
                  '<button data-qact="complete" style="min-height:34px;padding:0 14px;border-radius:6px;border:1px solid #3fb950;background:#238636;color:#ffffff;font-weight:900;font-size:12px;letter-spacing:0.04em;cursor:pointer;box-shadow:0 2px 8px rgba(35,134,54,0.45);">✓ COMPLETE CUT</button>' +
                  '<button data-qact="next" style="min-height:34px;padding:0 10px;border-radius:6px;border:1px solid #3b4b66;background:#1b2432;color:#79c0ff;font-weight:900;font-size:11.5px;cursor:pointer;">NEXT ▶</button>' +
                  '<button data-qact="clear_done" title="Clear DONE rows" style="min-height:34px;padding:0 8px;border-radius:6px;border:1px solid #30363d;background:#121720;color:#8b949e;font-weight:800;font-size:11px;cursor:pointer;">CLR</button>' +
                '</div>' +
              '</div>'
            : '';

          const addOpen = Boolean(_queueAddOpen[wid]);
          const qDraft = _queueAddDraft[wid] || { job_code: jobCode !== 'NONE' ? jobCode : 'JOB-101', part_name: '', target_pos: '12.0625', qty_req: '2' };
          const addPopoverHtml = addOpen
            ? '<div data-queue-add-box="1" style="padding:7px 8px;border-radius:6px;background:#0c131f;border:1px solid #38bdf8;display:flex;flex-direction:column;gap:6px;flex-shrink:0;">' +
                '<div style="display:grid;grid-template-columns:96px minmax(90px,1fr) 92px 60px;gap:5px;">' +
                  '<input data-qadd="job_code" value="' + escHtml(qDraft.job_code) + '" placeholder="JOB-101" autocomplete="off" spellcheck="false" style="height:28px;padding:0 6px;border-radius:4px;border:1px solid #30363d;background:#070a10;color:#f0b429;font-family:monospace;font-size:11px;font-weight:700;" />' +
                  '<input data-qadd="part_name" value="' + escHtml(qDraft.part_name) + '" placeholder="Part Name (e.g. Upright)" autocomplete="off" spellcheck="false" style="height:28px;padding:0 6px;border-radius:4px;border:1px solid #30363d;background:#070a10;color:#e6edf3;font-size:11px;font-weight:600;" />' +
                  '<input data-qadd="target_pos" type="number" step="0.0001" value="' + escHtml(qDraft.target_pos) + '" placeholder="12.0625" autocomplete="off" style="height:28px;padding:0 6px;border-radius:4px;border:1px solid #30363d;background:#070a10;color:#79c0ff;font-family:monospace;font-size:11px;font-weight:700;" />' +
                  '<input data-qadd="qty_req" type="number" min="1" step="1" value="' + escHtml(qDraft.qty_req) + '" placeholder="Qty" autocomplete="off" style="height:28px;padding:0 6px;border-radius:4px;border:1px solid #30363d;background:#070a10;color:#e6edf3;font-family:monospace;font-size:11px;font-weight:700;" />' +
                '</div>' +
                '<div style="display:flex;align-items:center;justify-content:space-between;gap:6px;">' +
                  '<button data-qact="load_sample" style="height:26px;padding:0 8px;border-radius:4px;border:1px solid #d29922;background:rgba(210,153,34,0.16);color:#f0b429;font-weight:800;font-size:10.5px;cursor:pointer;">Load Sample Cut-List</button>' +
                  '<div style="display:flex;align-items:center;gap:5px;">' +
                    '<button data-qact="append_cut" style="height:26px;padding:0 9px;border-radius:4px;border:1px solid #3fb950;background:#238636;color:#ffffff;font-weight:800;font-size:10.5px;cursor:pointer;">+ Append Cut</button>' +
                    '<button data-qact="save_preset" style="height:26px;padding:0 9px;border-radius:4px;border:1px solid #38bdf8;background:#0c2d48;color:#79c0ff;font-weight:800;font-size:10.5px;cursor:pointer;">Save Preset</button>' +
                  '</div>' +
                '</div>' +
              '</div>'
            : '';

          el.innerHTML =
            '<div style="display:flex;align-items:center;justify-content:space-between;gap:8px;padding:4px 8px;border-radius:6px;background:#111824;border:1px solid #243247;flex-shrink:0;">' +
              '<div style="display:flex;align-items:center;gap:7px;min-width:0;">' +
                '<span style="width:8px;height:8px;border-radius:999px;background:#3fb950;box-shadow:0 0 6px #3fb950;flex-shrink:0;"></span>' +
                '<span class="w-title" style="font-size:' + titleFs + 'px;color:#e6edf3;">' + escHtml(lbl) + '</span>' +
              '</div>' +
              '<div style="display:flex;align-items:center;gap:6px;flex-shrink:0;font-family:monospace;font-size:10.5px;">' +
                '<button data-qact="toggle_add" style="padding:2px 7px;border-radius:4px;border:1px solid #38bdf8;background:' + (addOpen ? '#0c2d48' : '#0d131d') + ';color:#79c0ff;font-weight:800;font-size:10px;cursor:pointer;">+ Add Cut / Preset</button>' +
                '<span style="padding:1px 6px;border-radius:4px;background:rgba(210,153,34,0.16);border:1px solid rgba(210,153,34,0.45);color:#f0b429;font-weight:800;">' + escHtml(jobCode) + '</span>' +
                '<span style="color:#8b949e;font-weight:700;">' + Number(_queueData.summary?.done || 0) + '/' + Number(_queueData.summary?.total || qItems.length) + '</span>' +
              '</div>' +
            '</div>' +
            addPopoverHtml +
            scanBarHtml +
            '<div style="display:grid;grid-template-columns:34px minmax(80px,1fr) 92px 68px 78px;gap:6px;padding:5px 8px;background:#131b26;border:1px solid #283548;border-radius:5px 5px 0 0;font-family:monospace;font-size:10.5px;font-weight:900;color:#8b949e;text-transform:uppercase;flex-shrink:0;">' +
              '<span>#</span><span>Part</span><span style="text-align:right;">Target</span><span style="text-align:center;">Qty</span><span style="text-align:right;">Status</span>' +
            '</div>' +
            '<div data-queue-scroll="' + escHtml(wid) + '" style="flex:1;min-height:0;overflow-y:auto;background:#070a10;border:1px solid #1c2533;border-top:none;border-radius:0 0 5px 5px;margin-top:-6px;">' +
              rowsHtml +
            '</div>' +
            footerHtml;

          const scDiv = el.querySelector('[data-queue-scroll]');
          if (scDiv && _queueScrollTop[wid] !== undefined) {
            scDiv.scrollTop = _queueScrollTop[wid];
          }
          if (scDiv) {
            scDiv.addEventListener('scroll', () => { _queueScrollTop[wid] = scDiv.scrollTop; });
          }

          el.querySelectorAll('[data-qrow-id]').forEach(rowEl => {
            rowEl.onclick = (ev) => {
              ev.stopPropagation();
              const rid = Number(rowEl.getAttribute('data-qrow-id') || 0);
              if (rid > 0) queueApiPost('/api/queue/select', { id: rid });
            };
          });

          const bcInp = el.querySelector('[data-queue-barcode]');
          if (bcInp) {
            bcInp.onclick = (ev) => ev.stopPropagation();
            bcInp.oninput = () => { _queueBarcodeDraft[wid] = bcInp.value; };
            bcInp.onkeydown = (ev) => {
              if (ev.key === 'Enter') {
                ev.preventDefault();
                ev.stopPropagation();
                const code = bcInp.value.trim();
                if (code) {
                  _queueBarcodeDraft[wid] = '';
                  bcInp.value = '';
                  queueApiPost('/api/queue/scan', { barcode: code }, '▮▯ Loaded: ' + code);
                }
              }
            };
          }

          el.querySelectorAll('[data-qadd]').forEach(inp => {
            inp.onclick = (ev) => ev.stopPropagation();
            inp.oninput = () => {
              if (!_queueAddDraft[wid]) _queueAddDraft[wid] = { job_code: 'JOB-101', part_name: '', target_pos: '12.0625', qty_req: '2' };
              _queueAddDraft[wid][inp.getAttribute('data-qadd')] = inp.value;
            };
          });

          el.querySelectorAll('[data-qact]').forEach(btn => {
            btn.onclick = async (ev) => {
              ev.stopPropagation();
              const act = btn.getAttribute('data-qact');
              if (act === 'toggle_add') {
                _queueAddOpen[wid] = !_queueAddOpen[wid];
                renderStage(true);
              } else if (act === 'load_sample') {
                _queueAddOpen[wid] = false;
                await queueApiPost('/api/queue/sample', {}, 'Loaded sample fractional cut-list');
              } else if (act === 'append_cut' || act === 'save_preset') {
                const dr = _queueAddDraft[wid] || { job_code: 'JOB-101', part_name: 'Cut Part', target_pos: '12.0625', qty_req: '1' };
                const jc = String(dr.job_code || 'JOB-101').trim() || 'JOB-101';
                const pn = String(dr.part_name || '').trim() || 'Cut Part';
                const tp = Number(dr.target_pos);
                const qr = Math.max(1, parseInt(dr.qty_req, 10) || 1);
                if (!Number.isFinite(tp)) { showToast('Enter a valid target position', '#f85149'); return; }
                const isPreset = (act === 'save_preset');
                await queueApiPost('/api/queue/load', {
                  job_code: jc,
                  title: jc + ' Cut-List',
                  replace: isPreset,
                  save_preset: isPreset,
                  items: [{ part_name: pn, target_pos: tp, qty_req: qr }]
                }, isPreset ? ('Saved & loaded preset ' + jc) : ('Added ' + pn + ' @ ' + tp));
              } else if (act === 'scan' && bcInp) {
                const code = bcInp.value.trim();
                if (code) {
                  _queueBarcodeDraft[wid] = '';
                  bcInp.value = '';
                  await queueApiPost('/api/queue/scan', { barcode: code }, '▮▯ Loaded: ' + code);
                }
              } else if (act === 'complete') {
                const d = await queueApiPost('/api/queue/complete', { delta: 1 }, '✓ Cut recorded');
                if (d && w.target_block) mech.call(w.target_block);
              } else if (act === 'next') {
                await queueApiPost('/api/queue/next', {});
              } else if (act === 'clear_done') {
                await queueApiPost('/api/queue/clear', { mode: 'done' }, 'Cleared completed rows');
              }
            };
          });
        } else {
          // Digital Readout Card (custom_readout, gui_readout, fallback)
          const subTxt = w.sub_label_text || ((w.sub_label_mode || 'PCT') !== 'HIDE' ? getSubLabelText(w, pct, numV) : '');
          el.style.background = '#07090d';
          el.style.borderLeft = '4px solid ' + effCol;
          el.innerHTML =
            '<div class="w-head" style="border-bottom:1px solid #21262d;padding-bottom:4px;">' +
              '<span class="w-title" style="font-size:' + titleFs + 'px;color:#8b949e;flex:1;min-width:0;">' + safeLbl + '</span>' +
              '<div style="display:flex;align-items:center;gap:4px;max-width:55%;flex-shrink:0;">' + staleBadgeHtml(bind) + '<span class="w-sub" style="font-size:10px;color:#38bdf8;font-family:monospace;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;">' + escHtml(bind ? formatTagRef(bind) : 'TELEMETRY') + '</span></div>' +
            '</div>' +
            '<div style="flex:1;margin:4px 0;padding:0 8px;border-radius:4px;background:#06090e;border:1px solid #21262d;box-shadow:inset 0 2px 6px rgba(0,0,0,0.85);display:flex;align-items:center;justify-content:center;overflow:hidden;min-height:0;">' +
              '<span style="font-weight:900;font-size:' + valFs + 'px;color:' + effCol + ';text-shadow:0 0 10px ' + effCol + '66;white-space:nowrap;">' + safeDisp + (safeUnit ? ' ' + safeUnit : '') + '</span>' +
            '</div>' +
            '<div style="display:flex;justify-content:space-between;align-items:center;font-size:' + Math.min(12, Math.max(8, subFs - 1)) + 'px;color:#8b949e;">' +
              '<span>' + escHtml(subTxt) + '</span>' +
              '<span style="color:#79c0ff;">' + safeUnit + '</span>' +
            '</div>';
        }
        widgetsLayer.appendChild(el);
      });
      if (focusBarcodeWid) {
        const nextInp = widgetsLayer.querySelector('[data-queue-barcode="' + focusBarcodeWid.replace(/\\/g, '\\\\').replace(/"/g, '\\"') + '"]');
        if (nextInp) {
          nextInp.focus();
          try {
            if (focusSelStart !== null) nextInp.setSelectionRange(focusSelStart, focusSelEnd);
          } catch (e) {}
        }
      }
    }

    document.addEventListener('click', () => {
      if (_openDropdownId) {
        _openDropdownId = '';
        renderStage(true);
      }
    });
    window.addEventListener('resize', applyAutoScale);
    renderTabs();
    renderStage(true);
    fetchQueueState();
    mech.onUpdate((g, state) => {
      if (state) {
        if (state.hmi_cfg && typeof state.hmi_cfg === 'object' && Array.isArray(state.hmi_cfg.widgets)) {
          HMI_CFG = state.hmi_cfg;
          renderTabs();
        } else {
          if (state.hmi_orientation) HMI_CFG.orientation = state.hmi_orientation;
          if (state.hmi_rotation !== undefined) HMI_CFG.rotation = state.hmi_rotation;
        }
        if (state.queue_rev !== undefined && Number(state.queue_rev) !== _queueRev) {
          fetchQueueState();
        }
      }
      if (Array.isArray(HMI_CFG.widgets)) {
        HMI_CFG.widgets.forEach(w => {
          const wt = String((w && w.type) || '').toLowerCase();
          if (wt === 'custom_sparkline' || wt === 'sparkline') {
            const b = getReadGlobal(w);
            const wid = w.id || b || 'spark';
            const rv = b ? mech.get(b, null) : null;
            if (rv !== null && rv !== undefined && !isNaN(Number(rv))) {
              if (!Array.isArray(_sparkHistory[wid])) _sparkHistory[wid] = [];
              const maxLen = Math.max(8, Math.min(240, Number(w.history_len || 60)));
              _sparkHistory[wid].push(Number(rv));
              if (_sparkHistory[wid].length > maxLen) _sparkHistory[wid].shift();
            }
          }
        });
      }
      renderStage(false);
      const st = document.getElementById('hmi-live-status');
      if (st) {
        const busRaw = mech.get('MOTION.ECAT.BusUp', null);
        const ecatUp = Boolean((state && state.ecat_bus_up) || busRaw === true || busRaw === 1 || String(busRaw).toLowerCase() === 'true' || String(busRaw) === '1');
        if (ecatUp) {
          const wAct = (state && state.ecat_wkc_actual !== undefined) ? state.ecat_wkc_actual : (mech.get('MOTION.ECAT.WkcActual', 0) ?? 0);
          const wExp = (state && state.ecat_wkc_expected !== undefined) ? state.ecat_wkc_expected : (mech.get('MOTION.ECAT.WkcExpected', 0) ?? 0);
          st.style.color = '#3fb950';
          st.textContent = '● IO: ECAT | WKC ' + wAct + '/' + wExp + ' | LIVE';
        } else if (state && state.io_mode && state.io_mode !== 'SIM') {
          st.style.color = '#3fb950';
          st.textContent = '● IO: ' + state.io_mode + ' | LIVE';
        } else {
          st.style.color = '#58a6ff';
          st.textContent = '● IO: SIM | TICKS #' + ((state && state.tick_count !== undefined) ? state.tick_count : (g.loop_ticks ?? 0)) + ' | LIVE';
        }
      }
    });
  </script>
</body>
</html>`;
}

string renderCustomHtmlApp() {
    ensureWebappMutex();
    string rawHtml, rawCss, rawJs;
    synchronized (g_webapp_mutex) {
        rawHtml = g_webapp.html_code;
        rawCss = g_webapp.css_code;
        rawJs = g_webapp.js_code;
    }
    string html = rawHtml.strip().length ? rawHtml : defaultCustomHtmlTemplate();
    if (rawCss.strip().length > 0 && html.indexOf("style.css") < 0 && html.indexOf("styles.css") < 0) {
        if (html.indexOf("</head>") >= 0) {
            html = html.replace("</head>", `<link rel="stylesheet" href="/app/style.css">` ~ "\n</head>");
        } else {
            html = `<link rel="stylesheet" href="/app/style.css">` ~ "\n" ~ html;
        }
    }
    if (html.indexOf("/_mech/bridge.js") < 0) {
        if (html.indexOf(`<script src="/app/app.js"></script>`) >= 0) {
            html = html.replace(`<script src="/app/app.js"></script>`, `<script src="/_mech/bridge.js"></script>` ~ "\n" ~ `<script src="/app/app.js"></script>`);
        } else if (html.indexOf(`<script src="/app.js"></script>`) >= 0) {
            html = html.replace(`<script src="/app.js"></script>`, `<script src="/_mech/bridge.js"></script>` ~ "\n" ~ `<script src="/app.js"></script>`);
        } else if (html.indexOf("</body>") >= 0) {
            html = html.replace("</body>", `<script src="/_mech/bridge.js"></script>` ~ "\n</body>");
        } else {
            html ~= "\n" ~ `<script src="/_mech/bridge.js"></script>`;
        }
    }
    if (rawJs.strip().length > 0 && html.indexOf("app.js") < 0) {
        if (html.indexOf("</body>") >= 0) {
            html = html.replace("</body>", `<script src="/app/app.js"></script>` ~ "\n</body>");
        } else {
            html ~= "\n" ~ `<script src="/app/app.js"></script>`;
        }
    }
    return html;
}

string renderActiveWebPortalHtml(string requestedScreen = "") {
    ensureWebappMutex();
    string mode;
    synchronized (g_webapp_mutex) {
        mode = g_webapp.serve_mode;
    }
    if (mode.toUpper() == "CUSTOM_HTML_APP") {
        return renderCustomHtmlApp();
    }
    return renderCanvasWebHmiHtml(requestedScreen);
}

JSONValue buildWebAppStatusJson() {
    ensureWebappMutex();
    WebAppConfig wc;
    synchronized (g_webapp_mutex) {
        wc = g_webapp;
    }
    JSONValue o = parseJSON("{}");
    o["app_id"] = JSONValue(wc.app_id);
    o["title"] = JSONValue(wc.title);
    o["port"] = JSONValue(wc.port);
    o["enabled"] = JSONValue(wc.enabled);
    o["running"] = JSONValue(wc.enabled);
    o["serve_mode"] = JSONValue(wc.serve_mode);
    o["auth_mode"] = JSONValue(wc.auth_mode);
    o["poll_ms"] = JSONValue(wc.poll_ms);
    o["active_tab"] = JSONValue(wc.active_tab);
    o["html_code"] = JSONValue(wc.html_code);
    o["css_code"] = JSONValue(wc.css_code);
    o["js_code"] = JSONValue(wc.js_code);
    o["files_json"] = JSONValue(wc.files_json);
    o["request_count"] = JSONValue(cast(long)wc.request_count);
    o["last_client_ip"] = JSONValue(wc.last_client_ip);
    o["updated_at"] = JSONValue(wc.updated_at);
    return o;
}
