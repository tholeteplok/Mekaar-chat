(function () {
  var STORAGE_KEY = 'mekaar_site_theme';
  var root = document.documentElement;
  var lang = (root.getAttribute('lang') || 'id').toLowerCase().startsWith('en') ? 'en' : 'id';

  function getSavedTheme() {
    try {
      var val = window.localStorage.getItem(STORAGE_KEY);
      return val === 'dark' || val === 'light' ? val : null;
    } catch (_) {
      return null;
    }
  }

  function isDarkActive() {
    if (root.dataset.theme === 'dark') return true;
    if (root.dataset.theme === 'light') return false;
    return window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches;
  }

  function updateToggleButton(btn) {
    if (!btn) return;
    var dark = isDarkActive();
    btn.textContent = dark ? '\u2600\uFE0F' : '\uD83C\uDF19';
    btn.setAttribute('aria-pressed', String(dark));
    btn.setAttribute(
      'aria-label',
      lang === 'en'
        ? (dark ? 'Switch to light theme' : 'Switch to dark theme')
        : (dark ? 'Ganti ke tema terang' : 'Ganti ke tema gelap')
    );
  }

  var saved = getSavedTheme();
  if (saved) {
    root.dataset.theme = saved;
  }

  var reduceMotion = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  if (!reduceMotion && 'IntersectionObserver' in window) {
    root.classList.add('js-reveal');
  }

  document.addEventListener('DOMContentLoaded', function () {
    var themeBtn = document.querySelector('.theme-toggle');
    updateToggleButton(themeBtn);

    if (themeBtn) {
      themeBtn.addEventListener('click', function () {
        var next = isDarkActive() ? 'light' : 'dark';
        root.dataset.theme = next;
        try {
          window.localStorage.setItem(STORAGE_KEY, next);
        } catch (_) {}
        updateToggleButton(themeBtn);
      });
    }

    var header = document.querySelector('.site-header');
    var navToggle = document.querySelector('.nav-toggle');
    if (header && navToggle) {
      navToggle.addEventListener('click', function () {
        var open = header.classList.toggle('nav-open');
        navToggle.setAttribute('aria-expanded', String(open));
      });
      document.addEventListener('keydown', function (e) {
        if (e.key === 'Escape' && header.classList.contains('nav-open')) {
          header.classList.remove('nav-open');
          navToggle.setAttribute('aria-expanded', 'false');
          navToggle.focus();
        }
      });
    }

    var targets = document.querySelectorAll('[data-reveal]');
    if (targets.length && !reduceMotion && 'IntersectionObserver' in window) {
      var observer = new IntersectionObserver(
        function (entries) {
          entries.forEach(function (entry) {
            if (entry.isIntersecting) {
              entry.target.classList.add('is-visible');
              observer.unobserve(entry.target);
            }
          });
        },
        { threshold: 0.12, rootMargin: '0px 0px -32px 0px' }
      );
      targets.forEach(function (el) {
        observer.observe(el);
      });
    } else if (targets.length) {
      targets.forEach(function (el) {
        el.classList.add('is-visible');
      });
    }
  });
})();
