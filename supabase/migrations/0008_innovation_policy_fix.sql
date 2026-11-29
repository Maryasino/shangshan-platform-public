-- ============================================================
-- 0008_innovation_policy_fix.sql · 修复 RLS 策略无限递归（42P17）
-- 原因：0005 的策略以内联子查询直查 projects / project_members，
--   而这两张旧表的策略互相引用（0002 的 projects_read_member ↔
--   members_read_project），直查会触发 PostgreSQL 的无限递归检测
--   （ERROR: infinite recursion detected in policy）。
--   本地 PGlite 验证真实复现了该错误（与真实 Supabase 行为一致）。
-- 修复：全部改用 security definer 辅助函数 innovation_is_member /
--   innovation_is_mentor（0006 已建）。函数以属主身份执行，绕过旧表
--   RLS，打破引用循环。业务口径不变：
--     成员 = projects.owner_id 或 project_members
--     导师 = projects.mentor_id = auth.uid()
--     管理员 = is_content_manager()
-- ============================================================

drop policy if exists "isr_read" on public.innovation_stage_requirements;
drop policy if exists "isr_write_mentor" on public.innovation_stage_requirements;
drop policy if exists "isub_read" on public.innovation_submissions;
drop policy if exists "isub_insert_member" on public.innovation_submissions;
drop policy if exists "irv_read" on public.innovation_reviews;
drop policy if exists "irv_insert_mentor" on public.innovation_reviews;
drop policy if exists "ifile_read" on public.innovation_files;

-- ---- 阶段要求：成员/导师/管理员可读；仅项目导师或管理员可写 ----
create policy "isr_read" on public.innovation_stage_requirements for select
  using (
    public.innovation_is_member(project_id)
    or public.innovation_is_mentor(project_id)
    or public.is_content_manager()
  );

create policy "isr_write_mentor" on public.innovation_stage_requirements for all
  using (
    public.innovation_is_mentor(project_id)
    or public.is_content_manager()
  )
  with check (
    public.innovation_is_mentor(project_id)
    or public.is_content_manager()
  );

-- ---- 提交：成员/导师/管理员可读；成员可新增（提交人必须是本人），记录不可改 ----
create policy "isub_read" on public.innovation_submissions for select
  using (
    public.innovation_is_member(project_id)
    or public.innovation_is_mentor(project_id)
    or public.is_content_manager()
  );

create policy "isub_insert_member" on public.innovation_submissions for insert
  with check (
    submitted_by = auth.uid()
    and public.innovation_is_member(project_id)
  );

-- ---- 审核：导师本人/成员/管理员可读；仅项目导师（或管理员）可新增 ----
create policy "irv_read" on public.innovation_reviews for select
  using (
    mentor_id = auth.uid()
    or exists (
      select 1 from public.innovation_submissions s
      where s.id = innovation_reviews.submission_id
        and public.innovation_is_member(s.project_id)
    )
    or exists (
      select 1 from public.innovation_submissions s
      where s.id = innovation_reviews.submission_id
        and public.innovation_is_mentor(s.project_id)
    )
    or public.is_content_manager()
  );

create policy "irv_insert_mentor" on public.innovation_reviews for insert
  with check (
    mentor_id = auth.uid()
    and (
      exists (
        select 1 from public.innovation_submissions s
        where s.id = innovation_reviews.submission_id
          and public.innovation_is_mentor(s.project_id)
      )
      or public.is_content_manager()
    )
  );

-- ---- 上传文件：成员/导师/管理员可读；写仅 service role（storage-signed） ----
create policy "ifile_read" on public.innovation_files for select
  using (
    public.innovation_is_member(project_id)
    or public.innovation_is_mentor(project_id)
    or public.is_content_manager()
  );
