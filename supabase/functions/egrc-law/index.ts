// eGRC Platform: Thai law search proxy (Supabase Edge Function "egrc-law").
//
// Calls the iApp Thai Legal Data API without its key ever reaching the browser.
// The browser sends the user's Supabase session. This function checks, with that
// same session, that the user is active (MFA passed), holds the "Thai law search"
// right in Regulatory (or is a platform admin), and that an admin has switched
// iApp on in Integrations. It holds no service-role access.
//
// Deploy with JWT verification OFF (as egrc-files); every request is checked here.
//
// Function secrets (Supabase → Edge Functions → Secrets):
//   IAPP_API_KEY    key from https://iapp.co.th/control/api-keys
//   EGRC_APP_URL    optional, this site's address, e.g. https://YOUR-OWNER.github.io/eGRC/
//   EGRC_EXTRA_ORIGINS optional, other site origins to allow, comma-separated (used while moving)
// SUPABASE_URL and SUPABASE_ANON_KEY are provided by Supabase.
//
// API reference: https://www.iapp.co.th/docs/data/legal/thai-legal
// Cost: 0.1 IC a call; the law list and the status check are free.

import { createClient, SupabaseClient } from 'npm:@supabase/supabase-js@2';

const SB_URL = Deno.env.get('SUPABASE_URL')!;
const ANON = Deno.env.get('SUPABASE_ANON_KEY')!;
const APP_URL = Deno.env.get('EGRC_APP_URL') || '';
const API = (Deno.env.get('IAPP_API_BASE') || 'https://api.iapp.co.th') + '/v3/store/data/thai-legal';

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
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...CORS, 'content-type': 'application/json' } });
class HttpErr extends Error { constructor(public status: number, public code: string, msg: string) { super(msg); } }
const fail = (status: number, code: string, msg: string): never => { throw new HttpErr(status, code, msg); };

/* ---------- who is calling ---------- */
async function caller(req: Request) {
  const auth = req.headers.get('authorization') || '';
  if (!auth.startsWith('Bearer ')) fail(401, 'signed_out', 'Not signed in.');
  const u: SupabaseClient = createClient(SB_URL, ANON, { global: { headers: { Authorization: auth } }, auth: { persistSession: false } });
  const { data: me, error } = await u.rpc('egrc_whoami');
  if (error || !me) fail(401, 'signed_out', 'Not signed in.');
  if (!me.isActive) fail(403, 'forbidden', 'Your access to the platform is not active.');
  // Row-level security lets everyone read their own member record.
  const rec = async (path: string, id: string) => {
    const { data, error: e } = await u.from('egrc_records').select('data').eq('path', path).eq('id', id).maybeSingle();
    if (e) fail(502, 'database', 'Could not check your access. Try again.');
    return data?.data || {};
  };
  if (!me.isAdmin) {
    const eff = (await rec('members', me.id)).eff?.lrc;
    if (!Array.isArray(eff) || !eff.includes('research')) fail(403, 'forbidden', 'You need the "Thai law search" right in Regulatory.');
  }
  const cfg = (await rec('config', 'integrations')).iapp || {};
  return { isAdmin: !!me.isAdmin, enabled: !!cfg.enabled, tools: Array.isArray(cfg.tools) ? cfg.tools as string[] : [] };
}

