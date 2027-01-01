-- Disposable fixture. Administrator assignments not production authority or legal appointments.
INSERT INTO guardian_prime.compliance_record(project_id,record_id)
SELECT 'PROJECT-A',('00000000-0000-4000-8000-'||lpad(g::text,12,'0'))::uuid FROM generate_series(201,212) g;
INSERT INTO guardian_prime.compliance_record(project_id,record_id) VALUES('PROJECT-B','00000000-0000-4000-8000-000000000201');
INSERT INTO guardian_prime.approval_request_grant(project_id,record_id,actor_id)
SELECT project_id,record_id,CASE WHEN project_id='PROJECT-A' THEN 'ACTOR-A' ELSE 'ACTOR-B' END
FROM guardian_prime.compliance_record WHERE record_id::text>='00000000-0000-4000-8000-000000000201';
INSERT INTO guardian_prime.approval_authority_assignment(project_id,record_id,actor_id,action_type,appointment_reference,effective_at,active)
SELECT project_id,record_id,'ACTOR-A2','PUBLICATION_RELEASE','FIXTURE-APPOINTMENT',clock_timestamp()-interval '1 hour',true
FROM guardian_prime.compliance_record WHERE project_id='PROJECT-A' AND record_id::text>='00000000-0000-4000-8000-000000000201';
-- Prove independence at actor level even when requester also has an assignment.
INSERT INTO guardian_prime.approval_authority_assignment(project_id,record_id,actor_id,action_type,appointment_reference,effective_at,active)
VALUES('PROJECT-A','00000000-0000-4000-8000-000000000203','ACTOR-A','PUBLICATION_RELEASE','FIXTURE-SELF',clock_timestamp()-interval '1 hour',true);
