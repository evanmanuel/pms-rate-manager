// Supabase Edge Function: admin-users
// Adds, removes and resets logins for one property ("Team" in Settings).
//   Main Admin: owners and staff of any property.   Owner: staff of their own property only.
// The secret key is provided by Supabase on the server (never in the website).

import { createClient } from 'npm:@supabase/supabase-js@2';

// New-style secret key first; the older service_role key only where the new one doesn't exist yet.
const serverKey = (): string => {
  try { const k = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') || '{}').default; if (k) return k; } catch (_) { /* not set */ }
  return Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
};

const MIN_PASSWORD = 8;
const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } });

class Stop extends Error { status: number; constructor(msg: string, status = 400) { super(msg); this.status = status; } }
// deno-lint-ignore no-explicit-any
const must = async (q: any) => { const { data, error } = await q; if (error) throw new Stop(error.message); return data; };

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  try {
    const db = createClient(Deno.env.get('SUPABASE_URL')!, serverKey(),
      { auth: { persistSession: false, autoRefreshToken: false } });

    // Who is calling, and what may they do at this property?
    const token = (req.headers.get('Authorization') || '').replace('Bearer ', '');
    const { data: { user }, error: userErr } = await db.auth.getUser(token);
    if (userErr || !user) throw new Stop('Please sign in again.', 401);
    const b = await req.json();
    const pid = String(b.property_id || '');
    const membership = (uid: string) => must(db.from('property_members').select('role').eq('property_id', pid).eq('user_id', uid).maybeSingle());
    const isMainAdmin = async (uid: string) => !!(await must(db.from('platform_admins').select('user_id').eq('user_id', uid).maybeSingle()));

    const property = await must(db.from('properties').select('id, name, status').eq('id', pid).maybeSingle());
    const admin = await isMainAdmin(user.id);
    const me = property ? await membership(user.id) : null;
    if (!property || !(admin || me?.role === 'owner')) throw new Stop('You cannot manage people at this property.', 403);
    if (!admin && !['setup', 'trial', 'active', 'grace'].includes(property.status)) throw new Stop('This property is view only.', 403);

    if (b.action === 'add') {
      const email = String(b.email || '').trim().toLowerCase();
      const role = b.role === 'owner' ? 'owner' : 'staff';
      if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) throw new Stop('Enter a valid email address.');
      if (role === 'owner' && !admin) throw new Stop('Only the Main Admin can add an owner.', 403);
      let uid = await must(db.rpc('find_login', { p_email: email }));
      const existing = !!uid;
      if (uid) {
        if (await isMainAdmin(uid)) throw new Stop('The Main Admin already has access to every property.');
        if (await membership(uid)) throw new Stop('This person is already in the team.');
      } else {
        if (String(b.password || '').length < MIN_PASSWORD) throw new Stop(`This is a new login: enter a password of at least ${MIN_PASSWORD} characters.`);
        const { data, error } = await db.auth.admin.createUser({ email, password: b.password, email_confirm: true });
        if (error) throw new Stop(error.message);
        uid = data.user.id;
      }
      const { error } = await db.from('property_members').insert({ property_id: pid, user_id: uid, email, role });
      if (error) { if (!existing) await db.auth.admin.deleteUser(uid); throw new Stop(error.message); }
      return json({ ok: true, existing });
    }

    // Deletes an archived property for good, with the logins that were only used there
    if (b.action === 'delete-property') {
      if (!admin) throw new Stop('Only the Main Admin can delete a property.', 403);
      if (property.status !== 'archived') throw new Stop('Archive the property first.');
      if (String(b.name || '').trim() !== property.name) throw new Stop('The name does not match.');
      const members = await must(db.from('property_members').select('user_id').eq('property_id', pid));
      const logos = await db.storage.from('logos').list(pid);
      await must(db.from('properties').delete().eq('id', pid));
      if (logos.data?.length) await db.storage.from('logos').remove(logos.data.map((f: { name: string }) => `${pid}/${f.name}`));
      let logins = 0;
      for (const m of members) {
        const other = await must(db.from('property_members').select('property_id').eq('user_id', m.user_id).limit(1));
        if (!other.length && !(await isMainAdmin(m.user_id)) && !(await db.auth.admin.deleteUser(m.user_id)).error) logins++;
      }
      return json({ ok: true, logins_removed: logins });
    }

    // The other actions are about one person already in this property's team
    const uid = String(b.user_id || '');
    const target = await membership(uid);
    if (!target) throw new Stop('This person is not in the team.', 404);
    if (!admin && target.role !== 'staff') throw new Stop('Only the Main Admin can change an owner.', 403);
    const elsewhere = (await must(db.from('property_members').select('property_id').eq('user_id', uid).neq('property_id', pid))).length > 0;

    if (b.action === 'password') {
      if (!admin && elsewhere) throw new Stop('This login is also used at another property. Ask the Main Admin to set the password.', 403);
      if (String(b.password || '').length < MIN_PASSWORD) throw new Stop(`Use at least ${MIN_PASSWORD} characters.`);
      const { error } = await db.auth.admin.updateUserById(uid, { password: b.password });
      if (error) throw new Stop(error.message);
      return json({ ok: true });
    }
    if (b.action === 'remove') {
      await must(db.from('property_members').delete().eq('property_id', pid).eq('user_id', uid));
      // No property left: the login itself is removed too (never the Main Admin's)
      if (!elsewhere && !(await isMainAdmin(uid))) {
        const { error } = await db.auth.admin.deleteUser(uid);
        if (error) throw new Stop(error.message);
      }
      return json({ ok: true, login_removed: !elsewhere });
    }
    throw new Stop('Unknown action.');
  } catch (e) {
    return json({ error: String((e as Error)?.message || e) }, e instanceof Stop ? e.status : 500);
  }
});
