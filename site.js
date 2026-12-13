/* FORGED Hybrid Performance — shared site script */
{
  // ---- Launch configuration: fill these in once the accounts exist ----
  // supabaseUrl / supabaseAnonKey: Supabase > Project Settings > API (the anon key is safe to publish;
  // row-level security only lets visitors insert enquiries).
  const CONFIG = window.FORGED_CONFIG || { supabaseUrl: '', supabaseAnonKey: '' };

  // Mobile menu
  const burger = document.getElementById('burger'), links = document.getElementById('links');
  if (burger && links) {
    burger.addEventListener('click', () => {
      const open = links.classList.toggle('open');
      burger.setAttribute('aria-expanded', open);
    });
  }

  // Coaching dropdown (desktop)
  document.querySelectorAll('.drop').forEach(d => {
    const b = d.querySelector('button');
    b.addEventListener('click', e => {
      e.stopPropagation();
      const open = d.classList.toggle('open');
      b.setAttribute('aria-expanded', open);
    });
  });
  document.addEventListener('click', () => document.querySelectorAll('.drop.open').forEach(d => {
    d.classList.remove('open'); d.querySelector('button').setAttribute('aria-expanded', 'false');
  }));
  document.addEventListener('keydown', e => {
    if (e.key !== 'Escape') return;
    document.querySelectorAll('.drop.open').forEach(d => d.classList.remove('open'));
    if (links) links.classList.remove('open');
  });

  // Package buttons preselect the package on the form (same page or apply.html?package=)
  const params = new URLSearchParams(location.search);
  const pkSel = document.querySelector('select[name=package_interest]');
  if (pkSel && params.get('package')) pkSel.value = params.get('package');
  document.addEventListener('click', e => {
    const a = e.target.closest('[data-pk]');
    if (a && pkSel) pkSel.value = a.dataset.pk;
  });

  // Reveal on scroll + sample chart + count-ups
  const reduce = matchMedia('(prefers-reduced-motion: reduce)').matches;
  const countUp = el => {
    const to = +el.dataset.to;
    if (reduce) { el.textContent = to; return; }
    let t0 = null;
    const step = t => { t0 ??= t; const p = Math.min((t - t0) / 900, 1); el.textContent = Math.round(to * (1 - (1 - p) ** 3)); if (p < 1) requestAnimationFrame(step); };
    requestAnimationFrame(step);
  };
  const seen = new IntersectionObserver(entries => {
    entries.forEach(en => {
      if (!en.isIntersecting) return;
      const el = en.target;
      el.classList.add('in');
      el.querySelectorAll('[data-h]').forEach(b => b.style.height = b.dataset.h + '%');
      el.querySelectorAll('[data-to]').forEach(countUp);
      seen.unobserve(el);
    });
  }, { threshold: 0.15 });
  document.querySelectorAll('.reveal, .dash').forEach(el => seen.observe(el));

  // Forms -> Supabase "enquiries" table
  const send = async (form, row) => {
    const r = await fetch(CONFIG.supabaseUrl + '/rest/v1/enquiries', {
      method: 'POST',
      headers: { apikey: CONFIG.supabaseAnonKey, Authorization: 'Bearer ' + CONFIG.supabaseAnonKey, 'Content-Type': 'application/json', Prefer: 'return=minimal' },
      body: JSON.stringify(row)
    });
    if (!r.ok) throw new Error('HTTP ' + r.status);
  };

  document.querySelectorAll('form.f').forEach(form => {
    const msg = form.querySelector('.msg');
    const say = (t, c) => { msg.textContent = t; msg.className = 'msg ' + c; };
    form.addEventListener('submit', async e => {
      e.preventDefault();
      form.querySelectorAll('.err-f').forEach(x => x.classList.remove('err-f'));
      if (form.querySelector('.hp input')?.value) return; // spam trap
      const bad = [...form.elements].filter(x => x.willValidate && !x.checkValidity());
      if (bad.length) {
        bad.forEach(x => x.classList.add('err-f'));
        bad[0].focus();
        const onlyConsent = bad.length === 1 && bad[0].name === 'popia_consent';
        say(onlyConsent ? 'Please tick the consent box so we can contact you.' : 'Please complete the highlighted fields.', 'err');
        return;
      }
      const fd = new FormData(form);
      // Extra application fields are folded into the message so they fit the enquiries table.
      const extra = [];
      const add = (label, v) => { if (v) extra.push(label + ': ' + v); };
      add('Experience', fd.get('experience'));
      add('Days per week', fd.get('days'));
      add('Equipment', fd.getAll('equipment').join(', '));
      add('Injuries or limitations', fd.get('limitations'));
      const message = [extra.join('\n'), fd.get('message') || ''].filter(Boolean).join('\n\n');
      const row = {
        full_name: (fd.get('full_name') || '').trim(),
        email: (fd.get('email') || '').trim(),
        phone: (fd.get('phone') || '').trim() || null,
        goal: fd.get('goal') || (form.dataset.kind === 'contact' ? 'General question' : null),
        package_interest: fd.get('package_interest') || null,
        message: message || null,
        popia_consent: true
      };
      if (!CONFIG.supabaseUrl) {
        say('Your details are complete. Online applications start saving once the FORGED database is connected at launch.', 'info');
        return;
      }
      const btn = form.querySelector('button[type=submit]');
      btn.disabled = true; say('Sending…', 'info');
      try {
        await send(form, row);
        form.reset();
        say(form.dataset.kind === 'contact'
          ? 'Message received. We will reply within one working day.'
          : 'Application received. We will be in touch within one working day to book your consultation.', 'ok');
      } catch (err) {
        say('Something went wrong sending this. Please try again in a moment.', 'err');
      } finally { btn.disabled = false; }
    });
  });

  const yr = document.getElementById('yr');
  if (yr) yr.textContent = new Date().getFullYear();
}

