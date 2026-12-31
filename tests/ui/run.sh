bash /tmp/pgup.sh
P="psql -h /tmp -p 5499 -U postgres -q"; [ -f /tmp/srv.pid ] && kill $(cat /tmp/srv.pid) 2>/dev/null; sleep .5
$P -d postgres -c "drop database if exists e2e with (force)" -c "create database e2e template mp" 2>&1 | grep -v NOTICE
$P -d e2e -c "alter table properties drop constraint properties_logo_check, add constraint properties_logo_check check (logo_url ~ '^(https://|http://localhost)')"
cd /home/claude/dev; node server.mjs e2e > /tmp/srv.log 2>&1 & echo $! > /tmp/srv.pid; sleep 2; cd /home/claude/dev; timeout 200 node e2e.mjs; tail -3 /tmp/srv.log
