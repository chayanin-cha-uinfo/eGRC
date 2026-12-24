/* eGRC Platform: Supabase bridge.
 * Gives the app the same capabilities it had on claude.ai (db, user, downloads,
 * assets) but backed by Supabase Auth, Postgres (table egrc_records), Realtime
 * and Storage (bucket egrc-files). Loaded before the app; the app calls
 * EGRC_START(boot) instead of boot().
 */
(function () {
  'use strict';
  const CFG = window.EGRC_CONFIG || {};
  const TABLE = 'egrc_records';
  const BUCKET = 'egrc-files';
  const PAGE = 1000;
  let sb = null;

  /* ---------------- errors ---------------- */
  function mapErr(e) {
    if (!e) return { code: 'unknown', message: 'unknown error' };
    const msg = e.message || String(e);
    if (e.code === '42501' || /row-level security|permission denied/i.test(msg))
      return { code: 'invalid_argument', message: msg };
    if (e.code === '54000' || /too large|payload/i.test(msg)) return { code: 'invalid_argument', message: 'Record too large: ' + msg };
    if (/JWT|expired|not signed in/i.test(msg)) return { code: 'revoked', message: msg };
    if (/failed to fetch|networkerror|load failed/i.test(msg)) return { code: 'unavailable', message: 'the connection was lost. Check your network and try again.' };
    if (e.status === 429 || /rate limit/i.test(msg)) return { code: 'resource_exhausted', message: msg };
    return { code: e.code || 'unknown', message: msg };
  }

  /* ---------------- realtime hub ---------------- */
  const listeners = new Map(); // path -> Set(listener)
  let channel = null;
  let everSubscribed = false;
  function startRealtime() {
    channel = sb.channel('egrc-records')
      .on('postgres_changes', { event: '*', schema: 'public', table: TABLE }, (p) => {
        const row = p.eventType === 'DELETE' ? p.old : p.new;
        if (!row || !row.path) return;
        const set = listeners.get(row.path);
        if (set) set.forEach((l) => l.onEvent(p.eventType, row));
      })
      .subscribe((status) => {
        if (status === 'SUBSCRIBED') {
          // after a dropped connection, reload everything once so nothing is missed
          if (everSubscribed) listeners.forEach((set) => set.forEach((l) => l.reload()));
          everSubscribed = true;
        }
      });
  }

  async function fetchRows(path, opts) {
    const out = [];
    const max = opts.limit || Infinity;
    for (let from = 0; out.length < max; from += PAGE) {
      const to = Math.min(from + PAGE, max) - 1;
      let q = sb.from(TABLE).select('id,data').eq('path', path);
      if (opts.order) q = q.order('data->>' + opts.order[0], { ascending: opts.order[1] !== 'desc' });
      q = q.order('id', { ascending: true }).range(from, to);
      const { data, error } = await q;
      if (error) throw mapErr(error);
      out.push(...data);
      if (data.length < to - from + 1) break;
    }
    return out;
  }

  /* Lists that open together are loaded in one request (egrc_load) instead of one request each:
     ~63 parallel requests queued on the server and made eGRC slow to open. A list the batch
     can't serve (too large, ordered with a limit, or an error) loads the old way. */
  let batch = null;
  function loadBatched(path, opts) {
    if (opts.limit || opts.order) return fetchRows(path, opts);
    if (!batch) {
      const b = batch = { paths: new Map() };
      setTimeout(async () => {
        batch = null;
        let res = null;
        try {
          const { data, error } = await sb.rpc('egrc_load', { p_paths: [...b.paths.keys()] });
          if (!error && data && typeof data === 'object') res = data;
        } catch (e) { res = null; }
        b.paths.forEach((waiters, p) => {
          const rows = res && Array.isArray(res[p]) ? res[p] : null;
          waiters.forEach(([ok, fail]) => {
            if (rows) ok(rows.map((r) => ({ id: r.id, data: r.data })));
            else fetchRows(p, {}).then(ok, fail);
          });
        });
      }, 0);
    }
    return new Promise((ok, fail) => {
      if (!batch.paths.has(path)) batch.paths.set(path, []);
      batch.paths.get(path).push([ok, fail]);
    });
  }

  function snap(rows) {
    return {
      docs: rows.map((r) => ({ id: r.id, data: () => r.data || {} })),
      size: rows.length,
      metadata: { fromCache: false }
    };
  }

  /* ---------------- Firestore-style db API used by the app ---------------- */
  // A refused write was already shown on screen: reload that collection so the screen matches the database again.
  const reloadPath = (path) => { const set = listeners.get(path); if (set) set.forEach((l) => l.reload()); };
  function docRef(path, id) {
    return {
      id,
      async set(body) {
        const { error } = await sb.from(TABLE).upsert({ path, id, data: body }, { onConflict: 'path,id' });
        if (error) { reloadPath(path); throw mapErr(error); }
      },
      // the stored record now, with its version (updated_at is stamped by the database on every write)
      async get() {
        const { data, error } = await sb.from(TABLE).select('data,updated_at,updated_by').eq('path', path).eq('id', id).maybeSingle();
        if (error) throw mapErr(error);
        return { id, exists: !!data, ver: data ? data.updated_at : null, by: data ? data.updated_by : '', data: () => (data ? data.data || {} : undefined) };
      },
      // write only if the stored version is still `ver` (null: only if there is no record yet). False: someone else wrote first.
      async swap(body, ver) {
        if (ver === null) {
          const { error } = await sb.from(TABLE).insert({ path, id, data: body });
          if (!error) return true;
          if (error.code === '23505') return false;
          reloadPath(path); throw mapErr(error);
        }
        const { data, error } = await sb.from(TABLE).update({ data: body }).eq('path', path).eq('id', id).eq('updated_at', ver).select('id');
        if (error) { reloadPath(path); throw mapErr(error); }
        if (data && data.length) return true;
        const now = await this.get();
        // same version and still nothing written: the database refused the change
        if (now.exists && now.ver === ver) { reloadPath(path); throw { code: 'invalid_argument', message: 'refused' }; }
        return false;
      },
      async delete() {
        const { data, error } = await sb.from(TABLE).delete().eq('path', path).eq('id', id).select('id');
        if (error) { reloadPath(path); throw mapErr(error); }
        if (!data || !data.length) { reloadPath(path); }
      },
      async acquire(o) {
        const { data, error } = await sb.rpc('egrc_acquire', { p_path: path + '/' + id, p_holder: String((o && o.holder) || ''), p_ttl_ms: (o && o.ttlMs) || 15000 });
        if (error) throw mapErr(error);
        return { acquired: !!data };
      }
    };
  }

  function query(path, opts) {
    return {
      orderBy(field, dir) { return query(path, Object.assign({}, opts, { order: [field, dir || 'asc'] })); },
      limit(n) { return query(path, Object.assign({}, opts, { limit: n })); },
      doc(id) { return docRef(path, id); },
      async get() { return snap(await fetchRows(path, opts)); },
      onSnapshot(next, onErr) {
        const map = new Map();
        let loading = true, pending = [], timer = 0, closed = false;
        const emit = () => {
          timer = 0;
          let rows = [...map.values()];
          if (opts.order) {
            const f = opts.order[0], d = opts.order[1] === 'desc' ? -1 : 1;
            rows.sort((a, b) => { const x = (a.data || {})[f] ?? '', y = (b.data || {})[f] ?? ''; return x < y ? -d : x > y ? d : 0; });
          }
          if (opts.limit && rows.length > opts.limit) {
            rows = rows.slice(0, opts.limit);
            const keep = new Set(rows.map((r) => r.id));
            [...map.keys()].forEach((k) => { if (!keep.has(k)) map.delete(k); });
          }
          try { next(snap(rows)); } catch (e) { console.error(e); }
        };
        const schedule = () => { if (!timer && !closed) timer = setTimeout(emit, 40); };
        const apply = (type, row) => {
          if (type === 'DELETE') map.delete(row.id); else map.set(row.id, { id: row.id, data: row.data });
        };
        const l = {
          onEvent(type, row) { if (loading) pending.push([type, row]); else { apply(type, row); schedule(); } },
          reload() { load(); }
        };
        const load = async () => {
          loading = true; pending = [];
          try {
            const rows = await loadBatched(path, opts);
            map.clear(); rows.forEach((r) => map.set(r.id, r));
            pending.forEach(([t, r]) => apply(t, r));
            loading = false; pending = [];
            emit();
          } catch (e) { loading = false; if (onErr) onErr(e); }
        };
        if (!listeners.has(path)) listeners.set(path, new Set());
        listeners.get(path).add(l);
        load();
        return () => { closed = true; const s = listeners.get(path); if (s) s.delete(l); };
      }
    };
  }

  const db = {
    collection(path) { return query(path, {}); },
    doc(full) { const i = full.lastIndexOf('/'); return docRef(full.slice(0, i), full.slice(i + 1)); }
  };

  /* ---------------- user ---------------- */
  let WHO = null, SESSION_USER = null;
  const user = {
    async me() {
      const u = SESSION_USER || {};
      const md = u.user_metadata || {};
      return { id: u.id, name: md.full_name || md.name || (u.email || '').split('@')[0], email: u.email || '', isOwner: !!(WHO && WHO.isOwner) };
    },
    async can() { return true; },
    async canEdit() { if (WHO) return !!WHO.isAdmin; const r = await sb.rpc('egrc_whoami'); return !!(r.data && r.data.isAdmin); }
  };

  /* ---------------- downloads ---------------- */
  const downloads = {
    async save(o) {
      const blob = o.data instanceof Blob ? o.data : new Blob([o.data]);
      const url = URL.createObjectURL(blob);
      const a = document.createElement('a');
      a.href = url; a.download = o.filename || 'download'; document.body.appendChild(a); a.click(); a.remove();
      setTimeout(() => URL.revokeObjectURL(url), 30000);
    }
  };

  /* ---------------- assets (Supabase Storage) ---------------- */
  const uuid = () => (crypto.randomUUID ? crypto.randomUUID() : Date.now().toString(36) + Math.random().toString(36).slice(2));
  const assets = {
    async upload(file) {
      const id = uuid();
      const { error } = await sb.storage.from(BUCKET).upload(id, file, { contentType: file.type || 'application/octet-stream', upsert: false });
      if (error) throw mapErr(error);
      return { id, sizeBytes: file.size, contentType: file.type };
    },
    async delete(id) { const { error } = await sb.storage.from(BUCKET).remove([id]); if (error) throw mapErr(error); },
    async list() {
      let files = 0, bytes = 0;
      for (let off = 0; ; off += 1000) {
        const { data, error } = await sb.storage.from(BUCKET).list('', { limit: 1000, offset: off });
        if (error) throw mapErr(error);
        for (const f of data) { if (f.id) { files++; bytes += (f.metadata && f.metadata.size) || 0; } }
        if (data.length < 1000) break;
      }
      return { usage: { files, bytes, maxBytes: 1024 * 1048576 } };
    }
  };
  /* ---------------- Google Drive / Nextcloud (Edge Function egrc-files) ----------------
   * The app's storage layer calls window.EGRC_FILES when an admin has chosen Drive or
   * Nextcloud in Integrations. Ids start with "gd:" or "nc:". The function holds the
   * credentials; the browser only sends the user's Supabase session. */
  const FN = () => (CFG.supabaseUrl || '').replace(/\/+$/, '') + '/functions/v1/egrc-files';
  const LAW_FN = () => (CFG.supabaseUrl || '').replace(/\/+$/, '') + '/functions/v1/egrc-law';
  async function fnCall(body, isForm, url, what) {
    const { data } = await sb.auth.getSession();
    const tok = data && data.session && data.session.access_token;
    if (!tok) throw { code: 'revoked', message: 'Not signed in.' };
    const r = await fetch(url || FN(), { method: 'POST', headers: Object.assign({ Authorization: 'Bearer ' + tok, apikey: CFG.supabaseKey }, isForm ? {} : { 'content-type': 'application/json' }), body: isForm ? body : JSON.stringify(body) });
    if (!r.ok) { let m = (what || 'File storage') + ' error ' + r.status, code = 'unknown'; try { const j = await r.json(); m = j.error || j.message || m; if (j.error && j.code) code = j.code; } catch (e) {} if (r.status === 404 && /Requested function was not found/i.test(m)) m = (what ? 'The ' + what : 'The file storage') + ' server function is not deployed yet.'; throw { code, message: m }; }
    return r;
  }
  window.EGRC_ADMIN = {
    async invite(email, name) { return (await fnCall({ action: 'invite', email, name, redirect: redirect() })).json(); }
  };
  /* ---------------- Thai law search (Edge Function egrc-law, holds the iApp key) ---------------- */
  window.EGRC_LAW = {
    secretsUrl: 'https://supabase.com/dashboard/project/' + ((/^https:\/\/([a-z0-9]+)\./.exec(CFG.supabaseUrl || '') || [])[1] || '_') + '/functions/secrets',
    async call(tool, args) { return (await (await fnCall({ action: 'call', tool, args }, false, LAW_FN(), 'Thai law search')).json()).data; },
    async status() { return (await fnCall({ action: 'status' }, false, LAW_FN(), 'Thai law search')).json(); }
  };
  window.EGRC_FILES = {
    async upload(provider, file, o) { const fd = new FormData(); fd.append('provider', provider); fd.append('folder', (o && o.folder) || ''); fd.append('file', file, file.name); return (await fnCall(fd, true)).json(); },
    async delete(id) { await fnCall({ action: 'delete', id }); },
    async test(provider) { return (await fnCall({ action: 'test', provider })).json(); },
    async setSecret(provider, value) { await fnCall({ action: 'set-secret', provider, value }); },
    async connectGoogle() { const j = await (await fnCall({ action: 'google-start' })).json(); location.href = j.url; },
    async open(id) { return (await fnCall({ action: 'download', id })).blob(); }
  };
  // back from the Google sign-in: say how it went, and record the connected account
  (function () {
    const q = new URLSearchParams(location.search); const m = q.get('files'); if (!m) return;
    history.replaceState(null, '', location.pathname + location.hash);
    const t = setInterval(() => { if (typeof window.toast !== 'function' || typeof window.fsTest !== 'function' || !document.querySelector('#view')) return; clearInterval(t);
      if (m === 'connected') { toast('Google Drive connected. Checking the folder…'); setTimeout(() => window.fsTest(), 800); } else toast(m, 'bad'); }, 500);
    setTimeout(() => clearInterval(t), 60000);
  })();

  // attachment links in the app are "/_blob/<id>": open them through a short-lived signed URL
  // (Supabase Storage) or through the egrc-files function (Drive "gd:" / Nextcloud "nc:")
  document.addEventListener('click', (ev) => {
    const a = ev.target.closest && ev.target.closest('a[href^="/_blob/"]');
    if (!a || !sb) return;
    ev.preventDefault(); ev.stopPropagation();
    const id = a.getAttribute('href').slice('/_blob/'.length);
    const w = window.open('', '_blank');
    if (/^(gd|nc):/.test(id)) {
      window.EGRC_FILES.open(id).then((blob) => {
        const u = URL.createObjectURL(blob); if (w) w.location = u; else location.href = u; setTimeout(() => URL.revokeObjectURL(u), 120000);
      }).catch((e) => { if (w) w.close(); alertBox('Could not open the file: ' + ((e && e.message) || 'not found')); });
      return;
    }
    sb.storage.from(BUCKET).createSignedUrl(id, 300).then(({ data, error }) => {
      if (error || !data) { if (w) w.close(); alertBox('Could not open the file: ' + ((error && error.message) || 'not found')); return; }
      if (w) w.location = data.signedUrl; else location.href = data.signedUrl;
    });
  }, true);

  /* ---------------- window.claude shim ---------------- */
  function installShim() {
    window.claude = {
      async use(name) {
        if (name === 'db') return db;
        if (name === 'user') return user;
        if (name === 'downloads') return downloads;
        if (name === 'assets') return assets;
        return null; // no claude.ai connectors here: iApp goes through window.EGRC_LAW
      }
    };
  }

  /* ---------------- sign-in screen ---------------- */
  const CSS = `#egrc-auth{position:fixed;inset:0;z-index:9999;display:flex;align-items:center;justify-content:center;background:var(--bg,#eef1f0);font-family:var(--f-sans,system-ui,sans-serif);color:var(--ink,#16201d);padding:16px}
#egrc-auth .box{width:100%;max-width:380px;background:var(--panel,#fff);border:1px solid var(--line,#d8dfdc);border-radius:10px;box-shadow:var(--shadow);padding:26px}
#egrc-auth h1{font-size:19px;margin:0 0 4px}#egrc-auth p{margin:0 0 14px;color:var(--mut,#5b6863);font-size:13.5px;line-height:1.5}
#egrc-auth label{display:block;font-size:12.5px;font-weight:600;margin:10px 0 4px}
#egrc-auth input{width:100%;padding:9px 10px;border:1px solid var(--line,#d8dfdc);border-radius:6px;font:inherit;background:var(--panel2,#f7f9f8);color:inherit}
#egrc-auth button.p{width:100%;margin-top:16px;padding:10px;border:0;border-radius:6px;background:var(--acc,#0b6e63);color:var(--acc-ink,#fff);font:inherit;font-weight:600;cursor:pointer}
#egrc-auth button.p:disabled{opacity:.6;cursor:default}
#egrc-auth .links{display:flex;justify-content:space-between;gap:8px;margin-top:14px;font-size:12.5px}
#egrc-auth a{color:var(--acc,#0b6e63);cursor:pointer;text-decoration:none}#egrc-auth a:hover{text-decoration:underline}
#egrc-auth .msg{margin-top:12px;font-size:13px;padding:8px 10px;border-radius:6px;display:none}
#egrc-auth .msg.bad{display:block;background:var(--red-soft,#f7e1de);color:var(--red,#b4372b)}
#egrc-auth .msg.ok{display:block;background:var(--grn-soft,#dcefe2);color:var(--grn,#2c7444)}
#egrc-auth #ea-lang{float:right;width:auto;margin:0;padding:3px 9px;font-size:12px;background:none;color:inherit;border:1px solid var(--line,#cbd5d3);border-radius:5px;cursor:pointer}
#egrc-auth .seal{display:inline-block;font-weight:700;font-size:11px;letter-spacing:.08em;background:var(--acc,#0b6e63);color:var(--acc-ink,#fff);border-radius:5px;padding:4px 7px;margin-bottom:12px}`;
  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  /* Thai for the sign-in pages; the choice is shared with the app (egrc-lang) */
  const TH = {"Sign in": "เข้าสู่ระบบ", ". Use the email your platform admin knows you by.": " ใช้อีเมลที่ผู้ดูแลแพลตฟอร์มลงทะเบียนให้คุณ", "Email": "อีเมล", "Password": "รหัสผ่าน", "Access is by invitation.": "เข้าใช้ได้เฉพาะผู้ที่ได้รับเชิญ", "Forgot password?": "ลืมรหัสผ่าน?", "Email me a sign-in link instead": "ส่งลิงก์เข้าสู่ระบบทางอีเมลแทน", "Reset password": "ตั้งรหัสผ่านใหม่", "We will email you a link to set a new password.": "เราจะส่งลิงก์สำหรับตั้งรหัสผ่านใหม่ทางอีเมล", "Send reset link": "ส่งลิงก์", "Back to sign in": "กลับไปหน้าเข้าสู่ระบบ", "If that email has an account, a reset link is on its way.": "หากอีเมลนี้มีบัญชี ระบบกำลังส่งลิงก์ให้", "Email me a link": "ส่งลิงก์ทางอีเมล", "For people who already have an account.": "สำหรับผู้ที่มีบัญชีแล้ว", "Send sign-in link": "ส่งลิงก์เข้าสู่ระบบ", "Check your inbox for the sign-in link.": "ตรวจสอบกล่องจดหมายเพื่อเปิดลิงก์เข้าสู่ระบบ", "Set a new password": "ตั้งรหัสผ่านใหม่", "New password (at least 8 characters)": "รหัสผ่านใหม่ (อย่างน้อย 8 ตัวอักษร)", "Save password": "บันทึกรหัสผ่าน", "Enter your code": "กรอกรหัส", "Open your authenticator app and enter the 6-digit code for": "เปิดแอปยืนยันตัวตนแล้วกรอกรหัส 6 หลักของ", "Code": "รหัส", "Verify": "ยืนยัน", "Sign out": "ออกจากระบบ", "Set up your authenticator": "ตั้งค่าแอปยืนยันตัวตน", "The platform needs a second step at every sign-in. Scan this code with Microsoft Authenticator, Google Authenticator or a similar app, then enter the 6-digit code it shows.": "แพลตฟอร์มต้องยืนยันตัวตนขั้นที่สองทุกครั้งที่เข้าสู่ระบบ สแกนรหัสนี้ด้วย Microsoft Authenticator, Google Authenticator หรือแอปที่คล้ายกัน แล้วกรอกรหัส 6 หลักที่แสดง", "Or enter this key by hand:": "หรือกรอกคีย์นี้เอง:", "Turn on and continue": "เปิดใช้และดำเนินการต่อ", "Could not load": "โหลดไม่สำเร็จ", "The Supabase library did not load. Check your internet connection and reload.": "โหลดไลบรารี Supabase ไม่สำเร็จ ตรวจสอบอินเทอร์เน็ตแล้วโหลดหน้านี้ใหม่", "Database not ready": "ฐานข้อมูลยังไม่พร้อม", "Invalid login credentials": "อีเมลหรือรหัสผ่านไม่ถูกต้อง", "Invalid TOTP code entered": "รหัสไม่ถูกต้อง"};
  let th = false; try { th = localStorage.getItem('egrc-lang') === 'th'; } catch (e) { }
  const say = (t) => (th && TH[t]) || t;
  function translate() {
    root.lang = th ? 'th' : 'en';
    const w = document.createTreeWalker(root, 4); let n;
    while ((n = w.nextNode())) { const t = n.egrcEn || n.data, k = t.trim().replace(/\s+/g, ' '), name = CFG.appName || 'eGRC Platform'; n.egrcEn = t;
      if (!th) { n.data = t; continue; }
      if (TH[k]) n.data = TH[k] + (/\s$/.test(t) ? ' ' : '');
      else if (k.includes(name)) { const p = k.split(name).map((x) => TH[x] || TH[x.trim()] || ''); n.data = (p[0] ? p[0] + ' ' : '') + name + (p[1] || ''); } }
    const b = document.getElementById('ea-lang'); b.textContent = th ? 'EN' : 'ไทย'; b.lang = th ? 'en' : 'th'; b.title = th ? 'Switch to English' : 'เปลี่ยนเป็นภาษาไทย';
  }
  let root = null;
  function screen(html) {
    if (!root) {
      const st = document.createElement('style'); st.textContent = CSS; document.head.appendChild(st);
      root = document.createElement('div'); root.id = 'egrc-auth'; document.body.appendChild(root);
    }
    root.hidden = false;
    root.innerHTML = `<div class="box"><button type="button" id="ea-lang"></button><div class="seal">GRC</div>${html}<div class="msg" id="ea-msg"></div></div>`;
    document.getElementById('ea-lang').onclick = () => { th = !th; try { localStorage.setItem('egrc-lang', th ? 'th' : 'en'); } catch (e) { } translate(); };
    translate();
  }
  function msg(t, kind) { const m = document.getElementById('ea-msg'); if (m) { m.className = 'msg ' + (kind || 'bad'); m.textContent = say(t); if (m.firstChild) m.firstChild.egrcEn = t; } }
  function alertBox(t) { console.warn(t); try { if (window.toast) window.toast(t, 'bad'); } catch (e) { } }
  const redirect = () => location.origin + location.pathname;
  const val = (id) => (document.getElementById(id) || {}).value || '';
  function wire(id, fn) {
    const f = document.getElementById(id);
    f.onsubmit = async (e) => {
      e.preventDefault(); const b = f.querySelector('button.p'); b.disabled = true;
      try { await fn(); } catch (err) { msg((err && err.message) || String(err)); } finally { b.disabled = false; }
    };
  }
  const title = () => esc(CFG.appName || 'eGRC Platform');

  function showSignIn(note) {
    screen(`<h1>Sign in</h1><p>${title()}. Use the email your platform admin knows you by.</p>
      <form id="ea-f"><label>Email</label><input id="ea-e" type="email" autocomplete="username" required>
      <label>Password</label><input id="ea-p" type="password" autocomplete="current-password" required>
      <button class="p">Sign in</button></form>
      <div class="links"><span>Access is by invitation.</span><a id="ea-fg">Forgot password?</a></div>
      <div class="links"><a id="ea-ml">Email me a sign-in link instead</a></div>`);
    if (note) msg(note, 'ok');
    document.getElementById('ea-fg').onclick = showForgot;
    document.getElementById('ea-ml').onclick = showMagic;
    wire('ea-f', async () => {
      const { error } = await sb.auth.signInWithPassword({ email: val('ea-e').trim(), password: val('ea-p') });
      if (error) throw error;
    });
  }
  function showForgot() {
    screen(`<h1>Reset password</h1><p>We will email you a link to set a new password.</p>
      <form id="ea-f"><label>Email</label><input id="ea-e" type="email" required><button class="p">Send reset link</button></form>
      <div class="links"><a id="ea-bk">Back to sign in</a></div>`);
    document.getElementById('ea-bk').onclick = () => showSignIn();
    wire('ea-f', async () => {
      const { error } = await sb.auth.resetPasswordForEmail(val('ea-e').trim(), { redirectTo: redirect() });
      if (error) throw error; msg('If that email has an account, a reset link is on its way.', 'ok');
    });
  }
  function showMagic() {
    screen(`<h1>Email me a link</h1><p>For people who already have an account.</p>
      <form id="ea-f"><label>Email</label><input id="ea-e" type="email" required><button class="p">Send sign-in link</button></form>
      <div class="links"><a id="ea-bk">Back to sign in</a></div>`);
    document.getElementById('ea-bk').onclick = () => showSignIn();
    wire('ea-f', async () => {
      const { error } = await sb.auth.signInWithOtp({ email: val('ea-e').trim(), options: { shouldCreateUser: false, emailRedirectTo: redirect() } });
      if (error) throw error; msg('Check your inbox for the sign-in link.', 'ok');
    });
  }
  function showNewPassword() {
    screen(`<h1>Set a new password</h1><form id="ea-f"><label>New password (at least 8 characters)</label><input id="ea-p" type="password" minlength="8" autocomplete="new-password" required><button class="p">Save password</button></form>`);
    wire('ea-f', async () => {
      const { error } = await sb.auth.updateUser({ password: val('ea-p') });
      if (error) throw error; location.replace(redirect());
    });
  }
  /* ---------------- multi-factor sign-in (authenticator app) ---------------- */
  async function needMfa() {
    const { data, error } = await sb.auth.mfa.getAuthenticatorAssuranceLevel();
    if (error) throw error;
    return data.currentLevel !== 'aal2';
  }
  // Some networks send consecutive requests from different addresses, which Supabase
  // reports as an IP mismatch between challenge and verify: try again a few times.
  async function mfaVerify(factorId, code) {
    let r;
    for (let i = 0; i < 4; i++) {
      r = await sb.auth.mfa.challengeAndVerify({ factorId, code });
      if (!r.error || !/IP address/i.test(r.error.message || '')) return r;
    }
    return r;
  }
  async function showMfa(done) {
    const { data, error } = await sb.auth.mfa.listFactors();
    if (error) throw error;
    const f = (data.totp || []).find((x) => x.status === 'verified');
    if (f) {
      screen(`<h1>Enter your code</h1><p>Open your authenticator app and enter the 6-digit code for ${title()}.</p>
        <form id="ea-f"><label>Code</label><input id="ea-c" inputmode="numeric" autocomplete="one-time-code" pattern="[0-9]{6}" maxlength="6" required><button class="p">Verify</button></form>
        <div class="links"><a onclick="egrcSignOut()">Sign out</a></div>`);
      wire('ea-f', async () => {
        const { error: e } = await mfaVerify(f.id, val('ea-c').trim());
        if (e) throw e; done();
      });
      return;
    }
    for (const old of (data.all || []).filter((x) => x.status !== 'verified')) await sb.auth.mfa.unenroll({ factorId: old.id }).catch(() => {});
    const en = await sb.auth.mfa.enroll({ factorType: 'totp', friendlyName: 'Authenticator ' + new Date().toISOString().slice(0, 10) });
    if (en.error) throw en.error;
    const qr = String(en.data.totp.qr_code || '');
    screen(`<h1>Set up your authenticator</h1><p>The platform needs a second step at every sign-in. Scan this code with Microsoft Authenticator, Google Authenticator or a similar app, then enter the 6-digit code it shows.</p>
      ${/^data:image\//.test(qr) ? `<img alt="QR code" src="${esc(qr)}" style="width:180px;height:180px;display:block;margin:0 auto 8px;background:#fff">` : ''}
      <p style="font-size:12px;word-break:break-all">Or enter this key by hand: <b>${esc(en.data.totp.secret)}</b></p>
      <form id="ea-f"><label>Code</label><input id="ea-c" inputmode="numeric" autocomplete="one-time-code" pattern="[0-9]{6}" maxlength="6" required><button class="p">Turn on and continue</button></form>
      <div class="links"><a onclick="egrcSignOut()">Sign out</a></div>`);
    wire('ea-f', async () => {
      const { error: e } = await mfaVerify(en.data.id, val('ea-c').trim());
      if (e) throw e; done();
    });
  }
  function showSetup() {
    screen(`<h1>Almost there</h1><p>This copy of the platform is not connected to a database yet. Open <code>config.js</code> and fill in the Supabase <b>Project URL</b> and <b>publishable (anon) key</b>, then reload.</p>`);
  }

  /* ---------------- start ---------------- */
  window.egrcSignOut = async function () { try { await sb.auth.signOut(); } finally { location.replace(redirect()); } };

  window.EGRC_START = async function (boot) {
    if (!window.supabase || !window.supabase.createClient) { screen('<h1>Could not load</h1><p>The Supabase library did not load. Check your internet connection and reload.</p>'); return; }
    if (!CFG.supabaseUrl || !CFG.supabaseKey) { showSetup(); return; }
    if (/service_role|sb_secret_/.test(CFG.supabaseKey) || /"role":"service_role"/.test(safeJwt(CFG.supabaseKey))) {
      screen('<h1>Wrong key</h1><p>config.js holds a secret / service_role key. Replace it with the publishable (anon) key and rotate the secret key in Supabase now.</p>'); return;
    }
    const recovery = /type=(recovery|invite)/.test(location.hash);
    sb = window.supabase.createClient(CFG.supabaseUrl, CFG.supabaseKey, { auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: true } });
    window.egrcSupabase = sb;
    let booted = false;
    const go = async (session) => {
      if (booted || !session) return;
      booted = true;
      SESSION_USER = session.user;
      try {
        if (await needMfa()) { booted = false; await showMfa(async () => { const s2 = (await sb.auth.getSession()).data.session; go(s2); }); return; }
        const r = await sb.rpc('egrc_whoami');
        if (r.error) throw r.error;
        WHO = r.data;
      } catch (e) {
        booted = false;
        screen(`<h1>Database not ready</h1><p>Signed in, but the database did not answer: ${esc(e.message || e)}. Check that <code>supabase/setup.sql</code> was run in the SQL Editor.</p><div class="links"><a onclick="egrcSignOut()">Sign out</a></div>`);
        return;
      }
      if (root) root.hidden = true;
      installShim();
      startRealtime();
      boot();
    };
    sb.auth.onAuthStateChange((event, session) => {
      if (event === 'PASSWORD_RECOVERY') { showNewPassword(); return; }
      if (event === 'SIGNED_OUT') { location.replace(redirect()); return; }
      if (session && (event === 'SIGNED_IN' || event === 'INITIAL_SESSION')) {
        if (recovery) { showNewPassword(); return; }
        setTimeout(() => go(session), 0); // never await Supabase calls inside this callback
      }
      if (session) SESSION_USER = session.user;
    });
    const { data } = await sb.auth.getSession();
    if (recovery && data.session) showNewPassword();
    else if (!data.session) showSignIn();
  };
  function safeJwt(k) { try { return atob(k.split('.')[1].replace(/-/g, '+').replace(/_/g, '/')); } catch (e) { return ''; } }
})();
