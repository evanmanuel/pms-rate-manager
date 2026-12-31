// Supabase Edge Function: google
// Every property has its OWN Google account: booking documents and backups (Drive), guest emails (Gmail), bookings calendar.
// Each request names a property; the function checks that the signed-in person belongs to it, and only ever uses
// that property's connection. Only the Main Admin connects accounts, runs backups and manages the calendar.
// The Google secret and the accounts' refresh tokens stay on Supabase's servers — never in the website.
//
// Needs these Edge Function secrets (Supabase → Edge Functions → Secrets):
//   GOOGLE_CLIENT_ID, GOOGLE_CLIENT_SECRET
// Google OAuth redirect URI to register:  <SUPABASE_URL>/functions/v1/google
// Deploy with "Verify JWT" OFF (Google's redirect has no Supabase login); every other action
// checks the signed-in user itself.

import { createClient } from 'npm:@supabase/supabase-js@2';
import * as XLSX from 'npm:xlsx@0.18.5';

const ROOT_FOLDER_NAME = 'Reservation';
const SCOPES = ['openid', 'email',
  'https://www.googleapis.com/auth/drive.file',
  'https://www.googleapis.com/auth/gmail.send',
  'https://www.googleapis.com/auth/calendar.app.created'];   // only calendars this app creates
const MAX_BYTES = 10 * 1024 * 1024;
const ALLOWED_EXT = ['pdf', 'jpg', 'jpeg', 'png', 'heic', 'heif', 'doc', 'docx', 'xls', 'xlsx'];
const CATEGORIES = ['Passport', 'Payment slip', 'Other', 'Invoice'];

const SUPABASE_URL = Deno.env.get('SUPABASE_URL')!;
// New-style secret key first; the older service_role key only where the new one doesn't exist yet.
const SERVICE_KEY = ((): string => {
  try { const k = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') || '{}').default; if (k) return k; } catch (_) { /* not set */ }
  return Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
})();
// The test copy shares the live PMS's Google app: revoking there would also cut off the live connection,
// so the account used by the live PMS can never be connected on the test copy.
const IS_TEST = SUPABASE_URL.includes('tbbfjvchtuchrahikwdp');
const LIVE_ACCOUNT = 'evansen.coliving@gmail.com';
const APP_URL = 'https://evanmanuel.github.io/pms-rate-manager/' + (IS_TEST ? 'test/' : '');
const CLIENT_ID = Deno.env.get('GOOGLE_CLIENT_ID') || '';
const CLIENT_SECRET = Deno.env.get('GOOGLE_CLIENT_SECRET') || '';
const REDIRECT_URI = `${SUPABASE_URL}/functions/v1/google`;

const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
  'Access-Control-Expose-Headers': 'content-disposition, content-type',
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } });
const fail = (msg: string, status = 400) => json({ error: msg }, status);

const db = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false, autoRefreshToken: false } });

/* ── small helpers ─────────────────────────────────────────── */
const enc = new TextEncoder();
const b64url = (buf: ArrayBuffer | Uint8Array) =>
  btoa(String.fromCharCode(...new Uint8Array(buf))).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
async function hmac(data: string) {
  const key = await crypto.subtle.importKey('raw', enc.encode(CLIENT_SECRET + SERVICE_KEY), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return b64url(await crypto.subtle.sign('HMAC', key, enc.encode(data)));
}
async function makeState(userId: string, pid: string) {
  const payload = b64url(enc.encode(JSON.stringify({ u: userId, p: pid, t: Date.now() })));
  return `${payload}.${await hmac(payload)}`;
}
async function readState(state: string) {
  const [payload, sig] = (state || '').split('.');
  if (!payload || !sig || sig !== await hmac(payload)) return null;
  const data = JSON.parse(atob(payload.replace(/-/g, '+').replace(/_/g, '/')));
  if (Date.now() - data.t > 15 * 60 * 1000) return null;   // link valid for 15 minutes
  return data as { u: string; p: string; t: number };
}
const backToApp = (params: Record<string, string>) =>
  new Response(null, { status: 302, headers: { Location: `${APP_URL}?${new URLSearchParams(params)}` } });

async function getConnection(pid: string) {
  const { data, error } = await db.from('google_connection').select('*').eq('property_id', pid).maybeSingle();
  if (error) throw new Error(error.message);
  return data;
}
const saveConnection = async (pid: string, v: Record<string, unknown>) => {
  const { error } = await db.from('google_connection').update(v).eq('property_id', pid);
  if (error) throw new Error(error.message);
};

async function accessToken(pid: string): Promise<string> {
  const conn = await getConnection(pid);
  if (!conn?.refresh_token) throw new Error('Google is not connected for this property yet. Contact Evansen PMS.');
  const r = await fetch('https://oauth2.googleapis.com/token', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ client_id: CLIENT_ID, client_secret: CLIENT_SECRET, refresh_token: conn.refresh_token, grant_type: 'refresh_token' }),
  });
  const t = await r.json();
  if (!r.ok || !t.access_token) {
    if (t.error === 'invalid_grant') throw new Error('The Google connection has expired. Contact Evansen PMS to reconnect it.');
    throw new Error('Could not reach Google: ' + (t.error_description || t.error || r.status));
  }
  return t.access_token;
}

async function drive(at: string, path: string, init: RequestInit = {}) {
  const r = await fetch(`https://www.googleapis.com/drive/v3/${path}`, {
    ...init, headers: { Authorization: `Bearer ${at}`, 'Content-Type': 'application/json', ...(init.headers || {}) },
  });
  if (r.status === 404) return null;
  const body = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error('Google Drive error: ' + (body?.error?.message || r.status));
  return body;
}
async function folderAlive(at: string, id?: string | null) {
  if (!id) return false;
  const f = await drive(at, `files/${id}?fields=id,trashed`);
  return !!f && !f.trashed;
}
async function createFolder(at: string, name: string, parent?: string) {
  const f = await drive(at, 'files?fields=id', {
    method: 'POST',
    body: JSON.stringify({ name, mimeType: 'application/vnd.google-apps.folder', ...(parent ? { parents: [parent] } : {}) }),
  });
  return f.id as string;
}
async function rootFolder(at: string, pid: string) {
  const conn = await getConnection(pid);
  if (await folderAlive(at, conn?.root_folder_id)) return conn!.root_folder_id as string;
  const id = await createFolder(at, ROOT_FOLDER_NAME);
  await saveConnection(pid, { root_folder_id: id });
  return id;
}
const folderName = (r: { confirmation_number: string; guest_name: string }) =>
  `${r.confirmation_number} - ${(r.guest_name || 'Guest').replace(/[\\/]/g, ' ').trim()}`;

async function bookingFolder(at: string, res: { id: string; property_id: string; confirmation_number: string; guest_name: string }) {
  const { data: row } = await db.from('reservation_drive_folders').select('folder_id').eq('reservation_id', res.id).maybeSingle();
  if (await folderAlive(at, row?.folder_id)) return row!.folder_id as string;
  const id = await createFolder(at, folderName(res), await rootFolder(at, res.property_id));
  await db.from('reservation_drive_folders').upsert({ reservation_id: res.id, folder_id: id });
  return id;
}
/* ── Backups to Google Drive ("PMS Backup" folder, admin only) ── */
const BACKUP_FOLDER_NAME = 'PMS Backup';
const BACKUP_TABLES = ['properties', 'property_members', 'reservations', 'reservation_history', 'reservation_misc_payments', 'reservation_charges', 'rooms', 'channels', 'reservation_files', 'reservation_drive_folders', 'app_settings', 'todo_dismissals', 'expenses'];
type Property = { id: string; name: string; status: string; timezone: string };
const folderLink = (id: string) => `https://drive.google.com/drive/folders/${id}`;

