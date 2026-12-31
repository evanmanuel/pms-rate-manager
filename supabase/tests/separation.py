"""Property separation tests. Run against a throwaway local copy only: python3 supabase/tests/separation.py <db>"""
import subprocess, sys, json
DB = sys.argv[1]; fails = 0; n = 0
U = {k: f"00000000-0000-0000-0000-0000000000{i:02d}" for i, k in enumerate(['admin','ownerA','staffA','ownerB','staffB','both','stranger'], 1)}
A, B, C = ("aaaaaaaa-0000-0000-0000-000000000001", "bbbbbbbb-0000-0000-0000-000000000002", "cccccccc-0000-0000-0000-000000000003")
RA, RB = ("a1a1a1a1-0000-0000-0000-000000000001", "b1b1b1b1-0000-0000-0000-000000000002")
def run(sql):
    r = subprocess.run(['psql','-h','/tmp','-p','5499','-U','postgres','-d',DB,'-qAt','-v','ON_ERROR_STOP=1'], input=sql, text=True, capture_output=True)
    return r.stdout.strip(), r.stderr.strip()
def sup(sql):
    o, e = run(sql); assert not e or 'ERROR' not in e, e; return o
def as_(who, prop, sql, keep=False):
    claims = json.dumps({'sub': U[who], 'email': who + '@t.id', 'role': 'authenticated'}) if who != 'anon' else '{"role":"anon"}'
    hdr = json.dumps({'x-property-id': prop}) if prop is not None else '{}'
    return run(f"begin; select set_config('request.jwt.claims','{claims}',true) \\g /dev/null\nselect set_config('request.headers','{hdr}',true) \\g /dev/null\nset local role {'anon' if who=='anon' else 'authenticated'};\n{sql};\n{'commit' if keep else 'rollback'};")
def check(name, got, want):
    global fails, n; n += 1
    out, err = got
    ok = (('ERROR' in err) if want == 'ERR' else ('ERROR' not in err and out == str(want)))
    if want == 'ERR' and '-v' in sys.argv: print('  blocked:', name, '->', err.split('ERROR:')[-1].split(chr(10))[0].strip()[:110])
    if not ok: fails += 1; print('FAIL', name, '| want', want, '| got', out[:200], err[:300])

users = ','.join(f"('{v}','{k}@t.id')" for k, v in U.items())
bk = lambda i, p, num: f"('{i}','{p}','{num}','Guest {num}','2027-02-01','2027-02-04',500000,'Room 1','Direct','new')"
sup(f"""insert into auth.users(id,email) values {users};
insert into platform_admins values ('{U['admin']}');
insert into properties(id,name,status,max_rooms,timezone) values ('{A}','Alpha','active',5,'Asia/Makassar'),('{B}','Beta','active',2,'Asia/Jakarta'),('{C}','Gamma','setup',5,'Asia/Jayapura');
insert into property_members values ('{A}','{U['ownerA']}','ownerA@t.id','owner'),('{A}','{U['staffA']}','staffA@t.id','staff'),('{B}','{U['ownerB']}','ownerB@t.id','owner'),('{B}','{U['staffB']}','staffB@t.id','staff'),('{A}','{U['both']}','both@t.id','owner'),('{B}','{U['both']}','both@t.id','staff'),('{C}','{U['staffA']}','staffA@t.id','staff');
insert into rooms(property_id,name) values ('{A}','Room 1'),('{B}','Room 1');
insert into channels(property_id,name) values ('{A}','Direct'),('{B}','Direct');
insert into reservations(id,property_id,confirmation_number,guest_name,arrival_date,departure_date,rate,room_name,channel,notes) values {bk(RA,A,'N1')},{bk(RB,B,'N1')};
insert into reservation_misc_payments(reservation_id,kind,method,amount,notes) values ('{RA}','Misc','Bank Transfer',100,'x'),('{RB}','Misc','Bank Transfer',100,'x');
insert into reservation_charges(reservation_id,kind,amount,notes) values ('{RA}','Misc',50,'x'),('{RB}','Misc',50,'x');
insert into reservation_files(reservation_id,property_id,category,name,drive_file_id) select id,property_id,'Passport','p.jpg','d'||property_id from reservations;
insert into expenses(property_id,kind,amount,notes) select id,'Misc',10,'x' from properties where status='active';
insert into app_settings(property_id,key,value) select id,k,'{{}}'::jsonb from properties, unnest(array['bank','backup']) k where status='active';
insert into todo_dismissals(property_id,key) values ('{A}','k'),('{B}','k');
insert into google_connection(property_id) values ('{A}'),('{B}');""")
TABLES = ['reservations','rooms','channels','reservation_misc_payments','reservation_charges','reservation_files','reservation_history','todo_dismissals','expenses','app_settings']

