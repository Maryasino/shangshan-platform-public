-- Run against a local database with migrations 0001–0008 as a role that can seed fixtures.
begin;
set local plpgsql.check_asserts = on;

do $test$
declare
  student uuid := gen_random_uuid();
  mentor uuid := gen_random_uuid();
  other_mentor uuid := gen_random_uuid();
  project uuid := gen_random_uuid();
  previous_submission uuid := gen_random_uuid();
  current_submission uuid := gen_random_uuid();
  midterm_submission uuid := gen_random_uuid();
  decision text;
begin
  insert into auth.users (id) values (student), (mentor), (other_mentor);
  insert into public.profiles (id, real_name, role, status) values
    (student, 'Student', 'student', 'approved'),
    (mentor, 'Mentor', 'mentor', 'approved'),
    (other_mentor, 'Other mentor', 'mentor', 'approved');
  insert into public.projects (id, name, owner_id, mentor_id) values (project, 'Review test', student, mentor);
  insert into public.project_stage_submissions (id, project_id, stage_id, version, submitted_by, submitter_name) values
    (previous_submission, project, 'opening', 1, student, 'Student'),
    (current_submission, project, 'opening', 2, student, 'Student'),
    (midterm_submission, project, 'midterm', 1, student, 'Student');

  set local role authenticated;
  perform set_config('request.jwt.claim.sub', student::text, true);
  update public.project_stage_submissions set status = 'approved' where id = current_submission;
  assert not found, 'Student reviewed a submission';

  perform set_config('request.jwt.claim.sub', other_mentor::text, true);
  update public.project_stage_submissions set status = 'returned' where id = current_submission;
  assert not found, 'Unassigned mentor reviewed a submission';

  perform set_config('request.jwt.claim.sub', mentor::text, true);
  begin
    update public.project_stage_submissions set assessment = 'unexpected' where id = current_submission;
    raise exception 'Review permission granted access to the assessment column';
  exception when insufficient_privilege then null;
  end;
  begin
    update public.project_stage_submissions set status = 'approved' where id = previous_submission;
    raise exception 'Superseded version was accepted for review';
  exception when check_violation then null;
  end;

  update public.project_stage_submissions set status = 'approved' where id = current_submission returning status into decision;
  assert decision is not distinct from 'approved', 'Assigned mentor could not approve the latest submission';
  update public.project_stage_submissions set status = 'returned' where id = midterm_submission returning status into decision;
  assert decision is not distinct from 'returned', 'Assigned mentor could not return the latest submission of another stage';
  update public.project_stage_submissions set status = 'approved' where id = midterm_submission;
  assert not found, 'A final decision was overwritten';

  assert not exists (select 1 from public.project_stage_pending_review where project_id = project),
    'A reviewed or superseded submission is still in the pending queue';
end;
$test$;

rollback;