// "2026 Nov 20 06.37" in the property's own time (no colons: they break folder names on Windows)
function localStamp(timeZone: string, d = new Date()) {
  const p = Object.fromEntries(new Intl.DateTimeFormat('en-GB', { timeZone, year: 'numeric', month: 'short', day: '2-digit',
    hour: '2-digit', minute: '2-digit', hourCycle: 'h23' }).formatToParts(d).map(x => [x.type, x.value]));
  return `${p.year} ${p.month} ${p.day} ${p.hour}.${p.minute}`;
}
async function driveUpload(at: string, name: string, parent: string, mime: string, data: Uint8Array | string) {
  const boundary = 'ecl' + crypto.randomUUID();
  const payload = new Blob([
    `--${boundary}\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n${JSON.stringify({ name, parents: [parent] })}\r\n--${boundary}\r\nContent-Type: ${mime}\r\n\r\n`,
    typeof data === 'string' ? enc.encode(data) : data,
    `\r\n--${boundary}--`,
  ]);
  const up = await fetch('https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart&fields=id,size', {
    method: 'POST', headers: { Authorization: `Bearer ${at}`, 'Content-Type': `multipart/related; boundary=${boundary}` }, body: payload,
  });
  const g = await up.json().catch(() => ({}));
  if (!up.ok) throw new Error(`Google Drive upload failed for ${name}: ` + (g?.error?.message || up.status));
  return g;
}
async function backupInfo(pid: string) {
  const { data } = await db.from('app_settings').select('value').eq('property_id', pid).eq('key', 'backup').maybeSingle();
  return (data?.value || {}) as Record<string, any>;
}
async function saveBackupInfo(pid: string, v: Record<string, unknown>) {
  const { error } = await db.from('app_settings').upsert({ property_id: pid, key: 'backup', value: v, updated_at: new Date().toISOString() });
  if (error) throw new Error(error.message);
}
async function backupRoot(at: string, pid: string) {
  const info = await backupInfo(pid);
  if (await folderAlive(at, info.folder_id)) return info.folder_id as string;
  const id = await createFolder(at, BACKUP_FOLDER_NAME);
  await saveBackupInfo(pid, { ...info, folder_id: id });
  return id;
}
async function allRows(table: string, pid: string) {
  const rows: Record<string, unknown>[] = [];
  for (let from = 0; ; from += 1000) {
    const { data, error } = await db.from(table).select('*').eq(table === 'properties' ? 'id' : 'property_id', pid).range(from, from + 999);
    if (error) throw new Error(`Could not read ${table}: ${error.message}`);
    rows.push(...(data || []));
    if (!data || data.length < 1000) break;
  }
  return rows;
}

// Only this property's rows
async function backupDatabase(at: string, who: string, prop: Property) {
  const stamp = localStamp(prop.timezone);
  const folderName = `Backup Database ${stamp}`;
  const folderId = await createFolder(at, folderName, await backupRoot(at, prop.id));
  const counts: Record<string, number> = {};
  const wb = XLSX.utils.book_new();
  const readme = [[`${prop.name} — Evansen PMS backup`], ['Created', `${stamp} (property time)`], ['Created by', who], [''], ['Table', 'Rows']];
  for (const t of BACKUP_TABLES) {
    const rows = await allRows(t, prop.id);
    counts[t] = rows.length;
    readme.push([t, rows.length]);
    await driveUpload(at, `${t}.json`, folderId, 'application/json', JSON.stringify(rows, null, 2));
    const flat = rows.map(r => Object.fromEntries(Object.entries(r).map(([k, v]) => [k, v !== null && typeof v === 'object' ? JSON.stringify(v) : v])));
    XLSX.utils.book_append_sheet(wb, flat.length ? XLSX.utils.json_to_sheet(flat) : XLSX.utils.aoa_to_sheet([['(no rows)']]), t.slice(0, 31));
  }
  readme.push([''], ['Not included on purpose', 'Google sign-in tokens and secret keys; the Drive documents themselves (already in Google Drive).']);
  XLSX.utils.book_append_sheet(wb, XLSX.utils.aoa_to_sheet(readme), 'README');
  wb.SheetNames.unshift(wb.SheetNames.pop()!);   // README first
  const xlsx = new Uint8Array(XLSX.write(wb, { type: 'array', bookType: 'xlsx' }));
  await driveUpload(at, `PMS Database ${stamp}.xlsx`, folderId, 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', xlsx);
  const entry = { at: new Date().toISOString(), by: who, folder_id: folderId, folder_name: folderName, counts };
  await saveBackupInfo(prop.id, { ...(await backupInfo(prop.id)), database: entry });
  return { ...entry, url: folderLink(folderId) };
}

async function logHistory(reservationId: string, who: string, action: string, file: string, removed = false) {
  await db.from('reservation_history').insert({
    reservation_id: reservationId, changed_by: who, action,
    changes: { file: removed ? { old: file, new: null } : { old: null, new: file } },
  });
}

/* ── Guest emails (confirmation / cancellation) ────────────── */
// Everything a guest reads comes from the property's own profile; empty fields are left out.
function guestProfile(p: Record<string, string | null>, connEmail: string) {
  let n = String(p.phone || '').replace(/[^\d+]/g, '');
  if (n.startsWith('+')) n = n.slice(1); else if (n.startsWith('0')) n = '62' + n.slice(1);
  return {
    brand: String(p.name), tagline: p.tagline || '', logo: p.logo_url || '', map: p.map_url || '', address: p.address || '',
    email: p.email || connEmail, waUrl: n ? `https://wa.me/${n}` : '', waLabel: p.phone || '',
    arrival: String(p.arrival_info || '').split('\n').map(x => x.trim()).filter(Boolean),
  };
}
const ROOM_COLORS = [
  { c: '#0F382A', l: '#E3EFE9' }, { c: '#1E4B72', l: '#E1EEF8' },
  { c: '#733D14', l: '#FAEFE7' }, { c: '#502568', l: '#F4ECF8' },
  { c: '#0E5E5E', l: '#E0F2F1' }, { c: '#7A2E46', l: '#F8E8EE' },
];
const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const esc = (s: unknown) => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]!));
const idr = (n: unknown) => 'IDR ' + Math.round(Number(n || 0)).toLocaleString('id-ID');
const nightsOf = (a: string, d: string) => Math.max(0, Math.round((Date.parse(d) - Date.parse(a)) / 86400000));
const longDate = (iso: string) => new Date(iso + 'T00:00:00Z').toLocaleDateString('en-US', { weekday: 'short', month: 'short', day: 'numeric', year: 'numeric', timeZone: 'UTC' });
const plural = (n: number, w: string) => `${n} ${w}${n === 1 ? '' : 's'}`;

type Kind = 'confirmation' | 'cancellation';

