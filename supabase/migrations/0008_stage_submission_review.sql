-- A reviewer uses their own session to change only the decision on a pending submission.
grant update (status) on public.project_stage_submissions to authenticated;

create policy stage_submissions_review on public.project_stage_submissions
  for update to authenticated
  using (status = 'pending' and public.is_innovation_project_mentor(project_id))
  with check (status in ('approved', 'returned') and public.is_innovation_project_mentor(project_id));

create function public.check_stage_review_version() returns trigger
language plpgsql set search_path = '' as $$
begin
  -- Serialize the latest-version check with submit_stage_materials for this stage.
  perform pg_advisory_xact_lock(hashtextextended(old.project_id::text || '/' || old.stage_id, 0));
  if exists (
    select 1 from public.project_stage_submissions s
    where s.project_id = old.project_id and s.stage_id = old.stage_id and s.version > old.version
  ) then
    raise exception '该阶段已有更新版本，请刷新待审列表' using errcode = '23514';
  end if;
  return new;
end;
$$;

create trigger check_stage_review_version before update of status on public.project_stage_submissions
  for each row when (old.status = 'pending' and new.status in ('approved', 'returned'))
  execute function public.check_stage_review_version();
