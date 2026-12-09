(() => {
  'use strict';

  // Homepage: the two device screens are a demo. Every state is a frame
  // rendered from the app (app/tool/site_demo_shots.dart); the regions that
  // respond, and where Next leads, come from demo/layout.json. Without the
  // script or that file the first frame stays as a still screenshot.
  const startDemo = (el, layout) => {
    const device = el.dataset.device;
    const spec = layout[device];
    const layouts = Object.keys(spec.layouts);
    const sessions = new Map(layout.sessions.map((s) => [s.id, s]));
    const img = el.querySelector('img');
    const status = el.parentElement.querySelector('.demo-status');
    let state = {
      layout: el.dataset.layout,
      session: el.dataset.session,
      view: el.dataset.view,
      last: el.dataset.last,
    };
    const frame = (s) => `demo/${device}-${s.layout}-${s.session}-${s.view}.webp`;
    const listOpen = (s) => s.layout === 'panel' || s.layout === 'drawer';

    // The state after pressing a region, following what the app does.
    const after = (s, act) => {
      const next = { ...s };
      const select = (id) => {
        if (!id || id === s.session) return;
        next.last = s.session;
        next.session = id;
        if (!sessions.get(id).agent) next.view = 'vt';
      };
      if (act.startsWith('session:')) {
        select(act.slice(8));
        if (s.layout === 'drawer') next.layout = 'pane';
      } else if (act.startsWith('view:')) next.view = act.slice(5);
      else if (act === 'next') select(layout.next[s.session]);
      else if (act === 'last') select(s.last);
      else if (act === 'list') next.layout = layouts.find((name) => name !== s.layout);
      else if (act === 'close') next.layout = 'pane';
      return next;
    };

    const hots = document.createElement('div');
    el.appendChild(hots);
    let shown = null;

    // Fetch the frames one press away, so a press swaps at once.
    const warm = () => {
      spec.layouts[state.layout].forEach((r) => {
        new Image().src = frame(after(state, r.act));
      });
    };

    // `pressed` is the region just pressed; it is absent on the first render.
    const render = (pressed) => {
      const regions = spec.layouts[state.layout];
      if (shown !== state.layout) {
        shown = state.layout;
        const hadFocus = hots.contains(document.activeElement);
        hots.replaceChildren(...regions.map((r) => {
          const btn = document.createElement('button');
          btn.type = 'button';
          btn.className = 'demo-hot';
          btn.dataset.act = r.act;
          btn.setAttribute('aria-label', r.label);
          btn.style.left = `${r.x * 100}%`;
          btn.style.top = `${r.y * 100}%`;
          btn.style.width = `${r.w * 100}%`;
          btn.style.height = `${r.h * 100}%`;
          btn.addEventListener('click', () => press(r));
          return btn;
        }));
        if (pressed && hadFocus) {
          // The focused control went with the old layout; move focus to the
          // nearest one that does the same.
          const far = (r) => Math.hypot(r.x - pressed.x, r.y - pressed.y);
          const same = regions
            .filter((r) => r.act === pressed.act)
            .sort((p, q) => far(p) - far(q))[0];
          hots.children[same ? regions.indexOf(same) : 0].focus({ preventScroll: true });
        }
      }
      Array.from(hots.children).forEach((btn) => {
        const act = btn.dataset.act;
        if (act.startsWith('session:')) {
          if (act === `session:${state.session}`) btn.setAttribute('aria-current', 'true');
          else btn.removeAttribute('aria-current');
        } else if (act.startsWith('view:')) {
          btn.setAttribute('aria-pressed', act === `view:${state.view}` ? 'true' : 'false');
        }
      });

      const name = sessions.get(state.session).name;
      const text = `Session ${name} in ${state.view === 'vt' ? 'Raw VT' : 'Chat'}, `
        + `session list ${listOpen(state) ? 'open' : 'closed'}.`;
      img.alt = `rawtty on ${device === 'folded' ? 'a folded' : 'an unfolded'} iPhone Duo. ${text}`;
      if (pressed) {
        if (status) status.textContent = text;
        warm();
      }
    };

    // The page changes only once the frame has arrived, so the picture, the
    // regions and the description never disagree. `wanted` runs ahead of
    // `state` while a frame loads: a second press builds on the first, and
    // only the newest frame is shown.
    let wanted = state;
    let presses = 0;
    const press = (r) => {
      const next = after(wanted, r.act);
      const id = ++presses;
      wanted = next;
      const loader = new Image();
      loader.onload = () => {
        if (id !== presses) return;
        state = next;
        img.src = loader.src;
        render(r);
      };
      loader.onerror = () => {
        if (id === presses) wanted = state;
      };
      loader.src = frame(next);
    };

    render();
    el.addEventListener('pointerenter', warm, { once: true });
    el.addEventListener('focusin', warm, { once: true });
  };

  const demos = Array.from(document.querySelectorAll('.demo'));
  if (demos.length > 0) {
    fetch('demo/layout.json')
      .then((res) => (res.ok ? res.json() : Promise.reject(new Error(String(res.status)))))
      .then((layout) => {
        demos.forEach((el) => startDemo(el, layout));
        document.documentElement.classList.add('demo-live');
      })
      .catch(() => {});
  }

  // Docs: subtle copy button on code blocks
  document.querySelectorAll('.code-block').forEach((wrap) => {
    const pre = wrap.querySelector('pre');
    if (!pre) return;
    const btn = document.createElement('button');
    btn.type = 'button';
    btn.className = 'code-copy';
    btn.textContent = 'copy';
    btn.addEventListener('click', async () => {
      try {
        await navigator.clipboard.writeText(pre.innerText.trim());
        btn.textContent = 'copied';
        setTimeout(() => {
          btn.textContent = 'copy';
        }, 1400);
      } catch (_) {
        btn.textContent = 'failed';
      }
    });
    wrap.appendChild(btn);
  });

  // Docs: sidebar scrollspy
  const navLinks = Array.from(document.querySelectorAll('.docs-sidebar a[href^="#"]'));
  if (navLinks.length > 0 && 'IntersectionObserver' in window) {
    const byId = new Map(
      navLinks.map((a) => [a.getAttribute('href').slice(1), a]),
    );
    const sections = Array.from(byId.keys())
      .map((id) => document.getElementById(id))
      .filter(Boolean);

    const observer = new IntersectionObserver(
      (entries) => {
        const visible = entries
          .filter((e) => e.isIntersecting)
          .sort((a, b) => a.boundingClientRect.top - b.boundingClientRect.top);
        if (visible.length === 0) return;
        const activeId = visible[0].target.id;
        navLinks.forEach((a) => {
          a.classList.toggle('is-current', a.getAttribute('href') === `#${activeId}`);
        });
      },
      { rootMargin: '-15% 0px -70% 0px', threshold: 0 },
    );
    sections.forEach((s) => observer.observe(s));
  }
})();