async function buildEmail(reservationId: string, kind: Kind) {
  const { data: r } = await db.from('reservations').select('*').eq('id', reservationId).maybeSingle();
  if (!r) throw new Error('Reservation not found.');
  const { data: property } = await db.from('properties').select('*').eq('id', r.property_id).single();
  const from = String((await getConnection(r.property_id))?.email || '');
  const g = guestProfile(property, from), BRAND = g.brand, B = esc(g.brand);
  const to = String(r.guest_email || '').trim();
  if (!to) throw new Error('This booking has no guest email.');
  if (!EMAIL_RE.test(to)) throw new Error('The guest email address does not look valid.');
  const cancelled = r.status === 'Cancelled';
  if (kind === 'confirmation' && cancelled) throw new Error('This booking is cancelled — send the cancellation email instead.');
  if (kind === 'cancellation' && !cancelled) throw new Error('Cancel the booking first, then send the cancellation email.');

  const { data: rooms } = await db.from('rooms').select('name, description').eq('property_id', r.property_id).order('created_at');
  const idx = Math.max(0, (rooms || []).findIndex(x => x.name === r.room_name));
  const room = (rooms || [])[idx];
  const col = ROOM_COLORS[idx % ROOM_COLORS.length];
  const nights = Number(r.room_night) || nightsOf(r.arrival_date, r.departure_date);
  const guests = Number(r.guests) || 1;
  const total = Number(r.room_revenue || 0);
  const paid = Math.min(total, Number(r.amount_paid || 0));
  const balance = Math.max(0, total - paid);
  const name = esc(r.guest_name || 'Guest');
  const conf = esc(r.confirmation_number);

  const subject = kind === 'confirmation'
    ? `Booking Confirmed – ${r.confirmation_number} | ${BRAND}`
    : `Booking Cancelled – ${r.confirmation_number} | ${BRAND}`;

  const F = `font-family:Inter,'Segoe UI',Helvetica,Arial,sans-serif;`;
  const label = (t: string) => `<div style="${F}font-size:10px;line-height:14px;letter-spacing:.08em;font-weight:600;text-transform:uppercase;color:#4B5563;">${t}</div>`;
  const btn = (href: string, text: string, bg: string) =>
    `<a href="${href}" target="_blank" style="display:block;${F}background:${bg};color:#ffffff;text-decoration:none;font-size:13px;font-weight:600;letter-spacing:.04em;text-transform:uppercase;text-align:center;padding:14px 12px;border-radius:12px;">${text}</a>`;

  const heroTitle = kind === 'confirmation' ? 'Booking Confirmed!' : 'Booking Cancelled';
  const heroText = kind === 'confirmation'
    ? `Dear ${name}, your stay has been confirmed. We look forward to welcoming you to ${B}.`
    : `Dear ${name}, this email confirms that your booking below has been cancelled. We hope to welcome you at ${B} another time.`;
  const heroIcon = kind === 'confirmation' ? '&#10003;' : '&#10005;';

  const rateLine = r.rate_type === 'total'
    ? `Room rate (total stay, ${plural(nights, 'night')})`
    : `Room rate (${plural(nights, 'night')} × ${idr(r.rate)})`;
  const payRow = (l: string, v: string) =>
    `<tr><td style="${F}font-size:13px;line-height:18px;color:#4B5563;padding:5px 0;">${l}</td><td align="right" style="${F}font-size:13px;line-height:18px;color:#111827;font-weight:500;padding:5px 0;white-space:nowrap;">${v}</td></tr>`;
  const payment = kind !== 'confirmation' ? '' : `
  <tr><td style="padding:0 32px 24px;">
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border:1px solid #E5E7EB;border-radius:20px;border-collapse:separate;overflow:hidden;">
      <tr><td style="background:#F3F4F1;padding:12px 20px;border-bottom:1px solid #E5E7EB;${F}font-size:15px;font-weight:600;color:#111827;">Payment Summary</td></tr>
      <tr><td style="padding:16px 20px;">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0">
          ${payRow(esc(rateLine), idr(total))}
          ${payRow('Paid', idr(paid))}
          <tr><td colspan="2" style="border-top:1px solid #E5E7EB;padding-top:10px;"></td></tr>
          <tr><td style="${F}font-size:15px;font-weight:700;color:#111827;">${balance > 0 ? 'Balance Due' : 'Payment Status'}</td>
              <td align="right" style="${F}font-size:18px;font-weight:700;color:#0F382A;white-space:nowrap;">${balance > 0 ? idr(balance) : 'Fully paid'}</td></tr>
        </table>
      </td></tr>
    </table>
  </td></tr>`;

  const infoItem = (t: string, d: string) =>
    `<tr><td style="${F}font-size:12px;line-height:18px;color:#111827;padding:4px 0;"><span style="color:#0F382A;">&#9679;</span>&nbsp; <strong>${t}</strong> ${d}</td></tr>`;
  const arrival = kind !== 'confirmation' ? '' : `
  <tr><td style="padding:0 32px 24px;">
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#EEF5F1;border:1px solid #DCE8E1;border-radius:20px;border-collapse:separate;">
      <tr><td style="padding:18px 20px;">
        <div style="${F}font-size:15px;font-weight:700;color:#0F382A;padding-bottom:8px;">Important Arrival Information</div>
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0">
          ${infoItem('Arranging Your Arrival:', 'Please contact our team via email or WhatsApp to arrange your arrival.')}
          ${g.arrival.map(x => { const k = x.indexOf(':'); return k > 0 && k < 40 ? infoItem(esc(x.slice(0, k + 1)), esc(x.slice(k + 1).trim())) : infoItem('', esc(x)); }).join('')}
          ${g.address ? infoItem('Property Address:', esc(g.address)) : ''}
        </table>
      </td></tr>
    </table>
  </td></tr>`;

  const wa = g.waUrl ? btn(esc(g.waUrl), 'Chat on WhatsApp', '#25D366') : '';
  const map = g.map && kind === 'confirmation' ? btn(esc(g.map), 'View Location', '#0F382A') : '';
  const buttons = wa && map
    ? `<table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr>
         <td width="50%" style="padding-right:6px;">${wa}</td>
         <td width="50%" style="padding-left:6px;">${map}</td></tr></table>`
    : wa || map;
  const contacts = [
    g.email ? `<a href="mailto:${esc(g.email)}" style="color:#0F382A;font-weight:600;">${esc(g.email)}</a>` : '',
    g.waUrl ? `WhatsApp <a href="${esc(g.waUrl)}" style="color:#0F382A;font-weight:600;">${esc(g.waLabel)}</a>` : '',
  ].filter(Boolean).join(' or ');

  const html = `<!DOCTYPE html><html lang="en"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="color-scheme" content="light"><meta name="supported-color-schemes" content="light"><title>${esc(subject)}</title></head>
<body style="margin:0;padding:0;background:#F8F8F4;">
<div style="display:none;max-height:0;overflow:hidden;">${kind === 'confirmation' ? `Your stay at ${B} is confirmed · ${conf}` : `Your booking ${conf} has been cancelled`}</div>
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#F8F8F4;"><tr><td align="center" style="padding:24px 12px;">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:640px;background:#ffffff;border:1px solid #E5E7EB;border-radius:28px;border-collapse:separate;overflow:hidden;">
  <tr><td align="center" style="padding:32px 32px 22px;border-bottom:1px solid #EEF0EC;">
    ${g.logo ? `<img src="${esc(g.logo)}" width="80" height="80" alt="${B}" style="display:block;border:0;width:80px;height:80px;margin:0 auto 12px;">` : ''}
    <div style="${F}font-size:18px;line-height:24px;font-weight:700;color:#0F382A;">${B}</div>
    ${g.tagline ? `<div style="${F}font-size:10px;line-height:14px;letter-spacing:.12em;text-transform:uppercase;color:#4B5563;padding-top:2px;">${esc(g.tagline)}</div>` : ''}
  </td></tr>
  <tr><td align="center" style="background:${kind === 'confirmation' ? '#0F382A' : '#5B2121'};padding:28px 32px;">
    <div style="width:44px;height:44px;line-height:44px;border-radius:22px;background:${kind === 'confirmation' ? '#1A523E' : '#7A2E2E'};color:#ffffff;font-size:22px;font-weight:700;margin:0 auto 12px;${F}">${heroIcon}</div>
    <div style="${F}font-size:20px;line-height:26px;font-weight:700;color:#ffffff;">${heroTitle}</div>
    <div style="${F}font-size:13px;line-height:19px;color:${kind === 'confirmation' ? '#D7E9DE' : '#F3D9D9'};padding-top:6px;max-width:440px;margin:0 auto;">${heroText}</div>
    <table role="presentation" cellpadding="0" cellspacing="0" style="margin:16px auto 0;"><tr>
      <td style="background:${kind === 'confirmation' ? '#1A523E' : '#7A2E2E'};border-radius:12px;padding:7px 14px;${F}font-size:10px;letter-spacing:.08em;text-transform:uppercase;color:${kind === 'confirmation' ? '#D7E9DE' : '#F3D9D9'};">Confirmation number&nbsp;&nbsp;<span style="font-family:'SFMono-Regular',Menlo,Consolas,monospace;font-size:12px;font-weight:700;color:#ffffff;letter-spacing:.04em;">${conf}</span></td>
    </tr></table>
  </td></tr>
  <tr><td style="padding:32px 32px 24px;">
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#F8F8F4;border:1px solid #E5E7EB;border-radius:28px;border-collapse:separate;">
      <tr><td style="padding:20px;">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-bottom:1px solid #E5E7EB;"><tr>
          <td style="padding-bottom:12px;" valign="middle">
            <div style="${F}font-size:15px;line-height:20px;font-weight:700;color:#111827;"><span style="display:inline-block;width:12px;height:12px;border-radius:6px;background:${col.c};vertical-align:middle;margin-right:8px;"></span>${kind === 'confirmation' ? 'Room Confirmation' : 'Cancelled Booking'} – ${esc(r.room_name)}</div>
            ${room?.description ? `<div style="${F}font-size:11px;line-height:16px;color:#4B5563;padding:2px 0 0 20px;">${esc(room.description)}</div>` : ''}
          </td>
        </tr></table>
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="margin-top:16px;"><tr>
          <td width="50%" style="padding-right:6px;"><div style="background:#ffffff;border:1px solid #E5E7EB;border-radius:12px;padding:14px;">${label('Check-in')}<div style="${F}font-size:15px;line-height:20px;font-weight:700;color:#111827;padding-top:4px;">${longDate(r.arrival_date)}</div></div></td>
          <td width="50%" style="padding-left:6px;"><div style="background:#ffffff;border:1px solid #E5E7EB;border-radius:12px;padding:14px;">${label('Check-out')}<div style="${F}font-size:15px;line-height:20px;font-weight:700;color:#111827;padding-top:4px;">${longDate(r.departure_date)}</div></div></td>
        </tr></table>
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="margin-top:14px;"><tr>
          <td style="${F}font-size:12px;color:#4B5563;">Total Duration: <strong style="color:#111827;">${plural(nights, 'Night')}</strong></td>
          <td align="right" style="${F}font-size:12px;color:#4B5563;">Guests: <strong style="color:#111827;">${plural(guests, 'Guest')}</strong></td>
        </tr></table>
      </td></tr>
    </table>
  </td></tr>
  ${payment}
  ${arrival}
  ${buttons ? `<tr><td style="padding:0 32px 32px;">${buttons}</td></tr>` : ''}
  <tr><td align="center" style="background:#F8F8F4;border-top:1px solid #EEF0EC;padding:24px 32px;">
    ${contacts ? `<div style="${F}font-size:11px;line-height:17px;color:#4B5563;">Questions about your reservation? Contact our team at ${contacts}</div>` : ''}
    <div style="${F}font-size:10px;letter-spacing:.08em;text-transform:uppercase;color:#6B7280;padding-top:8px;">© ${new Date().getFullYear()} ${B}. All rights reserved.</div>
  </td></tr>
</table></td></tr></table></body></html>`;

  const text = [
    kind === 'confirmation' ? 'BOOKING CONFIRMED' : 'BOOKING CANCELLED',
    '', `Dear ${r.guest_name || 'Guest'},`,
    kind === 'confirmation' ? `Your stay has been confirmed. We look forward to welcoming you to ${BRAND}.`
                            : `This email confirms that your booking below has been cancelled.`,
    '', `Confirmation number: ${r.confirmation_number}`,
    `Room: ${r.room_name}${room?.description ? ' – ' + room.description : ''}`,
    `Check-in: ${longDate(r.arrival_date)}`, `Check-out: ${longDate(r.departure_date)}`,
    `Duration: ${plural(nights, 'night')} · ${plural(guests, 'guest')}`,
    ...(kind === 'confirmation' ? ['', `${rateLine}: ${idr(total)}`, `Paid: ${idr(paid)}`, balance > 0 ? `Balance due: ${idr(balance)}` : 'Fully paid',
      '', ...g.arrival, ...(g.address ? [`Address: ${g.address}`] : []), ...(g.map ? [`Location: ${g.map}`] : [])] : []),
    '', ...(g.waUrl ? [`WhatsApp: ${g.waUrl}`] : []), ...(g.email ? [`Email: ${g.email}`] : []), '', BRAND,
  ].join('\n');

  return { reservation: r, to, subject, html, text, from, brand: BRAND, replyTo: g.email, logo: g.logo };
}

