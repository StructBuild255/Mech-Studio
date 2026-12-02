// ============================================================================
// Mech-Studio 1.4.0 — MechScope 8-Channel 1 kHz Lock-Free Oscilloscope
// High-Contrast HTML5 <canvas> Renderer with Triggering & Measurement Cursors
// 100% Offline Vanilla JS / Alpine Mixin — Zero External Dependencies
// ============================================================================

window.MechModScope = {
  scopeLoaded: false,
  scopeArmed: true,
  scopeStateCode: 2, // 0=IDLE, 1=PREFILL, 2=ARMED, 3=POSTFILL, 4=CAPTURED
  scopeTrigMode: 'FREE_RUN', // 'FREE_RUN' | 'NORMAL' | 'SINGLE'
  scopeTrigEdge: 'RISING',   // 'RISING' | 'FALLING' | 'ABOVE' | 'BELOW' | 'ON_FAULT'
  scopeTrigChan: 0,
  scopeTrigLevel: 0.5,
  scopePreTrigPct: 50,
  scopeDecimate: 1,
  scopeTimebaseMsPerDiv: 20, // 1, 2, 5, 10, 20, 50, 100 ms/div (10 horizontal divs)
  scopeAutoScaleY: true,
  scopeManualYMin: -10,
  scopeManualYMax: 100,

  scopeChannels: [
    { idx: 0, enabled: true,  tag: '', color: '#38bdf8', samples: [], lastVal: 0 },
    { idx: 1, enabled: false, tag: '', color: '#4ade80', samples: [], lastVal: 0 },
    { idx: 2, enabled: false, tag: '', color: '#fbbf24', samples: [], lastVal: 0 },
    { idx: 3, enabled: false, tag: '', color: '#f87171', samples: [], lastVal: 0 },
    { idx: 4, enabled: false, tag: '', color: '#c084fc', samples: [], lastVal: 0 },
    { idx: 5, enabled: false, tag: '', color: '#fb923c', samples: [], lastVal: 0 },
    { idx: 6, enabled: false, tag: '', color: '#2dd4bf', samples: [], lastVal: 0 },
    { idx: 7, enabled: false, tag: '', color: '#f472b6', samples: [], lastVal: 0 }
  ],

  scopePickDefaultChannel0Tag() {
    const tags = typeof this.cpAllAvailableTags === 'function' ? this.cpAllAvailableTags() : [];
    if (tags.includes('MOTION.AXIS0.ActualPos')) return 'MOTION.AXIS0.ActualPos';
    const axActual = tags.find(t => t.startsWith('AXIS.') && t.endsWith('.ActualPos'));
    if (axActual) return axActual;
    if (tags.includes('MOTION.ECAT.Heartbeat')) return 'MOTION.ECAT.Heartbeat';
    if (tags.includes('SYSTEM.plc_ready')) return 'SYSTEM.plc_ready';
    return tags[0] || 'SYSTEM.plc_ready';
  },

  scopeDtMs: 1.0,
  scopeSampleRateHz: 1000,
  scopeTotalSamples: 0,
  scopeWindowSamples: 0,
  scopeTrigOffsetIdx: -1,

  // Hover & Locked Dual Cursors (normalized X/Y in plot box 0..1)
  scopeHoverNormX: -1,
  scopeHoverNormY: -1,
  scopeCursorA: null, // { normX, normY }
  scopeCursorB: null, // { normX, normY }
  scopeNextCursorSlot: 'A',

  scopePollTimer: null,
  scopeResizeObs: null,

  onEnterScopeTab() {
    this.initScopeCanvasObserver();
    if (!this.scopeLoaded) {
      this.loadScopeConfigAndSnapshot();
    } else {
      this.requestScopeDraw();
    }
    this.startScopePolling();
  },

  onLeaveScopeTab() {
    this.stopScopePolling();
  },

  initScopeCanvasObserver() {
    setTimeout(() => {
      const wrap = document.getElementById('mechscope-canvas-wrap');
      if (wrap && !this.scopeResizeObs && typeof ResizeObserver !== 'undefined') {
        this.scopeResizeObs = new ResizeObserver(() => this.requestScopeDraw());
        this.scopeResizeObs.observe(wrap);
      }
      this.requestScopeDraw();
    }, 30);
  },

  startScopePolling() {
    this.stopScopePolling();
    this.scopePollTimer = setInterval(() => {
      if (document.hidden || this.activeTab !== 'scope') return;
      this.fetchScopeSnapshot();
    }, 180);
  },

  stopScopePolling() {
    if (this.scopePollTimer) {
      clearInterval(this.scopePollTimer);
      this.scopePollTimer = null;
    }
  },

  scopeStateBadge() {
    switch (Number(this.scopeStateCode)) {
      case 1: return { text: 'PREFILLING', cls: 'bg-amber-500/20 border-amber-500/50 text-gh-amber' };
      case 2: return { text: 'ARMED / WAITING', cls: 'bg-emerald-500/20 border-emerald-500/50 text-gh-green' };
      case 3: return { text: 'POST-TRIGGER', cls: 'bg-cyan-500/20 border-cyan-500/50 text-gh-cyan' };
      case 4: return { text: 'CAPTURED', cls: 'bg-purple-500/25 border-purple-400 text-gh-purple' };
      default: return { text: 'IDLE', cls: 'bg-gray-800 border-gray-700 text-gh-muted' };
    }
  },

  async loadScopeConfigAndSnapshot() {
    try {
      const headers = {};
      if (this.authToken) headers['Authorization'] = `Bearer ${this.authToken}`;
      const r = await fetch('/api/scope/config', { headers });
      if (r.ok) {
        const d = await r.json();
        if (d && d.ok) {
          this.scopeArmed = Boolean(d.armed);
          this.scopeStateCode = Number(d.state || 0);
          const mMap = ['FREE_RUN', 'NORMAL', 'SINGLE'];
          const eMap = ['RISING', 'FALLING', 'ABOVE', 'BELOW', 'ON_FAULT'];
          this.scopeTrigMode = mMap[Number(d.trigger_mode || 0)] || 'FREE_RUN';
          this.scopeTrigEdge = eMap[Number(d.trigger_edge || 0)] || 'RISING';
          this.scopeTrigChan = Number(d.trigger_chan || 0);
          this.scopeTrigLevel = Number(d.trigger_level || 0);
          this.scopePreTrigPct = Number(d.pre_trigger_pct || 50);
          this.scopeDecimate = Number(d.decimate || 1);
          if (Array.isArray(d.channels)) {
            const cleaned = d.channels.map(t => String(t || '').trim());
            const anyConfigured = cleaned.some(t => t.length > 0);
            if (anyConfigured) {
              // Guard against legacy 8x duplicate SYSTEM.plc_ready bindings: keep CH0 and leave duplicates unassigned
              const allIdenticalPlcReady = cleaned.length === 8 && cleaned.every(t => t === 'SYSTEM.plc_ready');
              cleaned.forEach((clean, i) => {
                if (i < this.scopeChannels.length) {
                  const tag = (allIdenticalPlcReady && i > 0) ? '' : clean;
                  this.scopeChannels[i].tag = tag;
                  this.scopeChannels[i].enabled = tag.length > 0;
                }
              });
            } else {
              const ch0 = this.scopePickDefaultChannel0Tag();
              this.scopeChannels.forEach((ch, i) => {
                ch.tag = i === 0 ? ch0 : '';
                ch.enabled = i === 0 && ch0.length > 0;
              });
              await this.applyScopeConfig(true);
            }
          }
          this.scopeLoaded = true;
        }
      }
      await this.fetchScopeSnapshot();
    } catch (_) {}
  },

  async applyScopeConfig(armOverride = null) {
    const channels = this.scopeChannels.map(ch => (ch.enabled && ch.tag.trim()) ? ch.tag.trim() : '');
    const payload = {
      trigger_mode: this.scopeTrigMode,
      trigger_edge: this.scopeTrigEdge,
      trigger_chan: Number(this.scopeTrigChan || 0),
      trigger_level: Number(this.scopeTrigLevel || 0),
      pre_trigger_pct: Number(this.scopePreTrigPct || 50),
      decimate: Number(this.scopeDecimate || 1),
      channels
    };
    if (armOverride !== null) {
      payload.armed = Boolean(armOverride);
    }
    const r = await this.apiPost('/api/scope/config', payload);
    if (r && r.ok) {
      this.scopeArmed = Boolean(r.armed);
      this.scopeStateCode = Number(r.state || 0);
      await this.fetchScopeSnapshot();
    } else if (r && r.error) {
      this.showToast(r.error, 'coral');
    }
  },

  scopeSyncToken: '',

  async armOrStopScope(wantArm, forceTrig = false) {
    this.scopeSyncToken = '';
    await this.applyScopeConfig(wantArm);
    const r = await this.apiPost('/api/scope/arm', { armed: Boolean(wantArm), force_trigger: Boolean(forceTrig) });
    if (r && r.ok) {
      this.scopeArmed = Boolean(r.armed);
      this.scopeStateCode = Number(r.state || 0);
      await this.fetchScopeSnapshot();
    }
  },

  async fetchScopeSnapshot() {
    try {
      const headers = { 'X-Requested-With': 'XMLHttpRequest' };
      if (this.authToken) headers['Authorization'] = `Bearer ${this.authToken}`;
      const qs = this.scopeSyncToken
        ? `/api/scope/snapshot?max_points=4096&since_token=${encodeURIComponent(this.scopeSyncToken)}`
        : '/api/scope/snapshot?max_points=4096';
      const r = await fetch(qs, { headers });
      if (!r.ok) return;
      const d = await r.json();
      if (!d || !d.ok) return;

      this.scopeStateCode = Number(d.state || 0);
      this.scopeArmed = Boolean(d.armed);
      if (typeof d.sync_token === 'string' && d.sync_token.length > 0) {
        this.scopeSyncToken = d.sync_token;
      }
      if (d.unchanged === true) {
        return;
      }
      this.scopeDtMs = Number(d.dt_ms || 1.0);
      this.scopeSampleRateHz = Number(d.sample_rate_hz || 1000);
      this.scopeTotalSamples = Number(d.sample_count || 0);
      this.scopeWindowSamples = Number(d.window_samples || 0);
      this.scopeTrigOffsetIdx = Number(d.trig_offset_idx ?? -1);

      if (Array.isArray(d.waveforms)) {
        d.waveforms.forEach(w => {
          const idx = Number(w.channel);
          if (idx >= 0 && idx < this.scopeChannels.length) {
            const arr = Array.isArray(w.samples) ? w.samples : [];
            this.scopeChannels[idx].samples = arr;
            if (arr.length > 0) {
              this.scopeChannels[idx].lastVal = Number(arr[arr.length - 1]);
            }
          }
        });
      }
      this.requestScopeDraw();
    } catch (_) {}
  },

  requestScopeDraw() {
    if (typeof requestAnimationFrame === 'function') {
      requestAnimationFrame(() => this.drawMechScopeCanvas());
    }
  },

  scopeComputeYBounds() {
    if (!this.scopeAutoScaleY) {
      const lo = Number(this.scopeManualYMin);
      const hi = Number(this.scopeManualYMax);
      return (hi > lo) ? { minY: lo, maxY: hi } : { minY: -1, maxY: 10 };
    }
    let minY = Infinity;
    let maxY = -Infinity;
    this.scopeChannels.forEach(ch => {
      if (!ch.enabled || !ch.samples || !ch.samples.length) return;
      for (let i = 0; i < ch.samples.length; i++) {
        const v = ch.samples[i];
        if (v < minY) minY = v;
        if (v > maxY) maxY = v;
      }
    });
    if (!Number.isFinite(minY) || !Number.isFinite(maxY)) {
      return { minY: -1, maxY: 10 };
    }
    if (Math.abs(maxY - minY) < 1e-6) {
      return { minY: minY - 1.0, maxY: maxY + 1.0 };
    }
    const pad = (maxY - minY) * 0.12;
    return { minY: minY - pad, maxY: maxY + pad };
  },

  onScopeCanvasMove(ev) {
    const canvas = document.getElementById('mechscope-canvas');
    if (!canvas) return;
    const rect = canvas.getBoundingClientRect();
    const padL = 58, padR = 18, padT = 18, padB = 28;
    const plotW = Math.max(10, rect.width - padL - padR);
    const plotH = Math.max(10, rect.height - padT - padB);
    const x = ev.clientX - rect.left - padL;
    const y = ev.clientY - rect.top - padT;
    if (x < 0 || x > plotW || y < 0 || y > plotH) {
      this.scopeHoverNormX = -1;
      this.scopeHoverNormY = -1;
    } else {
      this.scopeHoverNormX = x / plotW;
      this.scopeHoverNormY = y / plotH;
    }
    this.requestScopeDraw();
  },

  onScopeCanvasClick(ev) {
    this.onScopeCanvasMove(ev);
    if (this.scopeHoverNormX < 0) return;
    const pt = { normX: this.scopeHoverNormX, normY: this.scopeHoverNormY };
    if (this.scopeNextCursorSlot === 'A') {
      this.scopeCursorA = pt;
      this.scopeNextCursorSlot = 'B';
    } else {
      this.scopeCursorB = pt;
      this.scopeNextCursorSlot = 'A';
    }
    this.requestScopeDraw();
  },

  clearScopeCursors() {
    this.scopeCursorA = null;
    this.scopeCursorB = null;
    this.scopeNextCursorSlot = 'A';
    this.requestScopeDraw();
  },

  scopeCursorReadoutText() {
    const spanMs = Number(this.scopeTimebaseMsPerDiv || 20) * 10.0;
    const { minY, maxY } = this.scopeComputeYBounds();
    const yAt = (ny) => maxY - ny * (maxY - minY);
    if (this.scopeCursorA && this.scopeCursorB) {
      const dt = (this.scopeCursorB.normX - this.scopeCursorA.normX) * spanMs;
      const dy = yAt(this.scopeCursorB.normY) - yAt(this.scopeCursorA.normY);
      const hz = Math.abs(dt) > 0.001 ? (1000.0 / Math.abs(dt)).toFixed(1) : '∞';
      return `Δt = ${dt.toFixed(2)} ms (${hz} Hz)  •  ΔY = ${dy.toFixed(4)}`;
    }
    if (this.scopeHoverNormX >= 0) {
      const tMs = this.scopeHoverNormX * spanMs;
      const yv = yAt(this.scopeHoverNormY);
      return `Cursor t = ${tMs.toFixed(2)} ms  •  Y = ${yv.toFixed(4)}  (Click canvas to drop A/B Δ cursors)`;
    }
    return 'Hover waveform to inspect • Click to drop Cursor A & Cursor B (Δt ms / ΔY)';
  },

  drawMechScopeCanvas() {
    const canvas = document.getElementById('mechscope-canvas');
    const wrap = document.getElementById('mechscope-canvas-wrap');
    if (!canvas || !wrap) return;
    const cssW = Math.max(320, wrap.clientWidth);
    const cssH = Math.max(240, wrap.clientHeight);
    const dpr = window.devicePixelRatio || 1;
    if (canvas.width !== Math.floor(cssW * dpr) || canvas.height !== Math.floor(cssH * dpr)) {
      canvas.width = Math.floor(cssW * dpr);
      canvas.height = Math.floor(cssH * dpr);
    }

    const ctx = canvas.getContext('2d');
    if (!ctx) return;
    ctx.save();
    ctx.scale(dpr, dpr);

    // High-contrast dark scope background
    ctx.fillStyle = '#04070c';
    ctx.fillRect(0, 0, cssW, cssH);

    const padL = 58, padR = 18, padT = 18, padB = 28;
    const plotW = Math.max(20, cssW - padL - padR);
    const plotH = Math.max(20, cssH - padT - padB);

    // 10 x 8 Graticule Grid
    const divsX = 10;
    const divsY = 8;
    ctx.lineWidth = 1;
    for (let gx = 0; gx <= divsX; gx++) {
      const x = padL + (plotW * gx) / divsX;
      ctx.strokeStyle = gx === 5 ? '#1e293b' : '#0f172a';
      ctx.beginPath();
      ctx.moveTo(x, padT);
      ctx.lineTo(x, padT + plotH);
      ctx.stroke();
    }
    const { minY, maxY } = this.scopeComputeYBounds();
    ctx.font = 'bold 10px "JetBrains Mono", Consolas, monospace';
    ctx.textAlign = 'right';
    ctx.textBaseline = 'middle';
    for (let gy = 0; gy <= divsY; gy++) {
      const y = padT + (plotH * gy) / divsY;
      ctx.strokeStyle = gy === 4 ? '#1e293b' : '#0f172a';
      ctx.beginPath();
      ctx.moveTo(padL, y);
      ctx.lineTo(padL + plotW, y);
      ctx.stroke();

      const yVal = maxY - (gy / divsY) * (maxY - minY);
      ctx.fillStyle = '#64748b';
      ctx.fillText(Math.abs(yVal) >= 100 ? yVal.toFixed(1) : yVal.toFixed(2), padL - 6, y);
    }

    // Plot border
    ctx.strokeStyle = '#334155';
    ctx.strokeRect(padL, padT, plotW, plotH);

    // Timebase window calculation
    const spanMs = Number(this.scopeTimebaseMsPerDiv || 20) * divsX;
    const dtMs = Math.max(0.1, Number(this.scopeDtMs || 1.0));
    const visSamples = Math.max(2, Math.min(4096, Math.round(spanMs / dtMs)));

    // Trigger Level horizontal dashed line
    if (this.scopeTrigEdge !== 'ON_FAULT') {
      const tl = Number(this.scopeTrigLevel || 0);
      if (tl >= minY && tl <= maxY) {
        const ty = padT + ((maxY - tl) / (maxY - minY)) * plotH;
        ctx.save();
        ctx.setLineDash([5, 4]);
        ctx.strokeStyle = 'rgba(251, 191, 36, 0.55)';
        ctx.beginPath();
        ctx.moveTo(padL, ty);
        ctx.lineTo(padL + plotW, ty);
        ctx.stroke();
        ctx.fillStyle = '#fbbf24';
        ctx.textAlign = 'left';
        ctx.fillText(`TRIG ${tl}`, padL + 6, Math.max(padT + 8, ty - 7));
        ctx.restore();
      }
    }

    // Clip to plot area & render enabled channels
    ctx.save();
    ctx.beginPath();
    ctx.rect(padL, padT, plotW, plotH);
    ctx.clip();

    let trigScreenX = -1;

    this.scopeChannels.forEach(ch => {
      if (!ch.enabled || !ch.samples || ch.samples.length < 2) return;
      const total = ch.samples.length;
      let startIdx = Math.max(0, total - visSamples);
      if (this.scopeTrigOffsetIdx >= 0 && this.scopeStateCode === 4) {
        const preCount = Math.round((visSamples * Number(this.scopePreTrigPct || 50)) / 100);
        startIdx = Math.max(0, Math.min(Math.max(0, total - visSamples), this.scopeTrigOffsetIdx - preCount));
      }
      const endIdx = Math.min(total, startIdx + visSamples);
      const count = endIdx - startIdx;
      if (count < 2) return;

      if (this.scopeTrigOffsetIdx >= startIdx && this.scopeTrigOffsetIdx < endIdx) {
        trigScreenX = padL + ((this.scopeTrigOffsetIdx - startIdx) / (visSamples - 1)) * plotW;
      }

      ctx.strokeStyle = ch.color;
      ctx.lineWidth = 1.8;
      ctx.beginPath();
      for (let i = 0; i < count; i++) {
        const v = ch.samples[startIdx + i];
        const px = padL + (i / (visSamples - 1)) * plotW;
        const py = padT + ((maxY - v) / (maxY - minY)) * plotH;
        if (i === 0) ctx.moveTo(px, py);
        else ctx.lineTo(px, py);
      }
      ctx.stroke();
    });

    // Vertical Trigger T=0 marker
    if (trigScreenX >= padL && trigScreenX <= padL + plotW) {
      ctx.save();
      ctx.setLineDash([4, 3]);
      ctx.strokeStyle = '#f43f5e';
      ctx.lineWidth = 1.4;
      ctx.beginPath();
      ctx.moveTo(trigScreenX, padT);
      ctx.lineTo(trigScreenX, padT + plotH);
      ctx.stroke();
      ctx.fillStyle = '#f43f5e';
      ctx.textAlign = 'center';
      ctx.fillText('T=0', trigScreenX, padT + 10);
      ctx.restore();
    }

    // Locked Measurement Cursors A & B + Live Hover Hairline
    const drawCursor = (pt, col, label) => {
      if (!pt) return;
      const cx = padL + pt.normX * plotW;
      const cy = padT + pt.normY * plotH;
      ctx.save();
      ctx.strokeStyle = col;
      ctx.lineWidth = 1.2;
      ctx.setLineDash([3, 3]);
      ctx.beginPath();
      ctx.moveTo(cx, padT);
      ctx.lineTo(cx, padT + plotH);
      ctx.moveTo(padL, cy);
      ctx.lineTo(padL + plotW, cy);
      ctx.stroke();
      ctx.setLineDash([]);
      ctx.fillStyle = col;
      ctx.fillText(label, cx + 10, padT + 12);
      ctx.restore();
    };
    drawCursor(this.scopeCursorA, '#38bdf8', 'A');
    drawCursor(this.scopeCursorB, '#c084fc', 'B');
    if (this.scopeHoverNormX >= 0) {
      drawCursor({ normX: this.scopeHoverNormX, normY: this.scopeHoverNormY }, 'rgba(226,232,240,0.35)', '');
    }

    ctx.restore();

    // Bottom X-axis timebase labels
    ctx.fillStyle = '#64748b';
    ctx.textAlign = 'center';
    ctx.textBaseline = 'top';
    for (let gx = 0; gx <= divsX; gx += 2) {
      const x = padL + (plotW * gx) / divsX;
      const tVal = (gx * Number(this.scopeTimebaseMsPerDiv || 20)).toFixed(0);
      ctx.fillText(`${tVal}ms`, x, padT + plotH + 6);
    }

    ctx.restore();
  }
};
