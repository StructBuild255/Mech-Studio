window.MechModProposals = {
  proposalsModalOpen: false,
  proposalsLoading: false,
  agentProposals: [],
  selectedProposal: null,
  proposalsStandstillReady: true,
  proposalsLastBackupPath: '',

  isGovernorAdmin() {
    return Boolean(this.currentUser && this.currentUser.role === 'ADMIN');
  },

  pendingProposalsCount() {
    return Number((this.state && this.state.pending_proposals_count) || 0);
  },

  async openProposalsModal() {
    this.proposalsModalOpen = true;
    await this.refreshAgentProposals();
  },

  async refreshAgentProposals(keepId = '') {
    if (!this.isGovernorAdmin()) return;
    this.proposalsLoading = true;
    try {
      const r = await this.apiGet('/api/agent/proposals');
      if (r && r.ok) {
        this.agentProposals = Array.isArray(r.proposals) ? r.proposals : [];
        this.proposalsStandstillReady = Boolean(r.standstill_ready);
        this.proposalsLastBackupPath = r.last_backup_path || '';
        const targetId = keepId || (this.selectedProposal && this.selectedProposal.proposal_id) ||
          (this.agentProposals.length > 0 ? this.agentProposals[0].proposal_id : '');
        if (targetId) {
          await this.selectAgentProposal(targetId);
        } else {
          this.selectedProposal = null;
        }
      }
    } catch (e) {
    } finally {
      this.proposalsLoading = false;
    }
  },

  async selectAgentProposal(propId) {
    if (!propId || !this.isGovernorAdmin()) return;
    try {
      const r = await this.apiGet(`/api/agent/proposals/${encodeURIComponent(propId)}`);
      if (r && r.ok) {
        this.selectedProposal = r;
      }
    } catch (e) {}
  },

  proposalStatusBadgeClass(status) {
    switch (status) {
      case 'VERIFIED_AWAITING_APPROVAL':
        return 'bg-emerald-500/15 border border-emerald-500/40 text-gh-green';
      case 'APPROVED_DEPLOYED':
        return 'bg-blue-500/15 border border-blue-500/40 text-gh-cyan';
      case 'REJECTED_UNSAFE':
      case 'REJECTED':
      case 'REJECTED_BY_ADMIN':
        return 'bg-red-500/15 border border-red-500/40 text-gh-coral';
      case 'ROLLED_BACK':
        return 'bg-amber-500/15 border border-amber-500/40 text-gh-amber';
      default:
        return 'bg-gh-canvas border border-gh-border text-gh-muted';
    }
  },

  diffLineClass(line) {
    if (!line) return 'text-gh-muted';
    if (line.startsWith('+++') || line.startsWith('---') || line.startsWith('@@')) {
      return 'bg-blue-500/10 text-gh-cyan font-bold';
    }
    if (line.startsWith('+')) {
      return 'bg-emerald-500/10 text-gh-green';
    }
    if (line.startsWith('-')) {
      return 'bg-red-500/10 text-gh-coral';
    }
    return 'text-gh-muted';
  },

  approveAgentProposal(prop) {
    if (!prop || !prop.proposal_id) return;
    this.askConfirm(
      `Deploy verified proposal '${prop.title}' (${prop.proposal_id})? A byte-exact SQLite .bak snapshot will be captured automatically before applying the atomic transaction.`,
      async () => {
        const r = await this.apiPost(`/api/agent/proposals/${encodeURIComponent(prop.proposal_id)}/approve`, {});
        if (r && r.ok) {
          this.showToast(`Deployed ${prop.proposal_id} (schema_gen=${r.new_schema_gen}, .bak saved)`, 'green');
          await this.refreshAgentProposals(prop.proposal_id);
        } else {
          this.showToast((r && r.error) || 'Failed to approve proposal', 'coral');
        }
      },
      'APPROVE & DEPLOY AGENT PROPOSAL (.bak)',
      'APPROVE (.bak)'
    );
  },

  rejectAgentProposal(prop) {
    if (!prop || !prop.proposal_id) return;
    this.askConfirm(
      `Reject proposal '${prop.title}' (${prop.proposal_id}) without modifying live controller state?`,
      async () => {
        const r = await this.apiPost(`/api/agent/proposals/${encodeURIComponent(prop.proposal_id)}/reject`, { reason: 'Rejected in Studio UI' });
        if (r && r.ok) {
          this.showToast(`Rejected ${prop.proposal_id}`, 'amber');
          await this.refreshAgentProposals(prop.proposal_id);
        } else {
          this.showToast((r && r.error) || 'Failed to reject proposal', 'coral');
        }
      },
      'REJECT AGENT PROPOSAL',
      'REJECT'
    );
  },

  rollbackLastAgentProposal(propId = '') {
    this.askConfirm(
      'Atomically restore the cartridge from the pre-deploy SQLite .bak snapshot and re-hydrate all globals, blocks, axes, and interlocks?',
      async () => {
        const payload = propId ? { proposal_id: propId } : {};
        const r = await this.apiPost('/api/agent/rollback', payload);
        if (r && r.ok) {
          this.showToast(`Rolled back cartridge to .bak (schema_gen=${r.new_schema_gen})`, 'amber');
          await this.refreshAgentProposals(propId);
        } else {
          this.showToast((r && r.error) || 'Rollback failed', 'coral');
        }
      },
      'ATOMIC CARTRIDGE ROLLBACK (.bak)',
      'ROLLBACK'
    );
  }
};
