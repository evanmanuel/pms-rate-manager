-- Short separation check for a hosted test project. Everything is rolled back; the result arrives as the final "ROLLBACK" message.
do $$
declare a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); oa uuid := gen_random_uuid(); sa uuid := gen_random_uuid(); rb uuid := gen_random_uuid();
  t text; n int; o text := ''; bad int := 0; ok int := 0; s text;
begin
  insert into auth.users(id,email) values (oa,'oa@test.invalid'),(sa,'sa@test.invalid');
  insert into properties(id,name,status) values (a,'A','active'),(b,'B','active');
  insert into property_members values (a,oa,'oa','owner'),(a,sa,'sa','staff');
  insert into rooms(property_id,name) values (a,'Room 1'),(b,'Room 1'); insert into channels(property_id,name) values (a,'D'),(b,'D');
  insert into reservations(id,property_id,confirmation_number,guest_name,arrival_date,departure_date,rate,notes) values (rb,b,'N','g','2027-02-01','2027-02-02',1,'n'),(gen_random_uuid(),a,'N','g','2027-02-01','2027-02-02',1,'n');
  insert into reservation_misc_payments(reservation_id,amount,notes) select id,5,'x' from reservations;
  insert into reservation_charges(reservation_id,kind,amount,notes) select id,'Misc',5,'x' from reservations;
  insert into expenses(property_id,kind,amount,notes) values (a,'Misc',1,'x'),(b,'Misc',1,'x');
  insert into app_settings(property_id,key,value) values (a,'bank','{}'),(b,'bank','{}');
  insert into todo_dismissals(property_id,key) values (a,'k'),(b,'k');
  perform set_config('request.jwt.claims', json_build_object('sub',oa,'role','authenticated','email','oa')::text, true);
  execute 'set local role authenticated';
  foreach t in array array['reservations','rooms','channels','reservation_misc_payments','reservation_charges','expenses','app_settings','todo_dismissals'] loop
    perform set_config('request.headers', json_build_object('x-property-id',b)::text, true);
    execute format('select count(*) from %I', t) into n; if n = 0 then ok := ok+1; else bad := bad+1; o := o||' LEAK:'||t; end if;
    perform set_config('request.headers', json_build_object('x-property-id',a)::text, true);
    execute format('select count(*) from %I', t) into n; if n = 1 then ok := ok+1; else bad := bad+1; o := o||' OWN:'||t||n; end if;
  end loop;
  foreach s in array array[
    format('insert into reservation_misc_payments(reservation_id,amount,notes) values(%L,5,''x'')', rb),
    format('select cancel_with_misc(%L)', rb),
    format('insert into expenses(property_id,kind,amount,notes) values(%L,''Misc'',1,''x'')', b),
    format('insert into property_members values(%L,%L,''x'',''owner'')', b, oa),
    format('insert into platform_admins values(%L)', oa),
    'update properties set max_rooms=99', 'select * from google_connection', 'select * from calendar_sync'] loop
    begin execute s; bad := bad+1; o := o||' ALLOWED:'||s; exception when others then ok := ok+1; end;
  end loop;
  perform set_config('request.jwt.claims', json_build_object('sub',sa,'role','authenticated','email','sa')::text, true);
  select count(*) into n from expenses; if n = 0 then ok := ok+1; else bad := bad+1; o := o||' STAFF-FINANCE'; end if;
  select count(*) into n from reservations; if n = 1 then ok := ok+1; else bad := bad+1; o := o||' STAFF-OWN'; end if;
  execute 'reset role';
  raise exception 'ROLLBACK | passed % | failed % |%', ok, bad, o;
end $$;
