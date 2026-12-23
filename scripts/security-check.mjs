#!/usr/bin/env node
// eGRC Platform: pre-release security checks. Runs in CI on every pull request and push to main.
// No dependencies, so nothing extra is downloaded. Usage: node scripts/security-check.mjs
//
// 1. config.js holds only a publishable (or legacy anon) key, never a secret or service_role key.
// 2. index.html and confirm.html carry a Content-Security-Policy whose connect-src is pinned to the
//    Supabase project in config.js (no *.supabase.co wildcard).
// 3. No tracked file contains something that looks like a live credential.
import { readFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';

const fails = [];
const fail = (m) => fails.push(m);

// ---------- 1. config.js ----------
const cfg = readFileSync('config.js', 'utf8');
const url = (cfg.match(/supabaseUrl:\s*'([^']*)'/) || [])[1] || '';
const key = (cfg.match(/supabaseKey:\s*'([^']*)'/) || [])[1] || '';
let host = '';
try { host = new URL(url).host; } catch { fail('config.js: supabaseUrl is not a valid URL.'); }
if (host && !/^[a-z0-9]{20}\.supabase\.co$/.test(host)) fail(`config.js: supabaseUrl host "${host}" is not a Supabase project host.`);
if (/sb_secret_/.test(cfg)) fail('config.js: contains a Supabase SECRET key. Remove it and rotate the key now.');
if (key.startsWith('eyJ')) {
  try {
    const payload = JSON.parse(Buffer.from(key.split('.')[1], 'base64url').toString());
    if (payload.role !== 'anon') fail(`config.js: the JWT key has role "${payload.role}". Only the anon (publishable) key is allowed. Rotate it now.`);
  } catch { fail('config.js: supabaseKey looks like a JWT but cannot be read.'); }
} else if (key && !key.startsWith('sb_publishable_')) {
  fail('config.js: supabaseKey must be a publishable key (sb_publishable_...) or the legacy anon key.');
}

// ---------- 2. Content-Security-Policy ----------
for (const page of ['index.html', 'confirm.html']) {
  const html = readFileSync(page, 'utf8').slice(0, 20000);
  const csp = (html.match(/http-equiv="Content-Security-Policy"\s+content="([^"]+)"/i) || [])[1];
  if (!csp) { fail(`${page}: no Content-Security-Policy meta tag.`); continue; }
  const dir = (name) => (csp.match(new RegExp(`(?:^|;)\\s*${name}\\s+([^;]*)`)) || [])[1] || '';
  const connect = dir('connect-src');
  if (!connect) fail(`${page}: CSP has no connect-src.`);
  if (/\*\.supabase\.co/.test(connect)) fail(`${page}: connect-src allows every *.supabase.co project. Pin it to ${host}.`);
  if (host && !connect.includes(`https://${host}`)) fail(`${page}: connect-src does not include https://${host} from config.js.`);
  for (const d of ['object-src', 'base-uri']) if (page === 'index.html' && !dir(d)) fail(`${page}: CSP has no ${d}.`);
  if (/(^|\s)\*(\s|$)/.test(csp)) fail(`${page}: CSP contains a bare * source.`);
}

// ---------- 3. credentials in tracked files ----------
const patterns = [
  ['Supabase secret key', /sb_secret_[A-Za-z0-9_-]{20,}/],
  ['private key', /-----BEGIN (?:RSA |EC |OPENSSH |PGP )?PRIVATE KEY-----/],
  ['GitHub token', /\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{36}\b|\bgithub_pat_[A-Za-z0-9_]{60,}/],
  ['Google OAuth client secret', /\bGOCSPX-[A-Za-z0-9_-]{24,}/],
  ['Slack token', /\bxox[baprs]-[A-Za-z0-9-]{10,}/],
  ['OpenAI / Anthropic key', /\bsk-(?:ant-)?[A-Za-z0-9_-]{32,}/],
  ['Stripe live key', /\b[sr]k_live_[A-Za-z0-9]{20,}/],
];
const files = execFileSync('git', ['ls-files', '-z'], { encoding: 'utf8' }).split('\0').filter(Boolean)
  .filter((f) => !f.startsWith('vendor/') && !/\.(png|jpe?g|gif|ico|ttf|woff2?)$/i.test(f));
for (const f of files) {
  let text; try { text = readFileSync(f, 'utf8'); } catch { continue; }
  for (const [name, re] of patterns) if (re.test(text)) fail(`${f}: looks like it contains a ${name}.`);
  // a JWT whose role is service_role
  for (const m of text.matchAll(/eyJ[A-Za-z0-9_-]{10,}\.(eyJ[A-Za-z0-9_-]{10,})\.[A-Za-z0-9_-]{10,}/g)) {
    try { if (JSON.parse(Buffer.from(m[1], 'base64url').toString()).role === 'service_role') fail(`${f}: contains a service_role JWT.`); } catch {}
  }
}

if (fails.length) {
  console.error('Security check failed:\n- ' + fails.join('\n- '));
  process.exit(1);
}
console.log(`Security check passed (${files.length} files, project ${host}).`);
