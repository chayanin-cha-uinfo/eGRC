// eGRC Platform: file storage proxy and admin helper (Supabase Edge Function "egrc-files").
// Also sends user invitations for platform admins (action "invite"), since sign-up is invitation-only.
//
// Lets the platform store uploads in Google Drive or Nextcloud without any
// credential reaching the browser. The browser sends the user's Supabase
// session; this function checks the user is an active member (admin for the
// settings actions), reads the storage setting from egrc_records
// (config/integrations → storage), and talks to Drive or Nextcloud with
// credentials it keeps encrypted in public.egrc_secrets.
//
// Deploy with JWT verification OFF (the Google sign-in callback arrives
// without a Supabase session); every other action checks the session itself.
//
// Function secrets (Supabase → Edge Functions → Secrets):
//   EGRC_SECRET_KEY       32+ random characters, encrypts stored credentials
//   EGRC_APP_URL          this site's address, e.g. https://YOUR-OWNER.github.io/eGRC/
//   EGRC_EXTRA_ORIGINS    optional, other site origins to allow, comma-separated (used while moving)
//   GOOGLE_CLIENT_ID      OAuth client (type "Web application")
//   GOOGLE_CLIENT_SECRET
// SUPABASE_URL, SUPABASE_ANON_KEY and SUPABASE_SERVICE_ROLE_KEY are provided by Supabase.

import { createClient, SupabaseClient } from 'npm:@supabase/supabase-js@2';

const SB_URL = Deno.env.get('SUPABASE_URL')!;
const ANON = Deno.env.get('SUPABASE_ANON_KEY')!;
const SERVICE = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
const KEY = Deno.env.get('EGRC_SECRET_KEY') || '';
const APP_URL = Deno.env.get('EGRC_APP_URL') || '';
const G_ID = Deno.env.get('GOOGLE_CLIENT_ID') || '';
const G_SECRET = Deno.env.get('GOOGLE_CLIENT_SECRET') || '';
const SELF = SB_URL + '/functions/v1/egrc-files';
const MAX = 20 * 1024 * 1024;

const admin = createClient(SB_URL, SERVICE, { auth: { persistSession: false } });

// Browser origins allowed to call this function: the origin of EGRC_APP_URL first, then any listed in
// EGRC_EXTRA_ORIGINS (comma-separated), for example the old address while the site moves to a new one.
// The old personal-account address is used only when neither secret is set.
const ORIGINS = [APP_URL, ...(Deno.env.get('EGRC_EXTRA_ORIGINS') || '').split(',')]
  .map((u) => { try { return u.trim() ? new URL(u.trim()).origin : ''; } catch { return ''; } })
  .filter((o, i, a) => o && a.indexOf(o) === i);
if (!ORIGINS.length) ORIGINS.push('https://chayanin-cha-uinfo.github.io');
// Answer with the caller's origin when it is on the list, so two addresses can work at once.
function withOrigin(req: Request, res: Response): Response {
  const o = req.headers.get('origin');
  if (!o || o === ORIGINS[0] || !ORIGINS.includes(o)) return res;
  const h = new Headers(res.headers); h.set('Access-Control-Allow-Origin', o);
  return new Response(res.body, { status: res.status, statusText: res.statusText, headers: h });
}

const CORS = {
  'Access-Control-Allow-Origin': ORIGINS[0],
  'Vary': 'Origin',
  'Access-Control-Allow-Headers': 'authorization, apikey, content-type, x-client-info',
  'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
  'Access-Control-Expose-Headers': 'content-disposition',
};
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...CORS, 'content-type': 'application/json' } });
class HttpErr extends Error { constructor(public status: number, msg: string) { super(msg); } }
const fail = (status: number, msg: string): never => { throw new HttpErr(status, msg); };

