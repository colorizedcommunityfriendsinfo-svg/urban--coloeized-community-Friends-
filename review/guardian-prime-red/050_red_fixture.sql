-- Disposable records and explicit authorization, after prior review suites.
INSERT INTO guardian_prime.compliance_record(project_id,record_id)
SELECT 'PROJECT-A', ('00000000-0000-4000-8000-'||lpad(g::text,12,'0'))::uuid FROM generate_series(1,16) g;
INSERT INTO guardian_prime.compliance_record(project_id,record_id)
VALUES('PROJECT-B','00000000-0000-4000-8000-000000000014');
INSERT INTO guardian_prime.record_permission(project_id,record_id,actor_id,can_activate,can_release,can_place_hold)
SELECT project_id,record_id,'ACTOR-A',true,false,true
FROM guardian_prime.compliance_record WHERE project_id='PROJECT-A' AND record_id<>'00000000-0000-4000-8000-000000000016';
INSERT INTO guardian_prime.record_permission(project_id,record_id,actor_id,can_activate,can_release,can_place_hold)
SELECT project_id,record_id,'ACTOR-RELEASE',false,true,false
FROM guardian_prime.compliance_record WHERE project_id='PROJECT-A';
INSERT INTO guardian_prime.record_permission(project_id,record_id,actor_id,can_activate,can_release,can_place_hold)
SELECT project_id,record_id,'ACTOR-B',true,false,true FROM guardian_prime.compliance_record WHERE project_id='PROJECT-B';
-- Explicit fixture grant lets a release login temporarily map to ACTOR-A,
-- proving that another login cannot satisfy the independent actor check.
UPDATE guardian_prime.record_permission SET can_release=true
WHERE project_id='PROJECT-A' AND actor_id='ACTOR-A' AND record_id='00000000-0000-4000-8000-000000000003';
