(() => {
  'use strict';

  // Homepage screenshot tab switcher
  const tabs = Array.from(document.querySelectorAll('.shot-tab'));
  const rawLink = document.getElementById('raw-shot-link');
  const shotFiles = {
    vt: 'shots/foldable-vt.png',
    chat: 'shots/foldable-chat.png',
    phone: 'shots/phone-vt.png',
  };

  if (tabs.length > 0) {
    const activate = (key) => {
      tabs.forEach((btn) => {
        const active = btn.dataset.shot === key;
        btn.setAttribute('aria-selected', active ? 'true' : 'false');
        const panel = document.getElementById(btn.getAttribute('aria-controls'));
        if (panel) panel.hidden = !active;
      });
      if (rawLink && shotFiles[key]) {
        rawLink.href = shotFiles[key];
      }
    };

    tabs.forEach((btn, index) => {
      btn.addEventListener('click', () => activate(btn.dataset.shot));
      btn.addEventListener('keydown', (e) => {
        if (e.key !== 'ArrowLeft' && e.key !== 'ArrowRight') return;
        e.preventDefault();
        const next = (index + (e.key === 'ArrowRight' ? 1 : -1) + tabs.length) % tabs.length;
        tabs[next].focus();
        activate(tabs[next].dataset.shot);
      });
    });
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
