New empty project: run `baseline.sql`, then every migration from `20270102_admin_and_team.sql` onward.
Existing live project: run `20270101_multi_property.sql`, then the later ones.
Tests: `tests/separation.py` (local copy only), `tests/quick_attack.sql` (hosted test project, rolls itself back).
