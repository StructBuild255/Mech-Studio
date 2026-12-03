window.MechModGps = {
    gpsLive() {
      if (this.state && this.state.gps && this.state.gps.live) {
        return this.state.gps.live;
      }
      return {
        lat: 0.0,
        lon: 0.0,
        alt_ft: 0.0,
        speed_mph: 0.0,
        heading: 0.0,
        sats: 0,
        fix: 'SIM',
        updated_at: 'LIVE'
      };
    },

    gpsGeofences() {
      return (this.state && this.state.gps && Array.isArray(this.state.gps.geofences))
        ? this.state.gps.geofences
        : [];
    },

    gpsHeadingCardinal(deg) {
      const d = ((Number(deg) || 0) % 360 + 360) % 360;
      const dirs = ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW'];
      return dirs[Math.round(d / 45) % 8];
    },

    syncGpsFormFromState() {
      if (this.state && this.state.gps && this.state.gps.config) {
        Object.assign(this.gpsForm, this.state.gps.config);
      }
    },

    async setGpsProviderMode(mode) {
      this.gpsForm.mode = mode;
      await this.saveGpsConfig();
    },

    async saveGpsConfig() {
      const res = await this.apiPost('/api/gps/config', this.gpsForm);
      if (res && res.ok) {
        this.gpsStatusMsg = `GNSS Provider saved (${this.gpsForm.mode})`;
      } else if (res && res.error) {
        this.showToast(res.error, 'error');
      }
    },

    async stepGpsSimulator(payload = {}) {
      const res = await this.apiPost('/api/gps/sim_step', payload);
      if (res && res.ok) {
        if (res.live) {
          this.gpsForm.sim_lat = res.live.lat;
          this.gpsForm.sim_lon = res.live.lon;
          this.gpsForm.sim_heading = res.live.heading;
          this.gpsForm.sim_speed_mph = res.live.speed_mph;
          this.gpsForm.sim_alt_ft = res.live.alt_ft;
        }
        if (Array.isArray(res.triggered) && res.triggered.length > 0) {
          const ev = res.triggered[0];
          this.gpsStatusMsg = `GEOFENCE ${ev.event}: '${ev.fence_name}' -> executed block '${ev.block}'`;
        } else if (res.live) {
          this.gpsStatusMsg = `Sim stepped to (${Number(res.live.lat).toFixed(5)}, ${Number(res.live.lon).toFixed(5)})`;
        }
      }
      return res;
    },

    openNewGeofenceModal() {
      const lv = this.gpsLive();
      this.geofenceForm = {
        id: null,
        name: 'site_perimeter_' + (this.gpsGeofences().length + 1),
        center_lat: Number((Number(lv.lat || 0.0) + 0.0020).toFixed(6)),
        center_lon: Number(Number(lv.lon || 0.0).toFixed(6)),
        radius: 500,
        unit: 'ft',
        on_enter_block: (this.state.blocks && this.state.blocks[0]) ? this.state.blocks[0].name : 'thermostat_ctrl',
        on_exit_block: 'NONE',
        enabled: true
      };
      this.geofenceModalOpen = true;
    },

    editGeofenceModal(f) {
      if (!f) return;
      this.geofenceForm = {
        id: f.id,
        name: f.name,
        center_lat: f.center_lat,
        center_lon: f.center_lon,
        radius: f.radius,
        unit: f.unit || 'ft',
        on_enter_block: f.on_enter_block || 'NONE',
        on_exit_block: f.on_exit_block || 'NONE',
        enabled: f.enabled !== undefined ? Boolean(f.enabled) : true
      };
      this.geofenceModalOpen = true;
    },

    async saveGeofence() {
      const res = await this.apiPost('/api/gps/geofence/save', this.geofenceForm);
      if (!res.ok) return this.showToast(res.error || 'Failed to save geofence.', 'error');
      this.geofenceModalOpen = false;
      this.gpsStatusMsg = `Saved Geofence '${this.geofenceForm.name}'`;
    },

    deleteGeofence(f) {
      if (!f) return;
      this.askConfirm(`Delete Geofence '${f.name}'?`, async () => {
        const res = await this.apiPost('/api/gps/geofence/delete', { id: f.id });
        if (!res.ok && res.error) this.showToast(res.error, 'error');
      });
    }
};