/* FORGED plan finder: rule-based, no AI service, nothing leaves the page */
{
  const root = document.getElementById('finder'), data = document.getElementById('finder-data');
  if (root && data) {
    const D = JSON.parse(data.textContent);
    const panel = document.getElementById('finder-panel'), body = document.getElementById('fp-body'), openBtn = document.getElementById('finder-open');
    const esc = s => String(s).replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
    const state = {};
    const Q = [
      { k: 'goal', q: 'What is your main goal?', o: [['strength', 'Get stronger'], ['hybrid', 'Strength and fitness together'], ['fat', 'Lose fat and transform'], ['muscle', 'Build muscle'], ['fit', 'General fitness']] },
      { k: 'support', q: 'How much support do you want?', o: [['online', 'My own programme and weekly check-ins'], ['weekly', 'Close weekly accountability'], ['max', 'Maximum one-on-one access to Richard']] }
    ];
    const pick = () => {
      if (state.support === 'max') return 'premium-online';
      if (state.goal === 'hybrid') return 'hybrid-performance';
      if (state.goal === 'fat' && state.support === 'weekly') return 'transformation';
      return 'online-coaching';
    };
    const show = i => {
      if (i < Q.length) {
        const q = Q[i];
        body.innerHTML = `<p>${esc(q.q)}</p>` + q.o.map(([v, l]) => `<button type="button" class="opt" data-k="${q.k}" data-v="${v}" data-i="${i}">${esc(l)}</button>`).join('');
      } else {
        const slug = pick(), p = D.packages[slug] || {};
        body.innerHTML = `<p>We recommend:</p><div class="rec"><b>${esc(p.name || '')}</b><span>${esc(p.for || '')}</span></div>
          <div class="ctas"><a class="btn" href="${esc(D.app)}">Book a session »</a>${D.wa ? `<a class="btn ghost" href="${esc(D.wa)}" rel="noopener">Chat on WhatsApp</a>` : `<a class="btn ghost" href="apply.html?package=${esc(slug)}">Ask us first</a>`}</div>
          <button type="button" class="opt" data-restart="1">Start again</button>`;
      }
      body.querySelector('button, a')?.focus();
    };
    const toggle = open => {
      panel.hidden = !open; openBtn.setAttribute('aria-expanded', open); root.classList.toggle('min', open);
      if (open) show(0); else openBtn.focus();
    };
    openBtn.addEventListener('click', () => toggle(panel.hidden));
    document.getElementById('finder-close').addEventListener('click', () => toggle(false));
    body.addEventListener('click', e => {
      const b = e.target.closest('button'); if (!b) return;
      if (b.dataset.restart) return show(0);
      state[b.dataset.k] = b.dataset.v; show(+b.dataset.i + 1);
    });
    document.addEventListener('keydown', e => { if (e.key === 'Escape' && !panel.hidden) toggle(false); });
  }
}

/* app screenshot scroller */
{
  const row = document.getElementById('shots');
  if (row) {
    const step = d => row.scrollBy({ left: d * (row.querySelector('.shot')?.offsetWidth + 22 || 250), behavior: matchMedia('(prefers-reduced-motion: reduce)').matches ? 'auto' : 'smooth' });
    document.querySelectorAll('.sn').forEach(b => b.addEventListener('click', () => step(+b.dataset.dir)));
    row.tabIndex = 0; row.setAttribute('aria-label', 'App screenshots');
    row.addEventListener('keydown', e => { if (e.key === 'ArrowRight') step(1); if (e.key === 'ArrowLeft') step(-1); });
  }
}
