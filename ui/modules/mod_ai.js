window.MechModAi = {
  aiStoreSearch: '',
  aiStoreCat: 'ALL',
  aiBusyMap: {},
  aiPullBusy: false,
  aiPullMsg: '',
  selAiEngine: 'OLLAMA_LLM',
  aiDispatchBusy: false,
  aiLastTrace: null,
  aiRawJsonOpen: false,

  aiCatalog: [
    {
      id: 'OLLAMA_LLM',
      name: 'ollama (Local Edge LLM Daemon & Tool-Call Dispatcher)',
      pip: 'ollama',
      daemon: 'ollama',
      port: 11434,
      cat: 'LLM DISPATCH',
      type: 'daemon',
      title: 'Ollama Local LLM Server',
      desc: 'Local Large Language Model daemon on port 11434. Runs Llama 3.2, Qwen-Coder, Mistral with automated Edge AI block tool calling and zero cloud dependency.',
      howItWorks: 'Runs local LLMs with zero cloud dependency. In Mech Studio, it inspects live g.* globals and autonomously invokes Typed Dlang Function Blocks.',
      presets: ['llama3.2', 'qwen2.5-coder:7b', 'deepseek-r1:8b', 'mistral'],
      endpoint: 'http://127.0.0.1:11434',
      importCode: 'ai.ask("alert_dispatcher", prompt)',
      installLabel: 'Pull Ollama Model'
    },
    {
      id: 'LDC2_ML',
      name: 'ldc2 (Native Dlang Isolation Forest & DSP Anomaly Engine)',
      pip: 'ldc2',
      mod: 'mech_sdk',
      cat: 'NATIVE ML & DSP',
      type: 'native',
      title: 'Native Dlang Isolation Forest & DSP Engine',
      desc: 'Zero-GC native Dlang Isolation Forest (ml.trainIsolationForest / ml.isolationScore), Rolling Array DSP (arr.rms, arr.crestFactor), and Lookup Interpolation (lut.interp).',
      howItWorks: 'Compiled directly into mech_studio_server and /dev/shm/mech_build/mech_sdk.d via ldc2 -O3 -release.',
      presets: ['numTrees=100,sampleSize=256'],
      importCode: 'ml.isolationScore("heater_df", ["in_f": g.temp_f])',
      installLabel: 'Verify ldc2'
    },
    {
      id: 'SQLITE3_WAL',
      name: 'sqlite3 (Embedded WAL Feature Store & DataFrame Persistence)',
      pip: 'sqlite3',
      mod: 'etc.c.sqlite3',
      cat: 'NATIVE ML & DSP',
      type: 'native',
      title: 'SQLite3 WAL Feature Store & Historian',
      desc: 'High-concurrency SQLite3 WAL storage engine backing RETAINED DataFrames, Isolation Forest model weights, and local_historian.sqlite time-series batches.',
      howItWorks: 'Persists RETAINED DataFrames and trained Isolation Forest trees with zero SD-card wear during volatile scan ticks.',
      presets: ['PRAGMA journal_mode=WAL;'],
      importCode: 'df.push("heater_df", ["in_f": g.temp_f, "out_f": g.wx_f]);',
      installLabel: 'Verify sqlite3'
    },
    {
      id: 'VOSK_STT',
      name: 'vosk / espeak-ng (Offline Voice Command & Audio Annunciator)',
      pip: 'vosk',
      mod: 'vosk',
      cat: 'VOICE & AUDIO',
      type: 'native',
      title: 'Vosk Offline Voice STT & ALSA Audio',
      desc: 'Zero-internet speech-to-text recognition and ALSA audio annunciator for operator tablets and shop-floor Edge AI voice triggers.',
      howItWorks: 'Offline speech recognition engine using lightweight acoustic models for voice-controlled PLC block execution.',
      presets: ['vosk-model-small-en-us-0.15'],
      importCode: 'ai.ask("voice_stt", "status")',
      installLabel: 'Verify vosk'
    },
    {
      id: 'CAN_UTILS',
      name: 'candump / can-utils (Linux SocketCAN & J1939 Bus Analyzer)',
      pip: 'candump',
      mod: 'can0',
      cat: 'HARDWARE TOOLS',
      type: 'native',
      title: 'SocketCAN & J1939 Bus Utilities',
      desc: 'Kernel PF_CAN / SOCK_RAW SocketCAN diagnostics (candump, cansend, ip link can0) paired with native can0.send() and can0.read() in mech_sdk.d.',
      howItWorks: 'Provides bare-metal CAN 2.0B / J1939 frame capture and injection alongside real-time Dlang Function Blocks.',
      presets: ['can0 @ 250000 bps'],
      importCode: 'CanFrame f = can0.read();',
      installLabel: 'Verify can-utils'
    },
    {
      id: 'I2C_TOOLS',
      name: 'i2c-tools (Linux SMBus & AD5593R Silicon Backplane Utilities)',
      pip: 'i2c-tools',
      mod: 'hal_io',
      cat: 'HARDWARE TOOLS',
      type: 'native',
      title: 'Linux I2C / SMBus Silicon Diagnostics',
      desc: 'Hardware I2C bus inspection (i2cdetect, i2cget, i2cset) for Dell Edge Gateway 3001 AD5593R (0x10) and industrial sensor buses.',
      howItWorks: 'Verifies physical I2C slave addresses and registers alongside the 50 Hz TwinCAT backplane process image.',
      presets: ['/dev/i2c-2 @ 0x10'],
      importCode: 'double v = analogRead(0);',
      installLabel: 'Verify i2c-tools'
    }
  ],

  getAiEngineStatus(engId) {
    const statuses = this.state.ai_engine_statuses || {};
    const st = statuses[engId];
    return st || { installed: true, daemon_running: true, badge: 'READY (NATIVE)', status_text: 'Native Dlang / Linux binary active', version: 'LDC2' };
  },

  isAiEngineInstalled(item) {
    const st = this.getAiEngineStatus(item.id);
    return Boolean(st.installed || st.daemon_running);
  },

  filteredAiEngines() {
    const q = (this.aiStoreSearch || '').toLowerCase().trim();
    return (this.aiCatalog || []).filter(item => {
      if (this.aiStoreCat === 'INSTALLED' && !this.isAiEngineInstalled(item)) return false;
      if (this.aiStoreCat === 'VOICE & AUDIO' && item.cat !== 'VOICE & AUDIO') return false;
      if (this.aiStoreCat === 'LLM DISPATCH' && item.cat !== 'LLM DISPATCH') return false;
      if (this.aiStoreCat === 'NATIVE ML & HAL' && item.cat !== 'NATIVE ML' && item.cat !== 'HAL & BUS' && item.cat !== 'DATA & WAL') return false;
      if (!q) return true;
      return (
        item.id.toLowerCase().includes(q) ||
        (item.name || '').toLowerCase().includes(q) ||
        (item.pip || '').toLowerCase().includes(q) ||
        (item.mod || '').toLowerCase().includes(q) ||
        (item.title || '').toLowerCase().includes(q) ||
        (item.desc || '').toLowerCase().includes(q) ||
        (item.howItWorks || '').toLowerCase().includes(q) ||
        (item.presets || []).some(p => p.toLowerCase().includes(q))
      );
    });
  },

  getProfileHealth(m) {
    if (!m) return { badge: 'CONFIGURED', level: 'ok', text: 'Profile initialized' };
    const etype = m.engine_type || 'OLLAMA_LLM';
    const st = this.getAiEngineStatus(etype);
    if (!st || !this.state.ai_engine_statuses) {
      return m.health || { badge: 'READY (NATIVE)', level: 'ok', text: 'Native Dlang / Edge AI runtime active' };
    }

    if (etype === 'OLLAMA_LLM') {
      if (!st.installed && !st.daemon_running) {
        if (!st.binary_found) {
          return { badge: 'ENGINE NOT INSTALLED', level: 'err', text: 'Ollama binary not found on host' };
        }
        return { badge: 'DAEMON OFFLINE', level: 'err', text: 'Ollama daemon offline on port 11434 (Run: ollama serve)' };
      }
      const mid = (m.model_id || '').trim();
      const lms = st.local_models || [];
      if (mid && lms.length && !lms.includes(mid)) {
        const matched = lms.some(x => x === mid || x.startsWith(mid + ':'));
        if (!matched) {
          return { badge: 'MODEL NOT PULLED', level: 'warn', text: `Model '${mid}' not pulled in Ollama` };
        }
      }
      return { badge: 'READY / ONLINE', level: 'ok', text: 'Ollama daemon online (Port 11434)' };
    }

    if (etype === 'LDC2_ML' || etype === 'IFOREST_ML' || etype === 'SQLITE3_WAL' || etype === 'CAN_UTILS' || etype === 'I2C_TOOLS') {
      if (!st.installed) {
        return { badge: 'BINARY NOT FOUND', level: 'warn', text: st.status_text || 'System binary not detected' };
      }
      return { badge: st.badge || `READY (${st.version || 'NATIVE'})`, level: 'ok', text: st.status_text || 'Native Dlang / Linux binary active' };
    }

    if (etype === 'VOSK_STT') {
      if (!st.installed) {
        return { badge: 'BINARY NOT FOUND', level: 'warn', text: 'vosk / alsa-utils not installed on host' };
      }
      return { badge: st.badge || `READY (${st.version || 'ALSA'})`, level: 'ok', text: st.status_text || 'Offline speech & ALSA capture ready' };
    }

    if (etype === 'CLOUD_LLM' || etype === 'GEMINI_API' || etype === 'OPENAI_API') {
      const key = (m.api_key || '').trim();
      if (!key && !st.has_cloud_key) {
        return { badge: 'NO API KEY', level: 'warn', text: 'Requires API Key in profile or system' };
      }
      return { badge: 'READY / ONLINE', level: 'ok', text: 'Cloud API bridge configured' };
    }

    return m.health || { badge: st.badge || 'READY', level: 'ok', text: st.status_text || 'Profile configured' };
  },

  async installAiPkg(item) {
    this.aiBusyMap[item.id] = 'INSTALLING...';
    try {
      const res = await this.apiPost('/api/ai/pull', {
        action: 'install',
        engine_type: item.id,
        pip_pkg: item.pip
      });
      if (res.ok) {
        if (res.statuses) this.state.ai_engine_statuses = res.statuses;
        await this.refreshStudioState();
        this.aiPullMsg = res.message || `Successfully installed ${item.name}`;
      } else {
        this.showToast('Install Error: ' + (res.error || 'Failed'), 'error');
      }
    } catch (err) {
      this.showToast('Install Error: ' + err.message, 'error');
    } finally {
      delete this.aiBusyMap[item.id];
    }
  },

  uninstallAiPkg(item) {
    this.askConfirm(`Uninstall AI runtime '${item.name || item.id}'?`, async () => {
      this.aiBusyMap[item.id] = 'REMOVING...';
      try {
        const res = await this.apiPost('/api/ai/pull', {
          action: 'uninstall',
          engine_type: item.id,
          pip_pkg: item.pip
        });
        if (res.ok) {
          if (res.statuses) this.state.ai_engine_statuses = res.statuses;
          await this.refreshStudioState();
          this.aiPullMsg = res.message || `Successfully uninstalled ${item.name}`;
        } else {
          this.showToast('Uninstall Error: ' + (res.error || 'Failed'), 'error');
        }
      } catch (err) {
        this.showToast('Uninstall Error: ' + err.message, 'error');
      } finally {
        delete this.aiBusyMap[item.id];
      }
    });
  },

  async checkAiEngine(item) {
    this.aiBusyMap[item.id] = 'CHECKING...';
    try {
      const res = await this.apiPost('/api/ai/pull', {
        action: 'check',
        engine_type: item.id
      });
      if (res.ok && res.statuses) {
        this.state.ai_engine_statuses = res.statuses;
      }
    } catch (e) {
      console.warn('Check AI Engine failed:', e);
    } finally {
      delete this.aiBusyMap[item.id];
    }
  },

  async refreshAiStatuses() {
    this.aiPullBusy = true;
    this.aiPullMsg = 'Checking 100% real installation & daemon statuses...';
    try {
      const res = await this.apiPost('/api/ai/pull', { action: 'check' });
      if (res.ok && res.statuses) {
        this.state.ai_engine_statuses = res.statuses;
        this.aiPullMsg = 'Engine statuses updated.';
      }
    } finally {
      this.aiPullBusy = false;
    }
  },

  async pullOllamaModel(item, modelId) {
    const mid = (modelId || item._pullModel || 'llama3.2').trim();
    if (!mid) return this.showToast('Enter model name to pull in Ollama.', 'error');
    this.aiBusyMap[item.id] = 'PULLING...';
    try {
      const res = await this.apiPost('/api/ai/pull', {
        action: 'install',
        engine_type: 'OLLAMA_LLM',
        model_id: mid,
        endpoint: item.endpoint || 'http://127.0.0.1:11434'
      });
      if (res.ok) {
        if (res.statuses) this.state.ai_engine_statuses = res.statuses;
        await this.refreshStudioState();
        this.showToast(res.message || `Successfully pulled model '${mid}'`, 'green');
      } else {
        this.showToast('Ollama Pull Error: ' + (res.error || 'Failed'), 'error');
      }
    } finally {
      delete this.aiBusyMap[item.id];
    }
  },

  aiEngineIconSvg(item) {
    const id = (item.id || item.pip || '').toUpperCase();
    if (id.includes('VOSK') || id.includes('AUDIO') || id.includes('SOUND')) {
      return '<svg class="w-6 h-6 text-gh-purple" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9"><path d="M12 2a3 3 0 0 0-3 3v7a3 3 0 0 0 6 0V5a3 3 0 0 0-3-3z"/><path d="M19 10v2a7 7 0 0 1-14 0v-2"/><line x1="12" y1="19" x2="12" y2="23"/><line x1="8" y1="23" x2="16" y2="23"/></svg>';
    }
    if (id.includes('TTS') || id.includes('PYTTSX') || id.includes('ESPEAK')) {
      return '<svg class="w-6 h-6 text-gh-green" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9"><polygon points="11 5 6 9 2 9 2 15 6 15 11 19 11 5"/><path d="M15.54 8.46a5 5 0 0 1 0 7.07"/><path d="M19.07 4.93a10 10 0 0 1 0 14.14"/></svg>';
    }
    if (id.includes('OLLAMA')) {
      return '<svg class="w-6 h-6 text-gh-purple" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="3" y="4" width="18" height="14" rx="3"/><path d="M7 9h.01M17 9h.01M9 14h6M9 2v2M15 2v2M8 18v3M16 18v3"/></svg>';
    }
    if (id.includes('CLOUD') || id.includes('OPENAI') || id.includes('REQUESTS')) {
      return '<svg class="w-6 h-6 text-gh-cyan" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M18 10h-1.26A8 8 0 1 0 9 20h9a5 5 0 0 0 0-10z"/></svg>';
    }
    return '<svg class="w-6 h-6 text-gh-text" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><circle cx="6" cy="6" r="2.5"/><circle cx="6" cy="18" r="2.5"/><circle cx="18" cy="12" r="2.5"/><line x1="8.2" y1="7.2" x2="15.8" y2="10.8"/><line x1="8.2" y1="16.8" x2="15.8" y2="13.2"/><line x1="6" y1="8.5" x2="6" y2="15.5"/></svg>';
  },

  selectAi(m) {
    this.selAi = m.name;
    this.selAiEngine = m.engine_type || 'OLLAMA_LLM';
    this.aiForm = {
      name: m.name, original_name: m.name, engine_type: m.engine_type || 'OLLAMA_LLM',
      endpoint: m.endpoint || 'http://127.0.0.1:11434', model_id: m.model_id || 'llama3.2',
      api_key: m.api_key || '', system_prompt: m.system_prompt || '',
      tool_family: m.tool_family || 'NONE', watch_globals: m.watch_globals || '',
      output_global: m.output_global || 'NONE', last_output: m.last_output || '',
      sample_count: m.sample_count || 0
    };
  },

  newAi() {
    this.selAi = '';
    this.aiSubView = 'config';
    this.aiForm = { name: '', original_name: '', engine_type: 'OLLAMA_LLM', endpoint: 'http://127.0.0.1:11434', model_id: 'llama3.2', api_key: '', system_prompt: 'You are an industrial AI agent inside Mech Studio.', tool_family: 'ALL', watch_globals: 'temp_f,target_temp_f,humidity,pressure_inhg,heater_active,heater_mode,fault_msg', output_global: 'fault_msg', last_output: '', sample_count: 0 };
  },

  async saveAi() {
    if (!this.aiForm.name) return this.showToast('Enter an AI Model ID.', 'error');
    const res = await this.apiPost('/api/ai/save', this.aiForm);
    if (res.ok) {
      this.selAi = this.aiForm.name.toLowerCase();
      this.aiForm.original_name = this.selAi;
    } else if (res.error) this.showToast(res.error, 'error');
  },

  getAiSandboxTools() {
    return Array.isArray(this.state && this.state.ai_tools) ? this.state.ai_tools : [];
  },

  async refreshAiSandboxTools() {
    try {
      const fam = (this.aiForm && this.aiForm.tool_family && this.aiForm.tool_family !== 'NONE') ? this.aiForm.tool_family : 'ALL';
      const r = await fetch(`/api/ai/tools?family=${encodeURIComponent(fam)}`, { headers: this.authHeaders() });
      const data = await r.json();
      if (data && data.ok && Array.isArray(data.tools)) {
        this.state.ai_tools = data.tools;
      }
    } catch (e) {
      console.warn('refreshAiSandboxTools failed:', e);
    }
  },

  async dispatchAiToolCommand(customPrompt) {
    if (customPrompt !== undefined && customPrompt !== null) {
      this.aiTestPrompt = customPrompt;
    }
    const profileId = (this.selAi || (this.aiForm && this.aiForm.name) || 'alert_dispatcher').trim();
    const promptTxt = (this.aiTestPrompt || '').trim();
    if (!promptTxt) return this.showToast('Enter a voice or text command to dispatch.', 'error');
    this.aiDispatchBusy = true;
    this.aiSandboxResult = `Dispatching Edge AI command via ai.${profileId}...`;
    try {
      const res = await this.apiPost('/api/ai/dispatch', {
        profile_id: profileId,
        prompt: promptTxt,
        execute_tools: true
      });
      if (res && res.ok) {
        this.aiLastTrace = res;
        this.aiSandboxResult = JSON.stringify(res, null, 2);
        await this.refreshAiSandboxTools();
        if (typeof this.showToast === 'function') {
          this.showToast(`Executed ${res.tool_count || 0} tool call(s) in ${res.latency_ms} ms`, 'green');
        }
      } else {
        this.aiSandboxResult = JSON.stringify(res || { ok: false, error: 'Dispatch failed' }, null, 2);
      }
    } catch (e) {
      this.aiSandboxResult = 'Dispatch Error: ' + e.message;
    } finally {
      this.aiDispatchBusy = false;
    }
  },

  async runAiSandbox(mode) {
    if (mode === 'agent' || mode === 'dispatch') {
      return await this.dispatchAiToolCommand();
    }
    const targetName = this.selAi || (this.aiForm && this.aiForm.name) || 'alert_dispatcher';
    this.aiSandboxResult = 'Running ' + mode.toUpperCase() + ' on ai.' + targetName + '...';
    let feats = null;
    try { feats = JSON.parse(this.aiTestFeatures); } catch (e) {}
    const res = await this.apiPost('/api/ai/run', { name: targetName, mode: mode, prompt: this.aiTestPrompt, features: feats });
    if (res && res.result && res.result.tool_calls) {
      this.aiLastTrace = res.result;
    }
    this.aiSandboxResult = JSON.stringify(res, null, 2);
  }
};