/* ---------- iApp ---------- */
async function iapp(path: string, o: { query?: Record<string, string>; body?: unknown } = {}) {
  const key = (Deno.env.get('IAPP_API_KEY') || '').trim();
  if (!key) fail(503, 'no_key', 'The iApp key is not set yet. A platform admin adds IAPP_API_KEY in Supabase.');
  const url = API + path + (o.query ? '?' + new URLSearchParams(o.query) : '');
  let r: Response, text: string;
  try {
    r = await fetch(url, {
      method: o.body ? 'POST' : 'GET',
      headers: { apikey: key, ...(o.body ? { 'content-type': 'application/json' } : {}) },
      body: o.body ? JSON.stringify(o.body) : undefined,
      signal: AbortSignal.timeout(90_000),
    });
    text = await r.text();
  } catch (e) {
    return (e as Error).name === 'TimeoutError' ? fail(504, 'timeout', 'iApp took too long to answer. Try again.') : fail(502, 'unreachable', 'iApp could not be reached. Try again later.');
  }
  if (!r.ok) {
    console.error('iApp', r.status, path, [401, 403].includes(r.status) ? '' : text.slice(0, 300)); // a refusal may repeat the key, so it is not logged
    if (r.status === 401 || r.status === 403) fail(502, 'bad_key', 'iApp refused the key. A platform admin checks IAPP_API_KEY in Supabase.');
    if (r.status === 402) fail(402, 'no_credit', 'The iApp account has no credits left. Top up at iapp.co.th.');
    if (r.status === 429) {
      const day = /UNPAID_DAILY_LIMIT/.test(text) || r.headers.get('x-ratelimit-remaining-day') === '0';
      fail(429, day ? 'daily_limit' : 'rate_limit', day ? 'The iApp daily limit is reached. It resets at 07:00 Thailand time.' : 'Too many searches at once. Wait a minute and try again.');
    }
    fail(502, 'iapp', 'iApp answered with an error (' + r.status + ').');
  }
  try { return JSON.parse(text); } catch { return fail(502, 'iapp', 'iApp sent an answer that could not be read.'); }
}

/* ---------- tools (same names and arguments as the iApp connector) ---------- */
type Args = Record<string, unknown>;
function str(a: Args, k: string, max: number, what: string) {
  const v = String(a[k] ?? '').trim();
  if (!v) fail(400, 'bad_request', 'Enter ' + what + '.');
  if (v.length > max) fail(400, 'bad_request', 'Too long: ' + what + ' can be up to ' + max + ' characters.');
  return v;
}
const topK = (a: Args, d: number) => Math.min(Math.max(Math.trunc(Number(a.top_k)) || d, 1), 20);
const TOOLS: Record<string, (a: Args) => Promise<unknown>> = {
  iapp_thai_law_list: () => iapp('/laws'),
  iapp_thai_law_search: (a) => iapp('/search', { body: { query: str(a, 'query', 500, 'a search'), top_k: topK(a, 8) } }),
  iapp_thai_law_section: (a) => iapp('/section', { query: { law: str(a, 'law', 400, 'the law title'), section: str(a, 'section', 40, 'the section') } }),
  iapp_thai_legal_ask: (a) => iapp('/ask', { body: { question: str(a, 'question', 1000, 'a question'), include_deka: true, max_tokens: 2048 } }),
  iapp_thai_deka_search: (a) => iapp('/deka/search', { body: { query: str(a, 'query', 500, 'a search'), top_k: topK(a, 5) } }),
  iapp_thai_deka_get: (a) => iapp('/deka/' + encodeURIComponent(str(a, 'case_id', 40, 'the decision number').replace(/\//g, '-')), { query: { include: 'body' } }),
};

async function handle(req: Request): Promise<Response> {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') fail(405, 'bad_request', 'Use POST.');
  const body = await req.json().catch(() => ({})) || {};
  const me = await caller(req);
  if (body.action === 'status') { // free: checks the key works
    if (!me.isAdmin) fail(403, 'forbidden', 'Platform admins only.');
    await iapp('/meta');
    return json({ ok: true });
  }
  if (body.action !== 'call') fail(400, 'bad_request', 'Unknown action.');
  if (!me.enabled) fail(403, 'off', 'Thai law search is switched off in Integrations.');
  const tool = String(body.tool || '');
  if (!Object.hasOwn(TOOLS, tool)) fail(400, 'bad_request', 'Unknown tool.');
  if (me.tools.length && !me.tools.includes(tool)) fail(403, 'off', 'This search is switched off in Integrations.');
  return json({ data: await TOOLS[tool](body.args && typeof body.args === 'object' ? body.args : {}) });
}

Deno.serve(async (req) => withOrigin(req, await serve(req)));

async function serve(req: Request): Promise<Response> {
  try { return await handle(req); }
  catch (e) {
    if (e instanceof HttpErr) return json({ error: e.message, code: e.code }, e.status);
    console.error(e); return json({ error: 'Something went wrong on the server.', code: 'server' }, 500);
  }
}