# --- reading another property
for t in TABLES:
    for who, own, other in [('ownerA',A,B),('staffA',A,B),('ownerB',B,A),('staffB',B,A)]:
        check(f'{who} asks for other property: {t}', as_(who, other, f'select count(*) from {t}'), 0)
        check(f'{who} own header, other rows: {t}', as_(who, own, f"select count(*) from {t} where property_id<>'{own}'"), 0)
    for h in (None, '', 'junk', C): check(f'ownerA header {h!r}: {t}', as_('ownerA', h, f'select count(*) from {t}'), 0)
    check(f'stranger: {t}', as_('stranger', A, f'select count(*) from {t}'), 0)
    check(f'anon: {t}', as_('anon', A, f'select count(*) from {t}'), 'ERR')
    check(f'admin A only: {t}', as_('admin', A, f"select count(*)>0 and bool_and(property_id='{A}') from {t}"), 't')
for t in ['google_connection','reservation_drive_folders','calendar_sync','platform_admins']:
    for who in ['ownerA','staffA','admin','anon']: check(f'{who} secret table {t}', as_(who, A, f'select count(*) from {t}'), 'ERR')

# --- roles
check('staff reads bookings', as_('staffA', A, 'select count(*) from reservations'), 1)
check('staff no expenses', as_('staffA', A, 'select count(*) from expenses'), 0)
check('staff no expense add', as_('staffA', A, "insert into expenses(kind,amount,notes) values('Misc',1,'x')"), 'ERR')
check('owner reads expenses', as_('ownerA', A, 'select count(*) from expenses'), 1)
check('owner adds expense', as_('ownerA', A, "insert into expenses(kind,amount,notes) values('Misc',1,'x') returning property_id"), A)
check('staff bank visible for invoice', as_('staffA', A, 'select key from app_settings'), 'bank')
check('owner cannot see backup info', as_('ownerA', A, 'select key from app_settings'), 'bank')
check('staff cannot edit bank', as_('staffA', A, "with u as (update app_settings set value='{\"x\":1}' returning 1) select count(*) from u"), 0)
check('staff cannot add room', as_('staffA', A, "insert into rooms(name) values('R9')"), 'ERR')
check('staff cannot rename room', as_('staffA', A, "with u as (update rooms set name='z' returning 1) select count(*) from u"), 0)
check('staff cannot remove channel', as_('staffA', A, "with u as (delete from channels returning 1) select count(*) from u"), 0)
check('both: owner at A', as_('both', A, 'select count(*) from expenses'), 1)
check('both: staff at B', as_('both', B, 'select count(*) from expenses'), 0)
check('staff cannot delete booking', as_('staffA', A, "with u as (delete from reservations returning 1) select count(*) from u"), 0)
check('staff cannot mark OTA payout', as_('staffA', A, "with u as (update reservation_misc_payments set ota_received_on=current_date returning 1) select count(*) from u"), 0)
check('staff adds payment', as_('staffA', A, f"insert into reservation_misc_payments(reservation_id,amount,notes) values('{RA}',5,'x') returning property_id"), A)

