// Ferry's site. Each tab is one of Ferry's features, played in the page with a Mac and a phone: you click,
// type, drag and paste for real, and the page shows what Ferry does in answer. Idle visitors get it played for them.
// No tracking: the only outside call is GitHub's public API, for the download and star counts.
(() => {
  const $ = id => document.getElementById(id);
  const reduce = matchMedia('(prefers-reduced-motion: reduce)').matches;
  const touch = matchMedia('(pointer: coarse)').matches;
  const stageEl = $('stage'), mac = $('macScreen'), macLayer = $('macLayer'), phoneLayer = $('phoneLayer'), phoneEl = $('phone');
  const mbFerry = $('mbFerry'), mbTitle = $('mbTitle'), ctl = $('ctl'), linkPath = $('linkPath'), routePath = $('routePath'), packet = $('packet'), cloud = $('cloud');
  const STOP = Symbol('stop');
  let token = 0, cancelers = new Set(), touched = false, chose = false, hovered = false, inView = false, linkMode = null, current = 'messages';

  // ---------- timing that stops when the scene changes ----------
  function sleep(ms) {
    return new Promise((res, rej) => {
      const t = setTimeout(() => { cancelers.delete(c); res(); }, reduce ? Math.min(ms, 200) : ms);
      const c = () => { clearTimeout(t); rej(STOP); }; cancelers.add(c);
    });
  }
  // Wait for the visitor to click one of els; an idle visitor gets the first one pressed for them after ms.
  function act(els, ms = 8000, ev = 'click') {
    els = [].concat(els);
    return new Promise((res, rej) => {
      let timer;
      const hs = els.map((el, i) => { const h = e => { if (ev === 'click') touched = true; done(i); }; el.addEventListener(ev, h); return h; });
      els[0].classList.add('pulse');
      const cleanup = () => { els.forEach((el, i) => { el.removeEventListener(ev, hs[i]); el.classList.remove('pulse', 'hi'); }); clearTimeout(timer); cancelers.delete(c); };
      const done = i => { cleanup(); res(i); };
      const c = () => { cleanup(); rej(STOP); }; cancelers.add(c);
      const auto = () => {
        if (touched) return;
        if (!inView || hovered) { timer = setTimeout(auto, 1500); return; }
        els[0].classList.add('hi'); timer = setTimeout(() => done(0), 380);
      };
      if (isFinite(ms)) timer = setTimeout(auto, ms);
    });
  }
  const html = (el, s) => { el.innerHTML = s; return el; };
  const make = (parent, cls, inner = '', tag = 'div') => { const e = document.createElement(tag); e.className = cls; e.innerHTML = inner; parent.appendChild(e); return e; };
  const fmtSize = n => n > 1e9 ? (n / 1e9).toFixed(1) + ' GB' : n > 1e6 ? (n / 1e6).toFixed(1) + ' MB' : n > 1e3 ? Math.round(n / 1e3) + ' KB' : n + ' bytes';
  const esc = s => String(s).replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));

  // ---------- geometry: the packet that carries things across ----------
  const pt = (el, fx = .5, fy = .5) => { const s = stageEl.getBoundingClientRect(), r = el.getBoundingClientRect(); return { x: r.left - s.left + r.width * fx, y: r.top - s.top + r.height * fy }; };
  function linkD(mode) {
    const narrow = stageEl.clientWidth < 600;
    if (mode === 'cable') {
      // The cable leaves the phone's port at the bottom, dips below both, and goes up into the Mac's side.
      const base = mac.parentElement.querySelector('.base');
      if (narrow) { // phone sits under the Mac: the cable leaves its left side and goes up into the Mac's left
        const a = pt(phoneEl, 0, .55), b = pt(base, .08, 1);
        return `M${a.x},${a.y} C${a.x - 50},${a.y} ${b.x},${b.y + 80} ${b.x},${b.y}`;
      }
      const a = pt(phoneEl, .5, .995), b = pt(base, .86, 1);
      return `M${a.x},${a.y} C${a.x},${a.y + 46} ${b.x},${b.y + 70} ${b.x},${b.y}`;
    }
    if (mode === 'relay') {
      const a = pt(phoneEl, .5, .02), b = pt(mac, narrow ? .5 : .8, 0), c = pt(cloud, .5, .5);
      return `M${a.x},${a.y} Q${a.x},${c.y} ${c.x},${c.y} Q${b.x},${c.y} ${b.x},${b.y}`;
    }
    const a = pt(phoneEl, narrow ? .5 : .02, narrow ? .02 : .25), b = pt(mac, narrow ? .5 : .97, narrow ? .99 : .3);
    const lift = mode === 'bt' ? 30 : 90;
    return narrow ? `M${a.x},${a.y} Q${a.x + 70},${(a.y + b.y) / 2} ${b.x},${b.y}` : `M${a.x},${a.y} Q${(a.x + b.x) / 2},${Math.min(a.y, b.y) - lift} ${b.x},${b.y}`;
  }
  function setLink(mode) {
    linkMode = mode;
    linkPath.setAttribute('class', mode ? 'on ' + mode : '');
    cloud.classList.toggle('on', mode === 'relay');
  }
  (function loop() { if (linkMode) linkPath.setAttribute('d', linkD(linkMode)); requestAnimationFrame(loop); })();
  async function fly(from, to, { along = false, dur = 750, color } = {}) {
    let path = routePath;
    if (along && linkMode) { path = linkPath; }
    else {
      const a = pt(from, .5, .12), b = pt(to, .5, .5);
      const lift = Math.min(a.y, b.y) - Math.max(50, Math.abs(a.x - b.x) * .25);
      routePath.setAttribute('d', `M${a.x},${a.y} Q${(a.x + b.x) / 2},${lift} ${b.x},${b.y}`);
      routePath.classList.add('on');
    }
    const rev = along && from !== phoneEl, mine = token;
    const len = path.getTotalLength(), t0 = performance.now(), d = reduce ? 1 : dur;
    packet.style.fill = color || '';
    packet.style.opacity = 1;
    await new Promise((done, fail) => {
      (function step(now) {
        if (token !== mine) { fail(STOP); return; }
        let u = Math.min(1, (now - t0) / d); u = u < .5 ? 2 * u * u : 1 - Math.pow(-2 * u + 2, 2) / 2;
        const p = path.getPointAtLength((rev ? 1 - u : u) * len); packet.setAttribute('cx', p.x); packet.setAttribute('cy', p.y);
        if (u < 1) requestAnimationFrame(step); else done();
      })(t0);
    });
    packet.style.opacity = 0; routePath.classList.remove('on');
  }
  const flash = () => { mbFerry.classList.add('flash'); setTimeout(() => mbFerry.classList.remove('flash'), 500); };

  // ---------- pieces of the two screens ----------
  const HOME = `<div class="p-home"><div class="clock">5:01</div><div class="date">Tuesday, 15 December</div><div class="pill"><span class="dot"></span>Linked to your Mac</div></div>`;
  function headsup(icon, color, app, title, body) {
    const h = make(phoneLayer, 'headsup', `<span class="h-icon" style="background:${color}">${icon}</span><div><span class="h-app">${app}</span><b>${esc(title)}</b><span>${esc(body)}</span></div>`);
    setTimeout(() => h.classList.add('out'), 2600); return h;
  }
  function toast(text, ms = 2200) { const t = make(phoneLayer, 'p-toast', esc(text)); setTimeout(() => t.remove(), ms); }
  function banner({ icon = '✉︎', cls = '', app, title, body, reply = false, btns = [] }) {
    const b = make(macLayer, 'banner', `<div class="b-row"><span class="b-icon ${cls}">${icon}</span><div class="b-text"><span class="b-app">${app}</span><b>${esc(title)}</b><span>${esc(body)}</span></div>${reply ? '<button class="b-reply" type="button">Reply</button>' : ''}</div>` +
      (btns.length ? `<div class="b-btns">${btns.map(([t, c]) => `<button type="button" class="${c}">${t}</button>`).join('')}</div>` : ''));
    return b;
  }
  function update(b, { title, body, btns }) {
    if (title != null) b.querySelector('.b-text b').textContent = title;
    if (body != null) b.querySelector('.b-text span:last-child').textContent = body;
    if (btns) { b.querySelector('.b-btns')?.remove(); if (btns.length) make(b, 'b-btns', btns.map(([t, c]) => `<button type="button" class="${c}">${t}</button>`).join('')); }
  }
  async function bannerOut(b) { b.classList.add('out'); await sleep(420); b.remove(); }
  function menu(inner) {
    macLayer.querySelector('.fmenu')?.remove();
    const m = make(macLayer, 'fmenu', inner);
    const x = mbFerry.offsetLeft + mbFerry.offsetWidth - 270 + 10;
    m.style.left = Math.max(6, Math.min(x, mac.clientWidth - m.offsetWidth - 6)) + 'px';
    return m;
  }
  function win(cls, title, inner, style) { const w = make(macLayer, 'mwin ' + cls, `<div class="tb"><i></i><i></i><i></i>${title}</div>${inner}`); Object.assign(w.style, style); return w; }
  function controls(list) {
    ctl.innerHTML = '';
    if (touched && list.some(([, c]) => c !== 'note')) requestAnimationFrame(() => {
      const r = ctl.getBoundingClientRect(); if (r.bottom > innerHeight - 12) scrollBy({ top: r.bottom - innerHeight + 24, behavior: reduce ? 'auto' : 'smooth' });
    });
    return list.map(([t, cls = '']) => { if (cls === 'note') return make(ctl, 'note', t, 'span'); const b = make(ctl, cls, t, 'button'); b.type = 'button'; return b; }); }
  function caption(title, text, go) { $('capTitle').textContent = title; $('capText').textContent = text; $('chipGo').textContent = go; }
  const title = s => { mbTitle.textContent = s || ''; };

  function reset() {
    cancelers.forEach(c => c()); cancelers.clear(); token++;
    macLayer.innerHTML = ''; html(phoneLayer, HOME); ctl.innerHTML = ''; title('');
    setLink(null); phoneEl.className = 'phone'; $('ferryWin').classList.remove('dim'); $('mbWifi').classList.remove('standby');
    packet.style.opacity = 0; routePath.classList.remove('on');
  }
  async function finish() {
    const [again] = controls([['Play again']]);
    again.addEventListener('click', () => { touched = true; run(current); });
    if (!touched && !chose) { await sleep(5000); const tabs = [...document.querySelectorAll('.tabs [data-scene]')]; const i = tabs.findIndex(t => t.dataset.scene === current); select(tabs[(i + 1) % tabs.length].dataset.scene); }
  }

  // ---------- the scenes ----------
  const msgs = [
    { n: 'Mom', a: 'M', t: 'Are you coming for dinner?', r: 'Yes! Leaving at 8 🙂' },
    { n: 'Riya', a: 'R', t: 'Lunch tomorrow? 🍜', r: 'Yes, 1 pm works' },
    { n: 'Arjun', a: 'A', t: 'Did you see the new build?', r: 'Installing it now' },
  ];
  let mi = 0;
  const scenes = {
    async messages() {
      caption('Reply from the Mac.', 'The phone\'s notifications show as Mac banners. Reply right in the banner and the phone sends it. Dismiss it on one, and it\'s gone from both.', 'Go on, reply.');
      setLink('wifi');
      const m = msgs[mi++ % msgs.length];
      await sleep(500);
      headsup('✉︎', '#3ddc84', 'Messages · now', m.n, m.t);
      await sleep(650); await fly(phoneEl, mbFerry); flash();
      const b = banner({ app: 'Messages · from your phone', title: m.n, body: m.t, reply: true });
      controls([[touch ? 'Tap Reply on the Mac' : 'Click Reply on the Mac', 'note']]);
      await act(b.querySelector('.b-reply'), 7000);
      const f = make(b, 'b-form', `<input type="text" maxlength="80" autocomplete="off" placeholder="Reply to ${m.n}…" aria-label="Your reply"><button type="submit">Send</button>`, 'form');
      const input = f.querySelector('input'); if (touched) input.focus({ preventScroll: true });
      const text = await new Promise((res, rej) => {
        let timer; const c = () => { clearTimeout(timer); rej(STOP); }; cancelers.add(c);
        f.addEventListener('submit', e => { e.preventDefault(); touched = true; clearTimeout(timer); cancelers.delete(c); res(input.value.trim() || m.r); });
        input.addEventListener('input', () => { touched = true; clearTimeout(timer); });
        const auto = async () => {
          if (touched) return; if (!inView || hovered) { timer = setTimeout(auto, 1500); return; }
          for (const ch of [...m.r]) { if (touched) return; input.value += ch; await new Promise(r => setTimeout(r, 55)); }
          setTimeout(() => { if (!touched) { cancelers.delete(c); res(m.r); } }, 350);
        };
        if (!touched) timer = setTimeout(auto, 900);
      });
      input.blur(); f.remove(); ctl.innerHTML = ''; make(b, 'b-sent', 'Sent from your phone ✓');
      await fly(b, phoneEl);
      html(phoneLayer, `<div class="chat p-chat"><div class="c-head"><span class="c-av">${m.a}</span><b>${m.n}</b></div><div class="bub in">${esc(m.t)}</div><div class="bub out">${esc(text)}</div><div class="c-note">Sent from your Mac</div></div>`);
      await sleep(1300); await bannerOut(b);
      await finish();
    },

    async calls() {
      caption('Your phone rings on your Mac.', 'Answer or decline from the banner. The call audio stays on the phone, because macOS gives call audio only to iPhones. Sign-in codes arrive with a Copy button.', 'Go on, answer.');
      setLink('wifi');
      await sleep(400);
      const callScreen = st => html(phoneLayer, `<div class="p-call"><div class="st">${st}</div><div class="who">R</div><div class="nm">Riya</div><div class="st">Mobile</div>${st === 'Incoming call' ? '<div class="keys"><span class="no">✕</span><span class="yes">☏</span></div>' : '<div class="keys"><span class="no">✕</span></div>'}</div>`);
      callScreen('Incoming call');
      await sleep(500); await fly(phoneEl, mbFerry); flash();
      const b = banner({ icon: '☏', cls: 'call', app: 'Phone · realme', title: 'Riya', body: 'Incoming call', btns: [['Decline', 'no'], ['Answer', 'yes']] });
      const [no, yes] = b.querySelectorAll('.b-btns button');
      const pick = await act([yes, no], 6000);
      await fly(b, phoneEl, { dur: 550 });
      if (pick === 0) {
        let s = 0; callScreen('On call · 0:00');
        const tick = setInterval(() => { s++; const st = phoneLayer.querySelector('.p-call .st'); if (st) st.textContent = `On call · 0:${String(s).padStart(2, '0')}`; }, 1000);
        cancelers.add(() => clearInterval(tick));
        update(b, { body: 'On call · the audio is on your phone', btns: [['End call', 'no']] });
        await act(b.querySelector('.b-btns button'), 4500);
        clearInterval(tick); await fly(b, phoneEl, { dur: 550 });
      }
      html(phoneLayer, HOME); toast(pick === 0 ? 'Call ended' : 'Declined from your Mac');
      await bannerOut(b);
      await sleep(900);
      headsup('#', '#ff9f0a', 'Messages · AX-BANK', 'Your code is 482913', 'Don\'t share it with anyone.');
      await sleep(600); await fly(phoneEl, mbFerry); flash();
      const c = banner({ icon: '#', cls: 'code', app: 'Messages · from your phone', title: 'Code 482913', body: 'AX-BANK: Your code is 482913', btns: [['Copy 482913', 'blue']] });
      const copy = c.querySelector('.b-btns button');
      const how = await act(copy, 6000);
      if (touched) { try { await navigator.clipboard.writeText('482913'); } catch {} }
      copy.textContent = 'Copied ✓';
      await sleep(1500); await bannerOut(c);
      await finish();
    },

    async clipboard() {
      caption('Copy here. Paste there.', 'Text and pictures, both ways. Tap Copy on the phone, then click into Notes and press ⌘V. It\'s your real clipboard.', 'Go on, copy.');
      setLink('wifi');
      const text = 'Meet at 7, Third Wave Coffee, 12th Main';
      html(phoneLayer, `<div class="chat p-chat"><div class="c-head"><span class="c-av">A</span><b>Arjun</b></div><div class="bub in">${text}</div><button class="copybtn" type="button">Copy</button><div class="p-field">Message</div></div>`);
      const notes = win('notes', 'Notes', `<textarea aria-label="Notes" placeholder="Click here, then press ⌘V"></textarea>`, { left: '47%', top: '13%', width: '44%', height: '46%' });
      const ta = notes.querySelector('textarea');
      const copyBtn = phoneLayer.querySelector('.copybtn');
      await act(copyBtn, 4000);
      if (touched) { try { await navigator.clipboard.writeText(text); } catch {} }
      copyBtn.textContent = 'Copied'; copyBtn.classList.add('done'); toast('Copied · sent to your Mac');
      await fly(phoneEl, mbFerry); flash(); title('⧉');
      const [pasteBtn] = controls([[touch ? 'Paste in Notes' : 'Or click to paste']]);
      ta.placeholder = touch ? 'Tap Paste below' : 'Click here, then press ⌘V';
      await new Promise((res, rej) => {
        let timer; const c = () => { clearTimeout(timer); rej(STOP); }; cancelers.add(c);
        const ok = () => { clearTimeout(timer); cancelers.delete(c); res(); };
        ta.addEventListener('paste', () => { touched = true; setTimeout(ok, 30); });
        pasteBtn.addEventListener('click', () => { touched = true; ta.value = text; ok(); });
        const auto = () => { if (touched) return; if (!inView || hovered) { timer = setTimeout(auto, 1500); return; } ta.value = text; ok(); };
        timer = setTimeout(auto, 5000);
      });
      if (!ta.value.trim()) ta.value = text;
      notes.classList.add('ok'); title('');
      ta.value = ta.value.replace(/\s*$/, '') + '\nmaps.app.goo.gl/ferry';
      await sleep(700);
      const [copyMac] = controls([[touch ? 'Copy the link on the Mac' : 'Now copy on the Mac'], [touch ? '' : 'Select text in Notes and press ⌘C', 'note']]);
      const back = await new Promise((res, rej) => {
        let timer; const c = () => { clearTimeout(timer); rej(STOP); }; cancelers.add(c);
        const ok = v => { clearTimeout(timer); cancelers.delete(c); res(v); };
        ta.addEventListener('copy', () => { touched = true; ok(ta.value.substring(ta.selectionStart, ta.selectionEnd) || 'maps.app.goo.gl/ferry'); });
        copyMac.addEventListener('click', () => { touched = true; try { navigator.clipboard.writeText('maps.app.goo.gl/ferry'); } catch {} ok('maps.app.goo.gl/ferry'); });
        const auto = () => { if (touched) return; if (!inView || hovered) { timer = setTimeout(auto, 1500); return; } ta.focus({ preventScroll: true }); const i = ta.value.indexOf('maps'); ta.setSelectionRange(i, ta.value.length); ok('maps.app.goo.gl/ferry'); };
        timer = setTimeout(auto, 4500);
      });
      ctl.innerHTML = '';
      await fly(mbFerry, phoneEl);
      const fld = phoneLayer.querySelector('.p-field'); fld.textContent = back.slice(0, 60); fld.classList.add('full');
      toast('Pasted from your Mac');
      await sleep(1600);
      await finish();
    },

    async files() {
      caption('Drop it on the menu bar.', 'Drag the file onto ⇄ in the menu bar, or drop any file from your own Mac: it never leaves your computer. A transfer cut off by a link change picks up where it stopped.', 'Go on, drag it.');
      setLink('cable');
      const icon = make(macLayer, 'ficon', '<div class="doc"></div><span>Trip photos.zip</span>');
      Object.assign(icon.style, { left: '58%', top: '50%' });
      controls([['Drag the file onto ⇄ in the menu bar, or drop one from your Finder', 'note']]);
      const sent = new Promise((res, rej) => {
        let timer; const c = () => { clearTimeout(timer); rej(STOP); }; cancelers.add(c);
        const ok = v => { clearTimeout(timer); cancelers.delete(c); res(v); };
        const over = (x, y) => { const r = mbFerry.getBoundingClientRect(); return x > r.left - 24 && x < r.right + 24 && y < r.bottom + 30 && y > r.top - 30; };
        let sx, sy, ox, oy, dragging = false;
        icon.addEventListener('pointerdown', e => { touched = true; dragging = true; icon.setPointerCapture(e.pointerId); icon.classList.add('drag'); sx = e.clientX; sy = e.clientY; ox = icon.offsetLeft; oy = icon.offsetTop; clearTimeout(timer); });
        icon.addEventListener('pointermove', e => { if (!dragging) return; icon.style.left = ox + e.clientX - sx + 'px'; icon.style.top = oy + e.clientY - sy + 'px'; mbFerry.classList.toggle('target', over(e.clientX, e.clientY)); });
        icon.addEventListener('pointerup', e => {
          dragging = false; icon.classList.remove('drag'); mbFerry.classList.remove('target');
          if (over(e.clientX, e.clientY)) ok({ name: 'Trip photos.zip', size: 48.2e6 });
          else { icon.style.transition = 'left .3s, top .3s'; icon.style.left = '58%'; icon.style.top = '50%'; setTimeout(() => icon.style.transition = '', 320); }
        });
        mac.ondragover = e => { e.preventDefault(); mac.classList.add('droptarget'); };
        mac.ondragleave = () => mac.classList.remove('droptarget');
        mac.ondrop = e => { e.preventDefault(); mac.classList.remove('droptarget'); touched = true; const f = e.dataTransfer.files[0]; if (f) ok({ name: f.name, size: f.size }); };
        const auto = async () => {
          if (touched) return; if (!inView || hovered) { timer = setTimeout(auto, 1500); return; }
          const t = pt(mbFerry), s = stageEl.getBoundingClientRect(), m = mac.getBoundingClientRect();
          icon.style.transition = 'left 1.1s cubic-bezier(.5,0,.3,1), top 1.1s cubic-bezier(.5,0,.3,1)';
          icon.style.left = t.x - (m.left - s.left) - 46 + 'px'; icon.style.top = t.y - (m.top - s.top) - 20 + 'px';
          setTimeout(() => mbFerry.classList.add('target'), 800);
          setTimeout(() => { mbFerry.classList.remove('target'); if (!touched) ok({ name: 'Trip photos.zip', size: 48.2e6 }); }, 1200);
        };
        timer = setTimeout(auto, 3500);
      });
      cancelers.add(() => { mac.ondragover = mac.ondrop = mac.ondragleave = null; mac.classList.remove('droptarget'); });
      const f = await sent;
      ctl.innerHTML = '';
      mac.ondragover = mac.ondrop = null;
      icon.remove(); flash();
      const m = menu(`<div class="h">Sending to realme</div><div class="s">${esc(f.name)}</div><div class="bar"><i></i></div><div class="s" id="fpct">0% · ${fmtSize(f.size)} · over the cable</div>`);
      const bar = m.querySelector('.bar i'), pct = m.querySelector('#fpct');
      for (let p = 0; p <= 100; p += 4) {
        bar.style.width = p + '%'; pct.textContent = `${p}% · ${fmtSize(f.size)} · over the cable`; title(`↑ ${p}%`);
        if (p % 32 === 0) fly(mbFerry, phoneEl, { along: true, dur: 600 }).catch(() => {});
        await sleep(85);
      }
      title(''); m.remove();
      headsup('⇩', '#3ddc84', 'Ferry · now', `${f.name} received`, `${fmtSize(f.size)} · saved to Downloads`);
      await sleep(3000);
      await finish();
    },

    async screen() {
      caption('Your phone, in a Mac window.', 'Click the apps in the Mac window and the phone follows; tap the phone and the window follows. No USB debugging, no Developer options. Push the pointer off the Mac\'s right edge and it carries on onto the phone.', 'Go on, click an app.');
      setLink('wifi'); $('ferryWin').classList.add('dim');
      const w = win('mirror', 'Phone Screen', `<div class="pscreen" id="mirror"></div>`, { left: '30%', top: '8%', height: '86%', aspectRatio: '9 / 20' });
      const mirror = w.querySelector('#mirror');
      const st = { app: 'grid', playing: false };
      const apps = [['messages', 'Messages', '✉︎', '#3ddc84'], ['photos', 'Photos', '▦', 'linear-gradient(135deg,#ffb84d,#e4572e)'], ['music', 'Music', '♪', '#ff5c8a'], ['maps', 'Maps', '◎', '#4c9aff'],
        ['camera', 'Camera', '◉', '#4a4d55'], ['settings', 'Settings', '⚙︎', '#8e8e93'], ['clock', 'Clock', '◷', '#1d1f24'], ['files', 'Files', '▤', '#ffb84d']];
      const photos = Array.from({ length: 18 }, (_, i) => `<i style="background:linear-gradient(${i * 47}deg,hsl(${(i * 37) % 360} 55% 60%),hsl(${(i * 37 + 60) % 360} 50% 35%))"></i>`).join('');
      const rows = { messages: [['Mom', '5:01'], ['Riya', '4:40'], ['Arjun', 'Yesterday'], ['AX-BANK', 'Yesterday']], maps: [['Home', '12 min'], ['Work', '25 min'], ['Third Wave Coffee', '8 min']],
        camera: [['Photo', ''], ['Video', ''], ['Portrait', '']], settings: [['Wi-Fi', 'Home'], ['Bluetooth', 'On'], ['Battery', '80%'], ['Ferry', 'Linked']], clock: [['Alarm', '7:00'], ['Timer', '—'], ['Stopwatch', '—']], files: [['Downloads', '12 items'], ['Pictures', '840 items'], ['Documents', '35 items']] };
      const view = () => {
        if (st.app === 'grid') return `<div class="p-grid">${apps.map(([id, n, g, c]) => `<button type="button" data-app="${id}"><span style="background:${c}">${g}</span>${n}</button>`).join('')}</div>`;
        const name = apps.find(a => a[0] === st.app)[1];
        const head = `<div class="ah"><button type="button" data-back>‹</button>${name}</div>`;
        if (st.app === 'photos') return `<div class="p-app">${head}<div class="p-photos">${photos}</div></div>`;
        if (st.app === 'music') return `<div class="p-app p-music">${head}<div class="art"></div><div class="ttl">Lo-fi Focus Mix</div><div class="by">Ferry Radio</div><button class="pp" type="button" data-pp>${st.playing ? '❚❚' : '▶'}</button></div>`;
        return `<div class="p-app">${head}<div class="p-rows">${rows[st.app].map(([a, b]) => `<div>${a}<span>${b}</span></div>`).join('')}</div></div>`;
      };
      const render = () => {
        const v = view();
        html(phoneLayer, v);
        html(mirror, `<div class="pstatus"><span>5:01</span><span>▴ ▮</span></div><div class="layer">${v}</div><div class="pnav" data-home></div>`);
        title(st.playing ? '♪ Lo-fi Focus Mix' : '');
      };
      const onTap = fromMac => async e => {
        const t = e.target.closest('[data-app],[data-back],[data-pp],[data-home]'); if (!t) return;
        if (e.isTrusted) touched = true;
        if (t.dataset.app) st.app = t.dataset.app; else if ('pp' in t.dataset) st.playing = !st.playing; else st.app = 'grid';
        render();
        (fromMac ? fly(w, phoneEl, { dur: 420 }) : fly(phoneEl, w, { dur: 420 })).catch(() => {});
      };
      const onPhone = onTap(false); mirror.addEventListener('click', onTap(true)); phoneLayer.addEventListener('click', onPhone);
      const off = () => phoneLayer.removeEventListener('click', onPhone); cancelers.add(off);
      render();
      controls([['Click an app on either screen', 'note']]);
      const tour = [['photos', 2600], [null, 1200], ['music', 1400], ['pp', 2600], [null, 1400]];
      await sleep(3500);
      for (const [a, ms] of tour) {
        if (touched) break;
        while (!inView || hovered) await sleep(1000);
        const sel = a === 'pp' ? '[data-pp]' : a ? `[data-app="${a}"]` : '[data-back]';
        const el = mirror.querySelector(sel); if (!el) break;
        el.classList.add('hi'); await sleep(350); el.click(); await sleep(ms);
      }
      if (!touched) { st.playing = false; render(); }
      if (!touched) { await finish(); return; }
      const [b] = controls([['Back to the start']]); b.onclick = () => { touched = true; run('screen'); };
      await new Promise((_, rej) => cancelers.add(() => rej(STOP))); // stays interactive until the next scene
    },

    async links() {
      caption('Cable, Wi-Fi, Bluetooth, far apart.', 'Ferry picks the best link by itself and switches as you move: the cable, the same Wi-Fi, Bluetooth, the phone\'s own private Wi-Fi, or far apart through a relay. Messages keep flowing while it switches.', 'Go on, switch.');
      const modes = [['cable', 'Cable', 'by cable'], ['wifi', 'Same Wi-Fi', 'over Wi-Fi'], ['bt', 'Bluetooth', 'over Bluetooth'], ['relay', 'Far apart', 'far apart, through the relay']];
      const btns = controls(modes.map(([, t]) => [t]));
      const m = menu(`<div class="h">realme</div><div class="s" id="lstat"></div><div class="sep"></div><div class="i">Messages, clipboard, files<span class="g">working</span></div>`);
      const setMode = i => {
        const [id, , txt] = modes[i];
        btns.forEach((b, j) => b.classList.toggle('on', j === i));
        phoneEl.className = 'phone' + (id === 'relay' ? ' away' : id === 'bt' ? ' far' : '');
        setLink(id); m.querySelector('#lstat').textContent = 'Connected ' + txt;
      };
      let cur = 0; setMode(0);
      btns.forEach((b, i) => b.addEventListener('click', () => { touched = true; cur = i; setMode(i); }));
      let n = 0;
      const t0 = Date.now();
      while (true) {
        await sleep(1100);
        fly(n % 2 ? mbFerry : phoneEl, n % 2 ? phoneEl : mbFerry, { along: true, dur: linkMode === 'relay' ? 1000 : 700 }).catch(() => {});
        n++;
        if (!touched && inView && !hovered && n % 3 === 0) { cur = (cur + 1) % modes.length; setMode(cur); if (cur === 0 && Date.now() - t0 > 6000) break; }
      }
      await finish();
    },

    async wired() {
      caption('The phone\'s internet, over the cable.', 'Turn Wired Internet on in Ferry\'s menu. The menu bar shows the live speed. Wi-Fi stays joined but unused, so pulling the cable just falls back to it.', 'Go on, switch it on.');
      setLink('cable');
      const m = menu(`<div class="h">realme</div><div class="s" id="wstat">Connected by cable</div><div class="sep"></div>
        <button class="i" type="button" id="wbtn">Wired Internet<span id="wval">Off</span></button><div class="i">Wi-Fi<span id="wifiv">Home · in use</span></div><div class="i" id="wspd" hidden>Speed<span id="wspv"></span></div>
        <div class="sep"></div><button class="i" type="button" id="hbtn">Hotspot<span id="hval">Off</span></button>`);
      const q = id => m.querySelector('#' + id);
      controls([['Click Wired Internet in Ferry\'s menu', 'note']]);
      await act(q('wbtn'), 4500);
      q('wval').textContent = 'Switching…'; await sleep(700);
      q('wval').innerHTML = '<span class="g">On</span>'; q('wifiv').textContent = 'Home · standing by'; $('mbWifi').classList.add('standby');
      q('wstat').textContent = 'The Mac\'s internet runs on the phone'; show(q('wspd'));
      const [pull] = controls([['Pull the cable'], ['Example speeds', 'note']]);
      const tick = setInterval(() => {
        const d = (2.1 + Math.random() * .9).toFixed(1), u = Math.round(140 + Math.random() * 90);
        title(`↓ ${d} MB/s ↑ ${u} KB/s`); q('wspv').textContent = `↓ ${d} MB/s  ↑ ${u} KB/s`;
        fly(phoneEl, mbFerry, { along: true, dur: 500 }).catch(() => {});
      }, 700);
      cancelers.add(() => clearInterval(tick));
      await act(pull, 4500);
      clearInterval(tick); title(''); setLink(null);
      q('wval').textContent = 'Off · cable pulled'; q('wifiv').innerHTML = '<span class="g">Home · in use</span>'; $('mbWifi').classList.remove('standby');
      q('wstat').textContent = 'Back on Wi-Fi at once'; show(q('wspd'), false);
      const [hot] = controls([['Join the phone\'s hotspot']]);
      const pick = await act([hot, q('hbtn')], 4000);
      ctl.innerHTML = '';
      await fly(mbFerry, phoneEl); toast('Hotspot on · Mac joined');
      q('hval').innerHTML = '<span class="g">Joined, nothing typed</span>'; q('wifiv').textContent = 'realme hotspot · in use'; setLink('wifi');
      await sleep(2600);
      await finish();
    },

    async lock() {
      caption('Walk away. Your Mac locks.', 'When the phone leaves, the Mac locks itself. It never locks while the phone is plugged in. Unlocking stays with your password or Touch ID.', 'Go on, walk away.');
      setLink('bt');
      html(phoneLayer, HOME + '<div class="p-lockinfo">Walk-away lock is on</div>');
      const [away] = controls([['Walk away with the phone']]);
      await act(away, 4000);
      ctl.innerHTML = ''; phoneEl.classList.add('away');
      await sleep(700); setLink(null);
      await sleep(700);
      const ls = make(macLayer, 'lockscreen', `<div class="d">Tuesday, 15 December</div><div class="t">5:01</div><div class="m">Locked: your phone left</div>`);
      title('');
      const [back] = controls([['Come back']]);
      await act(back, 3500);
      ctl.innerHTML = ''; phoneEl.classList.remove('away');
      await sleep(900); setLink('bt');
      ls.querySelector('.m').textContent = 'Welcome back. Ferry locks your Mac but never unlocks it.';
      const tid = make(ls, '', 'Unlock with Touch ID', 'button'); tid.type = 'button';
      await act(tid, 3000);
      ls.style.transition = 'opacity .4s'; ls.style.opacity = 0; await sleep(420); ls.remove();
      await finish();
    },
  };
  const show = (el, on = true) => { el.hidden = !on; };

  // ---------- switching ----------
  async function run(name) {
    reset(); current = name; const t = token;
    try { await scenes[name](); } catch (e) { if (e !== STOP) console.error(e); }
  }
  function select(name) {
    document.querySelectorAll('.tabs [data-scene]').forEach(b => b.setAttribute('aria-selected', b.dataset.scene === name));
    run(name);
  }
  document.querySelectorAll('.tabs [data-scene]').forEach(b => b.addEventListener('click', () => { chose = true; select(b.dataset.scene); }));
  stageEl.addEventListener('pointerenter', e => { if (e.pointerType === 'mouse') hovered = true; });
  stageEl.addEventListener('pointerleave', () => { hovered = false; });
  let started = false;
  new IntersectionObserver(es => es.forEach(e => {
    inView = e.isIntersecting;
    if (inView && !started) { started = true; html(phoneLayer, HOME); select('messages'); }
  }), { threshold: .35 }).observe(stageEl);
  html(phoneLayer, HOME);

  // ---------- live counts from GitHub ----------
  function countUp(el, to) {
    const t1 = performance.now();
    (function step(now) { const k = Math.min(1, (now - t1) / 1100), e = 1 - Math.pow(1 - k, 3);
      el.textContent = Math.round(to * e).toLocaleString(); if (k < 1) requestAnimationFrame(step); })(t1);
  }
  // Counts come from GitHub's public API, asked by the visitor's browser. GitHub allows 60 asks an hour per address,
  // so the last answer is kept for 10 minutes, and if GitHub says no, the page shows the last number it knew.
  const API = 'https://api.github.com/repos/InsaneCoder-69/ferry', KEY = 'ferry-counts';
  const showCounts = (c, animate) => {
    document.querySelectorAll('[data-downloads]').forEach(el => animate ? countUp(el, c.n) : el.textContent = c.n.toLocaleString());
    document.querySelectorAll('[data-stars]').forEach(el => el.textContent = c.stars.toLocaleString());
  };
  let saved = null; try { saved = JSON.parse(localStorage.getItem(KEY)); } catch {}
  const known = saved || { n: +document.body.dataset.knownDownloads || 0, stars: +document.body.dataset.knownStars || 0 };
  if (saved && Date.now() - saved.t < 10 * 60e3) showCounts(saved, true);
  else Promise.all([fetch(API + '/releases?per_page=100').then(r => r.ok ? r.json() : Promise.reject()), fetch(API).then(r => r.ok ? r.json() : Promise.reject())])
    .then(([rel, repo]) => {
      const c = { n: rel.flatMap(r => r.assets).filter(a => /\.(zip|apk)$/.test(a.name)).reduce((s, a) => s + a.download_count, 0), stars: repo.stargazers_count, t: Date.now() };
      try { localStorage.setItem(KEY, JSON.stringify(c)); } catch {}
      showCounts(c, true);
    }).catch(() => { if (known.n) showCounts(known, false); });
  document.querySelectorAll('[data-copy]').forEach(b => b.addEventListener('click', async () => {
    try { await navigator.clipboard.writeText(b.dataset.copy); const c = b.querySelector('.c'); c.textContent = 'Copied'; setTimeout(() => c.textContent = 'Copy', 1600); } catch {}
  }));
})();