/* ---------- crypto: AES-GCM for stored credentials, HMAC for OAuth state ---------- */
const te = new TextEncoder(), td = new TextDecoder();
const b64 = (u: Uint8Array) => btoa(String.fromCharCode(...u));
const unb64 = (s: string) => Uint8Array.from(atob(s), c => c.charCodeAt(0));
async function aesKey() {
  if (KEY.length < 32) fail(500, 'EGRC_SECRET_KEY is not set on the function.');
  const h = await crypto.subtle.digest('SHA-256', te.encode(KEY));
  return crypto.subtle.importKey('raw', h, 'AES-GCM', false, ['encrypt', 'decrypt']);
}
async function seal(v: string) { const iv = crypto.getRandomValues(new Uint8Array(12)); const c = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, await aesKey(), te.encode(v))); return b64(iv) + '.' + b64(c); }
async function open(v: string) { const [iv, c] = v.split('.'); return td.decode(await crypto.subtle.decrypt({ name: 'AES-GCM', iv: unb64(iv) }, await aesKey(), unb64(c))); }
function sameStr(a: string, b: string) { if (a.length !== b.length) return false; let d = 0; for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i); return d === 0; }
async function hmac(v: string) { const k = await crypto.subtle.importKey('raw', te.encode(KEY + ':state'), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']); return b64(new Uint8Array(await crypto.subtle.sign('HMAC', k, te.encode(v)))).replace(/[+/=]/g, ''); }

async function getSecret(name: string) { const { data } = await admin.from('egrc_secrets').select('value').eq('name', name).maybeSingle(); return data ? await open(data.value) : null; }
async function putSecret(name: string, value: string) { const { error } = await admin.from('egrc_secrets').upsert({ name, value: await seal(value), updated_at: new Date().toISOString() }); if (error) fail(500, error.message); }

/* ---------- who is calling, and the storage setting ---------- */
async function caller(req: Request, needAdmin = false) {
  const auth = req.headers.get('authorization') || '';
  if (!auth.startsWith('Bearer ')) fail(401, 'Not signed in.');
  const u: SupabaseClient = createClient(SB_URL, ANON, { global: { headers: { Authorization: auth } }, auth: { persistSession: false } });
  const { data, error } = await u.rpc('egrc_whoami');
  if (error || !data) fail(401, 'Not signed in.');
  if (!data.isActive) fail(403, 'Your access to the platform is not active.');
  if (needAdmin && !data.isAdmin) fail(403, 'Platform admins only.');
  return data;
}
type Store = { provider?: string; byModule?: boolean; gdrive?: { folderId?: string; sharedDrive?: boolean }; nextcloud?: { url?: string; user?: string; folder?: string } };
async function setting(): Promise<Store> {
  const { data } = await admin.from('egrc_records').select('data').eq('path', 'config').eq('id', 'integrations').maybeSingle();
  return (data?.data?.storage || {}) as Store;
}
// Only files uploaded through this function can be opened or removed through it.
async function registered(id: string) {
  const { data } = await admin.from('egrc_files').select('id,uploaded_by').eq('id', id).maybeSingle();
  return data as { id: string; uploaded_by: string | null } | null;
}
// a file may be read or removed only if a platform record refers to it
async function referenced(id: string) {
  const { count } = await admin.from('egrc_records').select('id', { count: 'exact', head: true }).eq('path', 'attachments').eq('data->>assetId', id);
  return count || 0;
}
const safeName = (s: string) => s.replace(/[\\/:*?"<>|\x00-\x1f]+/g, '-').trim().slice(0, 150) || 'file';

/* ---------- Google Drive ---------- */
async function gToken() {
  const rt = await getSecret('gdrive_refresh_token'); if (!rt) fail(400, 'Google Drive is not connected. A platform admin presses Connect Google in Integrations.');
  const r = await fetch('https://oauth2.googleapis.com/token', { method: 'POST', body: new URLSearchParams({ client_id: G_ID, client_secret: G_SECRET, refresh_token: rt!, grant_type: 'refresh_token' }) });
  const j = await r.json(); if (!r.ok) fail(502, 'Google refused the stored sign-in (' + (j.error || r.status) + '). Reconnect Google.');
  return j.access_token as string;
}
const GD = 'https://www.googleapis.com/drive/v3', GU = 'https://www.googleapis.com/upload/drive/v3';
async function gFetch(tok: string, url: string, init: RequestInit = {}) {
  const r = await fetch(url, { ...init, headers: { ...(init.headers || {}), Authorization: 'Bearer ' + tok } });
  if (!r.ok) { const t = await r.text(); fail(r.status === 404 ? 404 : 502, 'Google Drive: ' + (t.match(/"message":\s*"([^"]+)"/)?.[1] || r.status)); }
  return r;
}
async function gFolder(tok: string, parent: string, name: string) {
  if (!name) return parent;
  const q = `'${parent}' in parents and name = '${name.replace(/['\\]/g, '\\$&')}' and mimeType = 'application/vnd.google-apps.folder' and trashed = false`;
  const l = await (await gFetch(tok, `${GD}/files?q=${encodeURIComponent(q)}&fields=files(id)&supportsAllDrives=true&includeItemsFromAllDrives=true`)).json();
  if (l.files?.length) return l.files[0].id as string;
  const c = await (await gFetch(tok, `${GD}/files?supportsAllDrives=true&fields=id`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ name, mimeType: 'application/vnd.google-apps.folder', parents: [parent] }) })).json();
  return c.id as string;
}
async function gUpload(s: Store, file: File, folder: string) {
  const root = s.gdrive?.folderId || fail(400, 'Choose the Drive folder in Integrations first.');
  const tok = await gToken(); const parent = await gFolder(tok, root!, s.byModule === false ? '' : safeName(folder));
  const meta = { name: safeName(file.name), parents: [parent] };
  const fd = new FormData(); fd.append('metadata', new Blob([JSON.stringify(meta)], { type: 'application/json' })); fd.append('file', file);
  const j = await (await gFetch(tok, `${GU}/files?uploadType=multipart&supportsAllDrives=true&fields=id,size,mimeType`, { method: 'POST', body: fd })).json();
  return { id: 'gd:' + j.id, sizeBytes: +j.size || file.size, contentType: j.mimeType || file.type };
}
const gId = (id: string) => /^gd:([A-Za-z0-9_-]+)$/.exec(id)?.[1] || fail(400, 'Bad file id.');

/* ---------- Nextcloud (WebDAV + app password) ---------- */
async function nc(s: Store) {
  const n = s.nextcloud || {}; if (!n.url || !n.user) fail(400, 'Enter the Nextcloud address and username in Integrations first.');
  if (!/^https:\/\//i.test(n.url!)) fail(400, 'The Nextcloud address must start with https://');
  const pw = await getSecret('nextcloud_app_password'); if (!pw) fail(400, 'Set the Nextcloud app password in Integrations first.');
  const base = n.url!.replace(/\/+$/, '') + '/remote.php/dav/files/' + encodeURIComponent(n.user!);
  return { base, root: (n.folder || '/eGRC').replace(/\/+$/, ''), auth: 'Basic ' + btoa(n.user + ':' + pw) };
}
const encPath = (p: string) => p.split('/').map(encodeURIComponent).join('/');
async function ncFetch(c: { base: string; auth: string }, path: string, init: RequestInit = {}, ok: number[] = []) {
  const r = await fetch(c.base + encPath(path), { ...init, headers: { ...(init.headers || {}), Authorization: c.auth } });
  if (!r.ok && !ok.includes(r.status)) fail(r.status === 404 ? 404 : r.status === 401 ? 502 : 502, 'Nextcloud answered ' + r.status + (r.status === 401 ? ' (check the username and app password)' : ''));
  return r;
}
async function ncMkdirs(c: { base: string; auth: string }, path: string) {
  let cur = ''; for (const part of path.split('/').filter(Boolean)) { cur += '/' + part; await ncFetch(c, cur, { method: 'MKCOL' }, [405]); } // 405 = already exists
}
async function ncUpload(s: Store, file: File, folder: string) {
  const c = await nc(s); const dir = c.root + (s.byModule === false || !folder ? '' : '/' + safeName(folder));
  await ncMkdirs(c, dir);
  const rel = dir + '/' + crypto.randomUUID().slice(0, 8) + ' ' + safeName(file.name);
  await ncFetch(c, rel, { method: 'PUT', headers: { 'content-type': file.type || 'application/octet-stream' }, body: file.stream() });
  return { id: 'nc:' + rel, sizeBytes: file.size, contentType: file.type };
}
const ncPath = (id: string, root: string) => { const p = id.slice(3); if (!id.startsWith('nc:/') || p.includes('..') || !p.startsWith(root + '/')) fail(400, 'Bad file id.'); return p; };

/* ---------- actions ---------- */
async function handle(req: Request): Promise<Response> {
  const url = new URL(req.url);
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });

  // Google sign-in callback (no Supabase session: the state is signed instead)
  if (req.method === 'GET' && url.searchParams.get('action') === 'google-callback') {
    const back = (msg: string) => Response.redirect((APP_URL || '/') + '?files=' + encodeURIComponent(msg) + '#adm-integrations', 302);
    const [uid, ts, sig] = (url.searchParams.get('state') || '').split('.');
    if (!uid || !ts || !sameStr(sig, await hmac(uid + '.' + ts)) || Date.now() - +ts > 10 * 60 * 1000) return back('Google sign-in expired. Try again.');
    if (url.searchParams.get('error')) return back('Google sign-in was cancelled.');
    const r = await fetch('https://oauth2.googleapis.com/token', { method: 'POST', body: new URLSearchParams({ code: url.searchParams.get('code') || '', client_id: G_ID, client_secret: G_SECRET, redirect_uri: SELF + '?action=google-callback', grant_type: 'authorization_code' }) });
    const j = await r.json(); if (!r.ok || !j.refresh_token) return back('Google did not return a sign-in. Try again.');
    await putSecret('gdrive_refresh_token', j.refresh_token);
    const who = await (await fetch('https://www.googleapis.com/oauth2/v3/userinfo', { headers: { Authorization: 'Bearer ' + j.access_token } })).json();
    await putSecret('gdrive_account', who.email || 'Google account');
    return back('connected');
  }

  const ct = req.headers.get('content-type') || '';
  if (ct.startsWith('multipart/form-data')) { // upload
    const me = await caller(req);
    const fd = await req.formData(); const file = fd.get('file'); const provider = String(fd.get('provider') || '');
    if (!(file instanceof File)) fail(400, 'No file.'); const f = file as File;
    if (f.size > MAX) fail(413, 'Files can be up to 20 MB.');
    const s = await setting(); if (s.provider !== provider) fail(409, 'The storage setting changed. Reload the page and try again.');
    const folder = String(fd.get('folder') || '');
    const up = provider === 'gdrive' ? await gUpload(s, f, folder) : provider === 'nextcloud' ? await ncUpload(s, f, folder) : fail(400, 'Unknown provider.');
    const { error } = await admin.from('egrc_files').insert({ id: (up as { id: string }).id, uploaded_by: me.id }); if (error) fail(500, error.message);
    return json(up);
  }

  const body = await req.json().catch(() => ({}));
  const act = body.action as string, id = String(body.id || '');
  const me = await caller(req, ['test', 'set-secret', 'google-start', 'invite'].includes(act)); // signed-in, active (and admin where needed) before anything else
  const s = await setting();
  switch (act) {
    case 'download': {
      if (!await registered(id) || !await referenced(id)) fail(404, 'File not found.');
      let r: Response;
      if (id.startsWith('gd:')) r = await gFetch(await gToken(), `${GD}/files/${gId(id)}?alt=media&supportsAllDrives=true`);
      else if (id.startsWith('nc:')) { const c = await nc(s); r = await ncFetch(c, ncPath(id, c.root)); }
      else fail(400, 'Bad file id.');
      return new Response(r!.body, { headers: { ...CORS, 'content-type': r!.headers.get('content-type') || 'application/octet-stream' } });
    }
    case 'delete': { // the app removes the attachment record first; only unreferenced files are removed
      const reg = await registered(id); if (!reg) fail(404, 'File not found.');
      if (reg!.uploaded_by !== me.id && !me.isAdmin) fail(403, 'Only the person who uploaded a file, or a platform admin, can remove it.');
      if (await referenced(id)) return json({ ok: true, kept: true });
      if (id.startsWith('gd:')) await gFetch(await gToken(), `${GD}/files/${gId(id)}?supportsAllDrives=true`, { method: 'PATCH', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ trashed: true }) });
      else if (id.startsWith('nc:')) { const c = await nc(s); await ncFetch(c, ncPath(id, c.root), { method: 'DELETE' }, [404]); }
      await admin.from('egrc_files').delete().eq('id', id);
      return json({ ok: true });
    }
    case 'test': {
      if (body.provider === 'gdrive') {
        const tok = await gToken(); const f = await (await gFetch(tok, `${GD}/files/${s.gdrive?.folderId}?fields=name,capabilities(canAddChildren)&supportsAllDrives=true`)).json();
        if (!f.capabilities?.canAddChildren) fail(403, 'The connected Google account cannot add files to that folder.');
        return json({ account: await getSecret('gdrive_account'), msg: 'Folder "' + f.name + '"' });
      }
      if (body.provider === 'nextcloud') { const c = await nc(s); await ncMkdirs(c, c.root); return json({ secretSet: true, msg: 'Folder ' + c.root }); }
      fail(400, 'Unknown provider.');
    }
    case 'set-secret': {
      if (body.provider !== 'nextcloud' || typeof body.value !== 'string' || !body.value || body.value.length > 200) fail(400, 'Enter the app password.');
      await putSecret('nextcloud_app_password', body.value); return json({ ok: true });
    }
    case 'google-start': {
      if (!G_ID || !G_SECRET) fail(500, 'GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET are not set on the function.');
      const st = (me.id || 'admin') + '.' + Date.now(); const state = st + '.' + await hmac(st);
      const u = new URL('https://accounts.google.com/o/oauth2/v2/auth');
      Object.entries({ client_id: G_ID, redirect_uri: SELF + '?action=google-callback', response_type: 'code', access_type: 'offline', prompt: 'consent', include_granted_scopes: 'true', scope: 'https://www.googleapis.com/auth/drive openid email', state }).forEach(([k, v]) => u.searchParams.set(k, v));
      return json({ url: u.toString() });
    }
    case 'invite': {
      const email = String(body.email || '').trim().toLowerCase(), name = String(body.name || '').trim().slice(0, 120);
      if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email) || !name) fail(400, 'Enter a name and a valid email.');
      // The invitation link must only ever lead back to this platform, so the address comes from the
      // function's own setting and never from the request.
      if (!APP_URL) fail(500, 'EGRC_APP_URL is not set on the function. Set it before sending invitations.');
      const { data, error } = await admin.auth.admin.inviteUserByEmail(email, { data: { full_name: name }, redirectTo: APP_URL });
      if (error) fail(400, /already/i.test(error.message) ? 'That email already has an account.' : error.message);
      const uid = data.user!.id;
      const { error: e2 } = await admin.from('egrc_records').upsert({ path: 'members', id: uid, data: { name, email, platformRole: 'member', status: 'active', modules: {}, invitedBy: me.id, invitedAt: new Date().toISOString() } });
      if (e2) fail(500, e2.message);
      return json({ id: uid });
    }
  }
  return fail(400, 'Unknown action.');
}

Deno.serve(async (req) => withOrigin(req, await serve(req)));

async function serve(req: Request): Promise<Response> {
  try { return await handle(req); }
  catch (e) { const st = e instanceof HttpErr ? e.status : 500; return json({ error: (e as Error).message || 'error' }, st); }
}