# --- writing into another property
check('booking into B', as_('ownerA', A, f"insert into reservations(property_id,confirmation_number,guest_name,arrival_date,departure_date,rate) values('{B}','X','x','2027-03-01','2027-03-02',1)"), 'ERR')
check('booking with B header', as_('ownerA', B, "insert into reservations(confirmation_number,guest_name,arrival_date,departure_date,rate) values('X','x','2027-03-01','2027-03-02',1)"), 'ERR')
check('payment on B booking', as_('ownerA', A, f"insert into reservation_misc_payments(reservation_id,amount,notes) values('{RB}',5,'x')"), 'ERR')
check('payment on B booking, faked id', as_('ownerA', A, f"insert into reservation_misc_payments(reservation_id,property_id,amount,notes) values('{RB}','{A}',5,'x')"), 'ERR')
check('charge on B booking', as_('ownerA', A, f"insert into reservation_charges(reservation_id,kind,amount,notes) values('{RB}','Misc',5,'x')"), 'ERR')
check('cancel B booking', as_('ownerA', A, f"select cancel_with_misc('{RB}')"), 'ERR')
check('deposit of B booking', as_('ownerA', A, f"select deposit_held('{RB}')"), 0)
check('edit B booking', as_('ownerA', A, f"with u as (update reservations set guest_name='h' where id='{RB}' returning 1) select count(*) from u"), 0)
check('move booking to B', as_('ownerA', A, f"update reservations set property_id='{B}' where id='{RA}' returning property_id"), A)
check('settings into B', as_('ownerA', A, f"insert into app_settings(property_id,key,value) values('{B}','z','{{}}')"), 'ERR')
check('delete B payments', as_('ownerA', A, f"with u as (delete from reservation_misc_payments where property_id='{B}' returning 1) select count(*) from u"), 0)
check('forge history', as_('ownerA', A, f"insert into reservation_history(reservation_id,action) values('{RA}','x')"), 'ERR')

# --- raising own rights
check('make myself member', as_('ownerA', A, f"insert into property_members values('{B}','{U['ownerA']}','x','owner')"), 'ERR')
check('staff to owner', as_('staffA', A, "update property_members set role='owner'"), 'ERR')
check('make myself admin', as_('ownerA', A, f"insert into platform_admins values('{U['ownerA']}')"), 'ERR')
for col, v in [('max_rooms','99'),('status',"'active'"),('name',"'x'")]:
    check(f'owner changes {col}', as_('ownerA', A, f'update properties set {col}={v}'), 'ERR')
check('owner edits profile only own', as_('ownerA', A, "with u as (update properties set phone='08123456789' returning id) select string_agg(id::text,',') from u"), A)
check('staff cannot edit profile', as_('staffA', A, "with u as (update properties set phone='08123456789' returning id) select count(*) from u"), 0)
check('no new property', as_('ownerA', A, "insert into properties(name) values('x')"), 'ERR')
check('run no-show for others', as_('ownerA', A, "select cal_sync_notify(gen_random_uuid(),gen_random_uuid())"), 'ERR')

# --- property list and members
for who, want in [('admin',3),('ownerA',1),('staffA',1),('both',2),('stranger',0)]:
    check(f'{who} property list', as_(who, None, 'select count(*) from properties'), want)
check('owner sees own team', as_('ownerA', A, 'select count(*) from property_members'), 3)
check('owner not B team', as_('ownerA', B, 'select count(*) from property_members'), 1)
check('staff sees only self', as_('staffB', B, 'select count(*) from property_members'), 1)

# --- plan and payments
sup(f"insert into property_plans(property_id,trial_ends,paid_until,monthly_price) select id,current_date-3,null,250000 from properties on conflict(property_id) do update set trial_ends=excluded.trial_ends")
check('owner reads own plan', as_('ownerA', A, 'select count(*) from property_plans'), 1)
check('owner not B plan', as_('ownerA', B, 'select count(*) from property_plans'), 0)
check('staff no plan', as_('staffA', A, 'select count(*) from property_plans'), 0)
check('owner cannot extend', as_('ownerA', A, "update property_plans set paid_until='2099-01-01'"), 'ERR')
check('owner cannot pay himself', as_('ownerA', A, f"select admin_add_payment('{A}',current_date,1,1,'')"), 'ERR')
check('owner cannot use admin save', as_('ownerA', A, f"select admin_save_property('{A}','Alpha',500,'Asia/Jakarta','active')"), 'ERR')
check('owner sees no payment list of admin', as_('ownerA', A, f"select count(*) from admin_payments('{A}')"), 0)
check('payment extends from last covered day', as_('admin', A, f"select admin_add_payment('{A}',current_date,250000,2,'x') = ((current_date-3)+interval '2 months')::date"), 't')
check('payment sets active', as_('admin', A, f"select admin_add_payment('{A}',current_date,1,1,'') \\g /dev/null\nselect status from properties where id='{A}'"), 'active')
check('future payment refused', as_('admin', A, f"select admin_add_payment('{A}',current_date+2,1,1,'')"), 'ERR')
check('trial starts one month', as_('admin', B, f"select admin_save_property('{B}','Beta',2,'Asia/Jakarta','trial') \\g /dev/null\nselect trial_ends = (app_today('{B}')+interval '1 month')::date from property_plans where property_id='{B}'"), 't')