function b64(bytes: Uint8Array) {
  let s = '';
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(s);
}
const wrap76 = (s: string) => s.replace(/.{1,76}/g, '$&\r\n');

type Mail = { to: string; subject: string; html: string; text: string; from: string; brand: string; replyTo: string; logo: string };

// The logo travels inside the email, so it shows even when the mail app doesn't load pictures from the internet.
// Only our own logo addresses are fetched; if that fails, the email keeps the link.
async function logoFile(url: string) {
  if (![`${SUPABASE_URL}/storage/v1/object/public/logos/`, 'https://evanmanuel.github.io/pms-rate-manager/'].some(x => url.startsWith(x))) return null;
  try {
    const r = await fetch(url, { signal: AbortSignal.timeout(8000) });
    const bytes = new Uint8Array(await r.arrayBuffer());
    const png = bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47;
    return r.ok && png && bytes.length <= 600 * 1024 ? bytes : null;
  } catch (_) { return null; }
}

async function sendGmail(at: string, { to, subject, html, text, from, brand, replyTo, logo }: Mail) {
  const file = logo ? await logoFile(logo) : null;
  const inner = 'eclr' + crypto.randomUUID().replace(/-/g, ''), cid = `logo-${crypto.randomUUID()}@evansen-pms`;
  const page = file ? html.replace(`src="${esc(logo)}"`, `src="cid:${cid}"`) : html;
  const htmlPart = ['Content-Type: text/html; charset=UTF-8', 'Content-Transfer-Encoding: base64', '', wrap76(b64(enc.encode(page)))];
  const boundary = 'ecl' + crypto.randomUUID().replace(/-/g, '');
  const mime = [
    `From: =?UTF-8?B?${b64(enc.encode(brand))}?= <${from}>`,
    `To: <${to}>`,
    `Reply-To: ${replyTo || from}`,
    `Subject: =?UTF-8?B?${b64(enc.encode(subject))}?=`,
    'MIME-Version: 1.0',
    `Content-Type: multipart/alternative; boundary="${boundary}"`,
    '',
    `--${boundary}`, 'Content-Type: text/plain; charset=UTF-8', 'Content-Transfer-Encoding: base64', '', wrap76(b64(enc.encode(text))),
    `--${boundary}`,
    ...(file ? [
      `Content-Type: multipart/related; type="text/html"; boundary="${inner}"`, '',
      `--${inner}`, ...htmlPart,
      `--${inner}`, 'Content-Type: image/png; name="logo.png"', 'Content-Transfer-Encoding: base64', `Content-ID: <${cid}>`,
      'Content-Disposition: inline; filename="logo.png"', '', wrap76(b64(file)),
      `--${inner}--`,
    ] : htmlPart),
    `--${boundary}--`, '',
  ].join('\r\n');
  const raw = b64(enc.encode(mime)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
  const r = await fetch('https://gmail.googleapis.com/gmail/v1/users/me/messages/send', {
    method: 'POST', headers: { Authorization: `Bearer ${at}`, 'Content-Type': 'application/json' }, body: JSON.stringify({ raw }),
  });
  const body = await r.json().catch(() => ({}));
  if (!r.ok) {
    if (r.status === 403) throw new Error('Google did not allow sending email. The Main Admin should reconnect Google in Settings and tick the Gmail permission.');
    throw new Error('Gmail error: ' + (body?.error?.message || r.status));
  }
  return body.id as string;
}

/* ── Google Calendar: "<Property> Bookings" ────────────────────
   Each live booking keeps 3 events, with fixed IDs so repeated syncs never duplicate:
     m = the stay bar (all-day, arrival → last night; reminder 2 days before at 09:00)
     a = arrival-day marker (09:00, notifies at 09:00)
     d = check-out-day marker (09:00, notifies the day before at 09:00)
   Cancelled / No-show / deleted bookings lose all three. */
const ROOM_TYPE_COLORS: Record<string, string> = { watu: '10', pala: '7' };   // Basil green, Peacock blue
const SPARE_COLORS = ['6', '3', '5', '4', '2', '9'];
const HIDDEN_STATUSES = ['Cancelled', 'No-show'];
const CAL_SCOPE = 'https://www.googleapis.com/auth/calendar.app.created';

function roomColor(room: string) {
  const type = String(room || '').replace(/\s*\d+\s*$/, '').trim().toLowerCase();
  if (ROOM_TYPE_COLORS[type]) return ROOM_TYPE_COLORS[type];
  let h = 0; for (const ch of type) h = (h * 31 + ch.charCodeAt(0)) >>> 0;
  return SPARE_COLORS[h % SPARE_COLORS.length];
}
const calEventId = (resId: string, kind: 'm' | 'a' | 'd') => 'ecl' + resId.replace(/-/g, '').toLowerCase() + kind;
const idrTxt = (n: number) => 'IDR ' + Math.round(Number(n) || 0).toLocaleString('id-ID');
const MON = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
const dLong = (iso: string) => { const [y, m, d] = iso.split('-').map(Number); return `${d} ${MON[m - 1]} ${y}`; };
const dShort = (iso: string) => { const [, m, d] = iso.split('-').map(Number); return `${d} ${MON[m - 1]}`; };
const isoAdd = (iso: string, days: number) => { const t = new Date(iso + 'T00:00:00Z'); t.setUTCDate(t.getUTCDate() + days); return t.toISOString().slice(0, 10); };
const addMonthsIso = (iso: string, k: number) => {
  const [y, m, d] = iso.split('-').map(Number);
  const last = new Date(Date.UTC(y, m - 1 + k + 1, 0)).getUTCDate();
  return new Date(Date.UTC(y, m - 1 + k, Math.min(d, last))).toISOString().slice(0, 10);
};
const todayIn = (timeZone: string) => new Date().toLocaleDateString('en-CA', { timeZone });

// Google limits how fast events can change: wait and try again instead of losing the update
async function gcal(at: string, path: string, init: RequestInit = {}) {
  for (let tryNo = 0; ; tryNo++) {
    const r = await fetch(`https://www.googleapis.com/calendar/v3/${path}`, {
      ...init, headers: { Authorization: `Bearer ${at}`, 'Content-Type': 'application/json', ...(init.headers || {}) },
    });
    const body = r.status === 204 ? {} : await r.json().catch(() => ({}));
    const busy = r.status === 429 || r.status >= 500 || (r.status === 403 && /rate ?limit|quota/i.test(JSON.stringify(body?.error || '')));
    if (!busy || tryNo >= 5) return { status: r.status, ok: r.ok, body };
    await new Promise(ok => setTimeout(ok, 500 * 2 ** tryNo + Math.random() * 500));
  }
}
function calError(res: { status: number; body: any }) {
  if (res.status === 403) {
    const m = String(res.body?.error?.message || '');
    if (/has not been used|is disabled|SERVICE_DISABLED/i.test(m)) return new Error('The Google Calendar API is switched off in the Google Cloud project. ' + m);
    return new Error('Google did not allow Calendar access. Reconnect Google in Settings and allow the Calendar permission. (' + m + ')');
  }
  return new Error('Google Calendar error: ' + (res.body?.error?.message || res.status));
}

async function ensureCalendar(at: string, prop: Property) {
  const conn = await getConnection(prop.id);
  if (conn?.calendar_id) {
    const c = await gcal(at, `calendars/${encodeURIComponent(conn.calendar_id)}`);
    if (c.ok) return conn.calendar_id as string;
    if (c.status !== 404 && c.status !== 410) throw calError(c);
  }
  const c = await gcal(at, 'calendars', { method: 'POST', body: JSON.stringify({
    summary: `${prop.name} Bookings`, timeZone: prop.timezone, description: 'Bookings from Evansen PMS. Updated automatically — edit bookings in the PMS, not here.' }) });
  if (!c.ok) throw calError(c);
  await saveConnection(prop.id, { calendar_id: c.body.id });
  return c.body.id as string;
}

async function upsertEvent(at: string, cal: string, id: string, ev: Record<string, unknown>) {
  const base = `calendars/${encodeURIComponent(cal)}/events`;
  const body = JSON.stringify({ ...ev, id, status: 'confirmed' });
  let r = await gcal(at, `${base}/${id}`, { method: 'PUT', body });
  if (r.status === 404) {
    r = await gcal(at, base, { method: 'POST', body });
    if (r.status === 409) r = await gcal(at, `${base}/${id}`, { method: 'PUT', body });   // created meanwhile
  }
  if (!r.ok) throw calError(r);
}
async function removeEvent(at: string, cal: string, id: string) {
  const r = await gcal(at, `calendars/${encodeURIComponent(cal)}/events/${id}`, { method: 'DELETE' });
  if (!r.ok && r.status !== 404 && r.status !== 410) throw calError(r);
}

type Pay = { kind: string; method: string; amount: number; paid_on: string; ota_received_on: string | null };
type Chg = { kind: string; amount: number };

// Text for the three events of one booking (exported shape is tested locally)
export function bookingCalendarText(r: any, pays: Pay[], charges: Chg[], hasPassport: boolean, confSent: boolean, appUrl: string, today: string) {
  const sum = (xs: any[], f: (x: any) => boolean) => xs.filter(f).reduce((t, x) => t + Number(x.amount || 0), 0);
  const nights = Math.max(1, Number(r.room_night) || 1);
  const roomRev = Number(r.room_revenue) || 0;
  const roomPaid = sum(pays, p => p.kind === 'Room');
  const extraCharges = sum(charges, c => c.kind === 'Electricity' || c.kind === 'Misc');
  const rebate = sum(charges, c => c.kind === 'Rebate');
  const refunds = sum(charges, c => c.kind === 'Refund');
  const extraPaid = sum(pays, p => p.kind === 'Electricity' || p.kind === 'Misc');
  const roomDue = roomRev - roomPaid, extrasDue = extraCharges - extraPaid;
  const balance = (roomRev + extraCharges + rebate) - (roomPaid + extraPaid + refunds);
  const held = Number(r.security_deposit) || 0;
  const otaOpen = pays.filter(p => p.method === 'OTA Collect' && !p.ota_received_on);
  const st = r.status as string;
  const live = st === 'New Reservation' || st === 'Checked-in';

  const balLine = balance > 0
    ? `Balance due ${idrTxt(balance)}` + (roomDue > 0 && extrasDue > 0 ? ` (room ${idrTxt(roomDue)} · electricity & misc ${idrTxt(extrasDue)})` : extrasDue > 0 && roomDue <= 0 ? ' (electricity & misc)' : '')
    : '';
  const keys: string[] = [];
  if (balLine) keys.push(balLine);
  if (balance < 0) keys.push(`Paid ${idrTxt(-balance)} more than the bill — check for a refund`);
  if (live && held <= 0) keys.push('No security deposit received yet');
  if (r.country && r.country !== 'Indonesia' && !hasPassport) keys.push(`Passport copy missing (guest from ${r.country})`);
  const miss = [!String(r.guest_phone || '').trim() && 'phone number', !String(r.guest_email || '').trim() && 'email'].filter(Boolean);
  if (miss.length) keys.push('Missing ' + miss.join(' and '));
  if (st === 'New Reservation' && String(r.guest_email || '').trim() && !confSent) keys.push('Confirmation email not sent');
  if (otaOpen.length) keys.push(`OTA payout not received yet: ${idrTxt(sum(otaOpen, () => true))} from ${r.channel}`);
  if (live && nights > 30) {
    for (let k = 1; k < 60; k++) {
      const due = addMonthsIso(r.arrival_date, k);
      if (due >= r.departure_date) break;
      if (due >= today) { keys.push(`Next monthly rent due ${dLong(due)}`); break; }
    }
  }
  if (String(r.notes || '').trim()) keys.push(`Note: "${String(r.notes).trim()}"`);

  const pad = (s: string) => s.padEnd(14, ' ');
  const roomPays = pays.filter(p => p.kind === 'Room');
  const methods = [...new Set(roomPays.map(p => p.method))];
  const payWhen = roomPays.length > 1
    ? `${roomPays.length} payments: ${roomPays.map(p => dShort(p.paid_on)).join(', ')}` + (methods.length === 1 ? ` · ${methods[0]}` : '')
    : roomPays.length === 1 ? `${roomPays[0].method} · ${dShort(roomPays[0].paid_on)}` : '';
  const payment = [
    `${pad('Room revenue')}${idrTxt(roomRev)}  (${nights} night${nights > 1 ? 's' : ''} × ${idrTxt(roomRev / nights)})`,
    `${pad('Paid')}${idrTxt(roomPaid)}${payWhen ? `  (${payWhen})` : ''}`,
    ...(extraCharges ? [`${pad('Electricity/misc')}${idrTxt(extraCharges)} charged · ${idrTxt(extraPaid)} paid`] : []),
    ...(rebate ? [`${pad('Rebate')}${idrTxt(rebate)}`] : []),
    `${pad('Balance')}${balance > 0 ? idrTxt(balance) + ' due' : idrTxt(0) + ' ✓'}`,
    `${pad('Deposit held')}${idrTxt(held)}`,
  ];
  const guest = [
    `${r.country || 'Country not set'} · ${r.guests || 1} guest${Number(r.guests) > 1 ? 's' : ''} · phone ${String(r.guest_phone || '').trim() ? '✓' : '✗'} · email ${String(r.guest_email || '').trim() ? '✓' : '✗'}`,
    String(r.guest_email || '').trim() ? `Confirmation email ${confSent ? 'sent ✓' : 'not sent'}` : '',
  ].filter(Boolean);
  const footer = [`Conf. ${r.confirmation_number} · Status: ${st}`, `Open in PMS → ${appUrl}?p=${r.property_id}&res=${r.id}`];
  const block = (k: string[]) => ['⚠️ KEY POINTS', ...(k.length ? k.map(x => '• ' + x) : ['✓ All set']), '', '💳 PAYMENT', ...payment, '', '👤 GUEST', ...guest, '', ...footer].join('\n');

  // Check-out marker: what to settle before the guest leaves
  const outKeys: string[] = [];
  if (held > 0) outKeys.push(`Refund deposit ${idrTxt(held)} after the room check (or use it for any charge)`);
  if (balLine) outKeys.push(balLine);
  if (live && nights > 7 && !charges.some(c => c.kind === 'Electricity')) outKeys.push('Read the electricity meter and add the charge');
  if (otaOpen.length) outKeys.push(`OTA payout not received yet: ${idrTxt(sum(otaOpen, () => true))} from ${r.channel}`);

  const label = `${r.room_name} · ${r.guest_name} · ${r.channel}`;
  return {
    main: { summary: label, description: block(keys) },
    arrive: { summary: `🛬 Arriving today: ${label}`, description: block(keys) },
    depart: { summary: `🔑 Check-out: ${label}`, description: block(outKeys) },
  };
}

async function syncReservationCalendar(at: string, cal: string, resId: string, prop: Property) {
  const ids = { m: calEventId(resId, 'm'), a: calEventId(resId, 'a'), d: calEventId(resId, 'd') };
  const { data: r } = await db.from('reservations').select('*').eq('id', resId).eq('property_id', prop.id).maybeSingle();
  if (!r || HIDDEN_STATUSES.includes(r.status)) {
    for (const id of Object.values(ids)) await removeEvent(at, cal, id);
    return 'removed';
  }
  const [{ data: pays }, { data: charges }, { data: pass }, { data: conf }] = await Promise.all([
    db.from('reservation_misc_payments').select('kind, method, amount, paid_on, ota_received_on').eq('reservation_id', resId).order('paid_on'),
    db.from('reservation_charges').select('kind, amount').eq('reservation_id', resId),
    db.from('reservation_files').select('id').eq('reservation_id', resId).eq('category', 'Passport').limit(1),
    db.from('reservation_history').select('id').eq('reservation_id', resId).eq('action', 'Confirmation email sent').limit(1),
  ]);
  const today = todayIn(prop.timezone), CAL_TZ = prop.timezone;
  const t = bookingCalendarText(r, (pays || []) as Pay[], (charges || []) as Chg[], !!pass?.length, !!conf?.length, APP_URL, today);
  const colorId = roomColor(r.room_name);
  const lastNight = r.departure_date > r.arrival_date ? isoAdd(r.departure_date, -1) : r.arrival_date;
  const at9 = (d: string) => ({ start: { dateTime: `${d}T09:00:00`, timeZone: CAL_TZ }, end: { dateTime: `${d}T09:15:00`, timeZone: CAL_TZ } });
  const pop = (minutes: number) => ({ useDefault: false, overrides: [{ method: 'popup', minutes }] });
  // Stay bar: all-day from arrival to the last night (Google's end date is exclusive = departure day)
  await upsertEvent(at, cal, ids.m, { ...t.main, colorId, transparency: 'transparent',
    start: { date: r.arrival_date }, end: { date: isoAdd(lastNight, 1) },
    reminders: pop(2 * 1440 - 9 * 60) });   // 2 days before arrival, 09:00
  await upsertEvent(at, cal, ids.a, { ...t.arrive, colorId, transparency: 'transparent', ...at9(r.arrival_date), reminders: pop(0) });
  // Check-out marker on the check-out date itself; notifies the day before at 09:00
  await upsertEvent(at, cal, ids.d, { ...t.depart, colorId, transparency: 'transparent', ...at9(r.departure_date), reminders: pop(1440) });
  return 'synced';
}

const calSyncLog = (pid: string, error: string | null) => saveConnection(pid, { cal_last_sync_at: new Date().toISOString(), cal_last_error: error });

// Removes events of bookings that no longer exist (or are cancelled / no-show)
async function removeLeftovers(at: string, cal: string, prop: Property) {
  const keep = new Set((await allRows('reservations', prop.id)).filter(r => !HIDDEN_STATUSES.includes(String(r.status))).map(r => String(r.id).replace(/-/g, '')));
  let page = '', removed = 0;
  do {
    const l = await gcal(at, `calendars/${encodeURIComponent(cal)}/events?maxResults=2500&fields=nextPageToken,items(id)${page ? '&pageToken=' + encodeURIComponent(page) : ''}`);
    if (!l.ok) throw calError(l);
    for (const ev of l.body.items || []) {
      const m = String(ev.id).match(/^ecl([0-9a-f]{32})[mad]$/);
      if (m && !keep.has(m[1])) { await removeEvent(at, cal, ev.id); removed++; }
    }
    page = l.body.nextPageToken || '';
  } while (page);
  return removed;
}

/* ── Google redirect after the admin approves access ───────── */
async function isMainAdmin(userId: string) {
  const { data } = await db.from('platform_admins').select('user_id').eq('user_id', userId).maybeSingle();
  return !!data;
}
async function handleCallback(url: URL) {
  if (url.searchParams.get('error')) return backToApp({ google: 'error', msg: url.searchParams.get('error')! });
  const st = await readState(url.searchParams.get('state') || '');
  if (!st || !(await isMainAdmin(st.u))) return backToApp({ google: 'error', msg: 'The link has expired. Please try again.' });
  const r = await fetch('https://oauth2.googleapis.com/token', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ code: url.searchParams.get('code') || '', client_id: CLIENT_ID, client_secret: CLIENT_SECRET, redirect_uri: REDIRECT_URI, grant_type: 'authorization_code' }),
  });
  const t = await r.json();
  if (!r.ok || !t.refresh_token) return backToApp({ google: 'error', msg: t.error_description || t.error || 'no_refresh_token' });
  const info = await (await fetch('https://openidconnect.googleapis.com/v1/userinfo', { headers: { Authorization: `Bearer ${t.access_token}` } })).json();
  const email = String(info.email || '').toLowerCase();
  if (!email) return backToApp({ google: 'error', msg: 'Google did not share the email address. Please try again.' });
  if (IS_TEST && email === LIVE_ACCOUNT) return backToApp({ google: 'error', msg: 'This account belongs to the live PMS. Use another Google account on the test copy.' });
  const missing = SCOPES.filter(x => x.startsWith('https://') && !String(t.scope || '').includes(x));
  if (missing.length) return backToApp({ google: 'error', msg: 'Some permissions were not ticked. Connect again and tick every box.' });
  const { data: used } = await db.from('google_connection').select('property_id').eq('email', email).not('refresh_token', 'is', null).neq('property_id', st.p);
  if (used?.length) return backToApp({ google: 'error', msg: 'This Google account is already used by another property.' });
  const prev = await getConnection(st.p);
  const same = prev && String(prev.email || '').toLowerCase() === email;
  const { error } = await db.from('google_connection').upsert({
    property_id: st.p, email, refresh_token: t.refresh_token, scopes: t.scope,
    root_folder_id: same ? prev.root_folder_id : null, calendar_id: same ? prev.calendar_id : null,
    cal_last_error: null, connected_at: new Date().toISOString(), connected_by: String(st.u),
  });
  if (error) return backToApp({ google: 'error', msg: 'Could not save the connection. Please try again.' });
  return backToApp({ google: 'connected' });
}

