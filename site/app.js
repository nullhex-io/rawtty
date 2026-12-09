(() => {
  const foldableFrame = document.getElementById('foldable-frame');
  const foldableShell = foldableFrame?.querySelector('.foldable-shell');
  const liveStage = document.getElementById('live-stage');
  const panelChat = document.getElementById('panel-chat');
  const panelVt = document.getElementById('panel-vt');
  const modeTabs = document.querySelectorAll('.seg-tab');
  const inlinePills = document.querySelectorAll('[data-mode-switch]');

  function setMode(mode) {
    modeTabs.forEach((btn) => {
      const active = btn.dataset.mode === mode;
      btn.classList.toggle('active', active);
      btn.setAttribute('aria-selected', String(active));
    });
    if (mode === 'live') {
      foldableFrame?.classList.add('hidden');
      liveStage?.classList.remove('hidden');
      return;
    }
    liveStage?.classList.add('hidden');
    foldableFrame?.classList.remove('hidden');
    const isVt = mode === 'vt';
    panelChat?.classList.toggle('hidden', isVt);
    panelVt?.classList.toggle('hidden', !isVt);
    inlinePills.forEach((p) => {
      p.classList.toggle('active', p.dataset.modeSwitch === mode);
    });
  }

  modeTabs.forEach((btn) => {
    btn.addEventListener('click', () => setMode(btn.dataset.mode));
  });
  inlinePills.forEach((btn) => {
    btn.addEventListener('click', () => setMode(btn.dataset.modeSwitch));
  });

  // Live theme switcher
  const themeDots = document.querySelectorAll('.theme-dot');
  themeDots.forEach((dot) => {
    dot.addEventListener('click', () => {
      const theme = dot.dataset.theme || 'midnight';
      foldableFrame?.setAttribute('data-theme', theme);
      themeDots.forEach((d) => d.classList.toggle('active', d === dot));
    });
  });

  // Collapsible sidebar via Duo rail Hide / List button
  const railHideBtn = document.getElementById('rail-hide-btn');
  railHideBtn?.addEventListener('click', () => {
    const collapsed = foldableShell?.classList.toggle('sidebar-collapsed');
    const icon = railHideBtn.querySelector('span');
    const label = railHideBtn.querySelector('small');
    if (icon) icon.textContent = collapsed ? '»' : '«';
    if (label) label.textContent = collapsed ? 'List' : 'Hide';
  });

  // Session switcher
  const sessionData = {
    rawtty: { name: 'claude-core', dot: 'amber' },
    workstation: { name: 'agy-vt', dot: 'green' },
    'claude-api': { name: 'codex-push', dot: 'cyan' },
    codex: { name: 'shell', dot: 'green' },
  };
  const paneName = document.getElementById('pane-name');
  const paneDot = document.getElementById('pane-dot');
  const tiles = document.querySelectorAll('.sess-tile');
  tiles.forEach((tile) => {
    tile.addEventListener('click', () => {
      tiles.forEach((t) => t.classList.remove('active'));
      tile.classList.add('active');
      const meta = sessionData[tile.dataset.session];
      if (meta && paneName && paneDot) {
        paneName.textContent = meta.name;
        paneDot.className = `status-dot ${meta.dot}`;
      }
    });
  });

  // Expandable tool chip in Chat view
  const toolChip = document.getElementById('demo-tool-chip');
  const toolToggle = document.getElementById('demo-tool-toggle');
  toolToggle?.addEventListener('click', () => {
    const body = toolChip?.querySelector('.tool-chip-body');
    const caret = toolToggle.querySelector('.tool-caret');
    if (!body) return;
    const isHidden = body.hasAttribute('hidden');
    if (isHidden) {
      body.removeAttribute('hidden');
      if (caret) caret.textContent = '▴';
    } else {
      body.setAttribute('hidden', '');
      if (caret) caret.textContent = '▾';
    }
  });

  // Floating D-pad toggle in Raw VT
  const dpad = document.getElementById('demo-dpad');
  const toggleDpad = document.getElementById('toggle-dpad');
  const closeDpad = document.getElementById('close-dpad');
  toggleDpad?.addEventListener('click', () => {
    if (!dpad) return;
    if (dpad.hasAttribute('hidden')) dpad.removeAttribute('hidden');
    else dpad.setAttribute('hidden', '');
  });
  closeDpad?.addEventListener('click', () => dpad?.setAttribute('hidden', ''));

  // Live Activity scope state switcher
  const laStates = {
    blocked: {
      tone: 'amber',
      icon: '!',
      chip: 'Action',
      pill: 'Needs Input',
      title: 'claude-core',
      host: 'devbox',
      sub: 'devbox · 1 waiting',
      detail: 'Allow Bash command: cargo test --workspace?',
    },
    working: {
      tone: 'cyan',
      icon: '>',
      chip: '2 live',
      pill: 'Running',
      title: 'codex-push',
      host: 'devbox',
      sub: 'devbox · 2 running',
      detail: 'Verifying crypto/push-v1.json AEAD vectors',
    },
    done: {
      tone: 'green',
      icon: '✓',
      chip: 'Done',
      pill: 'Done',
      title: 'agy-vt',
      host: 'devbox',
      sub: 'devbox · Done',
      detail: '31/31 Flutter tests and 16 KB ELF check passed',
    },
    private: {
      tone: 'amber',
      icon: '!',
      chip: 'Action',
      pill: 'Needs Input',
      title: 'Active Agents',
      host: 'rawtty',
      sub: 'rawtty · 1 waiting',
      detail: 'Waiting for confirmation',
    },
  };

  const scopePills = document.querySelectorAll('[data-la-state]');
  scopePills.forEach((pill) => {
    pill.addEventListener('click', () => {
      const cfg = laStates[pill.dataset.laState];
      if (!cfg) return;
      scopePills.forEach((p) => p.classList.toggle('active', p === pill));
      const setClass = (id, base) => {
        const el = document.getElementById(id);
        if (el) el.className = `${base} ${cfg.tone}`;
      };
      const setText = (id, txt) => {
        const el = document.getElementById(id);
        if (el) el.textContent = txt;
      };
      setClass('di-c-icon', 'di-icon');
      setClass('di-c-dot', 'di-dot');
      setClass('di-e-badge', 'di-badge');
      setClass('di-e-pill', 'di-pill');
      setClass('lc-badge', 'di-badge lg');
      setClass('lc-pill', 'di-pill');
      setClass('and-capsule', 'android-capsule');

      setText('di-c-icon', cfg.icon);
      setText('di-e-badge', cfg.icon);
      setText('lc-badge', cfg.icon);
      setText('di-c-chip', cfg.chip);
      setText('and-chip', cfg.chip);
      setText('di-e-pill', cfg.pill);
      setText('lc-pill', cfg.pill);
      setText('di-e-title', cfg.title);
      setText('lc-title', cfg.title);
      setText('di-e-host', cfg.host);
      setText('lc-sub', cfg.sub);
      setText('di-e-detail', cfg.detail);
      setText('lc-detail', cfg.detail);
    });
  });

  // Copy buttons
  document.querySelectorAll('[data-copy]').forEach((btn) => {
    btn.addEventListener('click', async () => {
      const text = btn.getAttribute('data-copy');
      if (!text) return;
      try {
        await navigator.clipboard.writeText(text);
        const orig = btn.textContent;
        btn.textContent = 'copied';
        setTimeout(() => { btn.textContent = orig; }, 1400);
      } catch (_) {}
    });
  });
})();