# --- same room name in two properties
as_('ownerA', A, "update rooms set name='Suite'", keep=True)
check('rename touched A', (sup(f"select room_name from reservations where id='{RA}'"), ''), 'Suite')
check('rename left B alone', (sup(f"select room_name from reservations where id='{RB}'"), ''), 'Room 1')
check('duplicate room same property', as_('ownerA', A, "insert into rooms(name) values('suite')"), 'ERR')
check('room limit ok', as_('ownerB', B, "insert into rooms(name) values('Room 2')"), '')
check('room limit blocks', as_('ownerB', B, "insert into rooms(name) values('Room 2'),('Room 3')"), 'ERR')
check('bank settings save again', as_('ownerA', A, "insert into app_settings(key,value) values('bank','{\"a\":1}') on conflict(property_id,key) do update set value=excluded.value returning property_id"), A)

# --- status
for st, w in [('view_only',False),('grace',True),('archived',None)]:
    sup(f"update properties set status='{st}' where id='{A}'")
    check(f'{st} owner read', as_('ownerA', A, 'select count(*) from reservations'), 0 if w is None else 1)
    for who in ('ownerA','staffA'):
        check(f'{st} {who} add', as_(who, A, "insert into reservations(confirmation_number,guest_name,arrival_date,departure_date,rate) values('X','x','2027-03-01','2027-03-02',1)"), '' if w else 'ERR')
        check(f'{st} {who} edit', as_(who, A, "with u as (update reservations set notes='q' returning 1) select count(*) from u"), 1 if w else 0)
        check(f'{st} {who} payment', as_(who, A, f"insert into reservation_misc_payments(reservation_id,amount,notes) values('{RA}',5,'x')"), '' if w else 'ERR')
    check(f'{st} cancel', as_('ownerA', A, f"select cancel_with_misc('{RA}')"), '' if w else 'ERR')
    check(f'{st} admin reads', as_('admin', A, 'select count(*) from reservations'), 1)
sup(f"update properties set status='active' where id='{A}'")

# --- normal work, no-show per property, deletion
o, e = as_('staffA', A, f"select cancel_with_misc('{RA}'); select status from reservations where id='{RA}'"); check('staff cancels', (o.strip(), e), 'Cancelled')
sup(f"update properties set status='archived' where id='{B}'; insert into reservations(property_id,confirmation_number,guest_name,arrival_date,departure_date,rate) select id,'OLD','o',current_date-5,current_date-3,1000 from properties where id in ('{A}','{B}')")
sup("select mark_no_shows()")
check('no-show', (sup("select string_agg(p.name||':'||r.status,',' order by p.name) from reservations r join properties p on p.id=r.property_id where confirmation_number='OLD'"), ''), 'Alpha:No-show,Beta:New Reservation')
sup(f"delete from reservations where id='{RA}'")
check('booking delete cleans up', (sup(f"select count(*) from reservation_history where reservation_id='{RA}'"), ''), 0)
sup(f"delete from properties where id='{B}'")
check('property delete leaves A', (sup(f"select count(*) from expenses where property_id='{A}'")+sup(f"select count(*) from reservations where property_id='{B}'"), ''), '10')
print(f'{n-fails}/{n} passed'); sys.exit(bool(fails))