/* ── Main ──────────────────────────────────────────────────── */
Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  const url = new URL(req.url);
  try {
    if (req.method === 'GET' && (url.searchParams.has('code') || url.searchParams.has('error'))) return await handleCallback(url);

    // Database trigger → keep one booking's calendar events in step (authenticated by a shared secret)
    const calKey = req.headers.get('x-cal-sync');
    if (req.method === 'POST' && calKey) {
      const { data: sec } = await db.from('calendar_sync').select('secret').eq('id', 1).maybeSingle();
      if (!sec?.secret || sec.secret !== calKey) return fail('Forbidden', 403);
      const { reservation_id, property_id } = await req.json().catch(() => ({}));
      const { data: prop } = await db.from('properties').select('id, name, status, timezone').eq('id', property_id || '').maybeSingle();
      const c = prop && await getConnection(prop.id);
      if (!reservation_id || !c?.refresh_token || !c?.calendar_id) return json({ skipped: true });
      try {
        const res = await syncReservationCalendar(await accessToken(prop.id), c.calendar_id, String(reservation_id), prop);
        await calSyncLog(prop.id, null);
        return json({ ok: true, result: res });
      } catch (e) {
        await calSyncLog(prop.id, `${new Date().toISOString().slice(0, 16)} · ${(e as Error).message}`);
        return fail((e as Error).message, 500);
      }
    }

    // Everything else needs a signed-in PMS user
    const token = (req.headers.get('Authorization') || '').replace('Bearer ', '');
    const { data: { user } } = await db.auth.getUser(token);
    if (!user) return fail('Please sign in again.', 401);
    const who = user.email || 'unknown';

    const isForm = (req.headers.get('content-type') || '').includes('multipart/form-data');
    const form = isForm ? await req.formData() : null;
    const body = isForm ? {} : await req.json().catch(() => ({}));
    const action = String(form ? form.get('action') : body.action || '');

    // Which property, and what may this person do there?
    const pid = String((form ? form.get('property_id') : body.property_id) || '');
    if (!/^[0-9a-f-]{36}$/i.test(pid)) return fail('Choose a property first.');
    const [{ data: prop }, { data: member }, isAdmin] = await Promise.all([
      db.from('properties').select('id, name, status, timezone').eq('id', pid).maybeSingle(),
      db.from('property_members').select('role').eq('property_id', pid).eq('user_id', user.id).maybeSingle(),
      isMainAdmin(user.id),
    ]);
    const mayOpen = prop && (isAdmin || (member && prop.status !== 'archived' && (prop.status !== 'setup' || member.role === 'owner')));
    if (!mayOpen) return fail('You do not have access to this property.', 403);
    const mayWrite = isAdmin ? prop.status !== 'archived' : ['setup', 'trial', 'active', 'grace'].includes(prop.status);
    if (['upload', 'delete', 'rename-folder', 'email-send'].includes(action) && !mayWrite) return fail('This property is view only.', 403);
    const booking = async (id: unknown) => (await db.from('reservations').select('id, property_id, confirmation_number, guest_name').eq('id', String(id || '')).eq('property_id', pid).maybeSingle()).data;
    const fileRow = async (id: unknown) => (await db.from('reservation_files').select('*').eq('id', String(id || '')).eq('property_id', pid).maybeSingle()).data;

    switch (action) {
      case 'status': {
        const c = await getConnection(pid);
        return json({ configured: !!(CLIENT_ID && CLIENT_SECRET), connected: !!c?.refresh_token, email: isAdmin ? c?.email || null : null,
                      connected_at: c?.connected_at || null, can_manage: isAdmin });
      }
      case 'cal-status': {
        if (!isAdmin) return fail('Only the Main Admin can manage the calendar.', 403);
        const c = await getConnection(pid);
        return json({ connected: !!c?.refresh_token, scope_ok: String(c?.scopes || '').includes(CAL_SCOPE),
                      calendar_on: !!c?.calendar_id, last_sync_at: c?.cal_last_sync_at || null, last_error: c?.cal_last_error || null });
      }
      case 'cal-sync-all': {
        if (!isAdmin) return fail('Only the Main Admin can manage the calendar.', 403);
        const c = await getConnection(pid);
        if (!String(c?.scopes || '').includes(CAL_SCOPE)) return fail('Reconnect Google first and allow the Calendar permission.');
        const at = await accessToken(pid);
        const cal = await ensureCalendar(at, prop);
        const from = isoAdd(todayIn(prop.timezone), -60);
        const list = (await allRows('reservations', pid)).filter(x => String(x.departure_date) >= from && !HIDDEN_STATUSES.includes(String(x.status)));
        let synced = 0;
        const next = async () => { for (let x = list.pop(); x; x = list.pop()) { await syncReservationCalendar(at, cal, String(x.id), prop); synced++; } };
        await Promise.all([next(), next(), next(), next()]);
        const removed = await removeLeftovers(at, cal, prop);
        await calSyncLog(pid, null);
        return json({ synced, removed, calendar_id: cal });
      }
      case 'auth-url': {
        if (!isAdmin) return fail('Only the Main Admin can connect Google.', 403);
        if (!CLIENT_ID || !CLIENT_SECRET) return fail('Google client ID/secret are not set in Supabase secrets yet.');
        const c = await getConnection(pid);
        const p = new URLSearchParams({
          client_id: CLIENT_ID, redirect_uri: REDIRECT_URI, response_type: 'code', scope: SCOPES.join(' '),
          access_type: 'offline', prompt: 'consent select_account',
          ...(c?.email ? { login_hint: c.email } : {}), state: await makeState(user.id, pid),
        });
        return json({ url: `https://accounts.google.com/o/oauth2/v2/auth?${p}` });
      }
      case 'disconnect': {
        if (!isAdmin) return fail('Only the Main Admin can disconnect Google.', 403);
        const c = await getConnection(pid);
        if (c?.refresh_token) await fetch(`https://oauth2.googleapis.com/revoke?token=${encodeURIComponent(c.refresh_token)}`, { method: 'POST' }).catch(() => {});
        await saveConnection(pid, { refresh_token: null, connected_at: null });
        return json({ ok: true });
      }

      case 'upload': {
        const file = form?.get('file');
        const reservationId = String(form?.get('reservation_id') || '');
        const category = String(form?.get('category') || 'Other');
        if (!(file instanceof File)) return fail('No file received.');
        if (!CATEGORIES.includes(category)) return fail('Unknown category.');
        const ext = (file.name.split('.').pop() || '').toLowerCase();
        if (!ALLOWED_EXT.includes(ext)) return fail('This file type is not allowed. Use PDF, JPG, PNG, HEIC, Word or Excel.');
        if (file.size > MAX_BYTES) return fail('File is larger than 10 MB.');
        const res = await booking(reservationId);
        if (!res) return fail('Reservation not found.', 404);

        const at = await accessToken(pid);
        const folderId = await bookingFolder(at, res);
        const boundary = 'ecl' + crypto.randomUUID();
        const meta = JSON.stringify({ name: file.name, parents: [folderId] });
        const payload = new Blob([
          `--${boundary}\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n${meta}\r\n--${boundary}\r\nContent-Type: ${file.type || 'application/octet-stream'}\r\n\r\n`,
          new Uint8Array(await file.arrayBuffer()),
          `\r\n--${boundary}--`,
        ]);
        const up = await fetch('https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart&fields=id,name,mimeType,size', {
          method: 'POST', headers: { Authorization: `Bearer ${at}`, 'Content-Type': `multipart/related; boundary=${boundary}` }, body: payload,
        });
        const g = await up.json();
        if (!up.ok) return fail('Google Drive upload failed: ' + (g?.error?.message || up.status), 502);
        const { data: row, error } = await db.from('reservation_files').insert({
          reservation_id: res.id, drive_file_id: g.id, name: g.name || file.name, mime_type: g.mimeType || file.type,
          size_bytes: Number(g.size || file.size), category, uploaded_by: who,
        }).select().single();
        if (error) return fail(error.message, 500);
        if (category === 'Invoice') {
          // Every click adds a new invoice; older ones stay until staff delete them
          await logHistory(res.id, who, 'Invoice generated', row.name);
        } else {
          await logHistory(res.id, who, 'File uploaded', `${category} · ${row.name}`);
        }
        return json({ file: row });
      }

      case 'download': {
        const f = await fileRow(body.file_id);
        if (!f) return fail('File not found.', 404);
        const at = await accessToken(pid);
        const r = await fetch(`https://www.googleapis.com/drive/v3/files/${f.drive_file_id}?alt=media`, { headers: { Authorization: `Bearer ${at}` } });
        if (!r.ok) return fail(r.status === 404 ? 'This file is no longer in Google Drive.' : 'Could not open the file from Google Drive.', r.status === 404 ? 404 : 502);
        return new Response(r.body, { headers: { ...cors,
          'Content-Type': f.mime_type || 'application/octet-stream',
          'Content-Disposition': `inline; filename*=UTF-8''${encodeURIComponent(f.name)}` } });
      }

      case 'delete': {
        const f = await fileRow(body.file_id);
        if (!f) return fail('File not found.', 404);
        const at = await accessToken(pid);
        await drive(at, `files/${f.drive_file_id}`, { method: 'PATCH', body: JSON.stringify({ trashed: true }) });  // to Drive trash (30 days)
        await db.from('reservation_files').delete().eq('id', f.id);
        await logHistory(f.reservation_id, who, 'File deleted', `${f.category} · ${f.name}`, true);
        return json({ ok: true });
      }

      case 'rename-folder': {
        const res = await booking(body.reservation_id);
        if (!res) return fail('Reservation not found.', 404);
        const { data: row } = await db.from('reservation_drive_folders').select('folder_id').eq('reservation_id', res.id).maybeSingle();
        if (!row) return json({ ok: true, skipped: 'no folder yet' });
                const at = await accessToken(pid);
        await drive(at, `files/${row.folder_id}`, { method: 'PATCH', body: JSON.stringify({ name: folderName(res) }) });
        return json({ ok: true });
      }

      case 'email-preview':
      case 'email-send': {
        const kind = body.kind === 'cancellation' ? 'cancellation' : 'confirmation';
        if (!await booking(body.reservation_id)) return fail('Reservation not found.', 404);
        let mail;
        try { mail = await buildEmail(String(body.reservation_id || ''), kind); }
        catch (e) { return fail(String((e as Error).message)); }
        if (action === 'email-preview') return json({ to: mail.to, from: mail.from, subject: mail.subject, html: mail.html });
        const at = await accessToken(pid);
        const id = await sendGmail(at, mail);
        await db.from('reservation_history').insert({
          reservation_id: mail.reservation.id, changed_by: who,
          action: kind === 'confirmation' ? 'Confirmation email sent' : 'Cancellation email sent',
          changes: { sent_to: { old: null, new: mail.to } },
        });
        return json({ ok: true, id, to: mail.to });
      }

      case 'backup-db': {
        if (!isAdmin) return fail('Only the Main Admin can run backups.', 403);
        return json({ ok: true, ...(await backupDatabase(await accessToken(pid), who, prop)) });
      }

      default:
        return fail('Unknown action.');
    }
  } catch (e) {
    return fail(String((e as Error)?.message || e), 500);
  }
});
