-- ============================================================
-- 0006_innovation_rpc.sql · 大创 RPC 函数
-- 依据：innovation-b-api.md（6 接口）、第一版需求说明、0005_innovation.sql
-- 铁律（逐条遵守）：
--   · 全部函数 security definer + set search_path = public
--     （innovation_submissions 无 update 策略，状态流转只能由函数以属主身份完成；
--      search_path 固定防劫持）
--   · 每个函数第一步 = 权限校验，第二步才是业务；身份只认 auth.uid() / auth_role()
--   · 不信任 payload 里的任何身份字段（mentorId/ownerId 仅当业务参数）
--   · 权限错误 errcode='42501'（前端 403）；参数/业务错误 errcode='22023'（前端 400）；中文提示
--   · 签名统一 innovation_xxx(payload jsonb default '{}'::jsonb) returns jsonb
--   · 返回 JSON key 用 camelCase，表列 snake_case 在函数内转换
-- ============================================================

-- ---------- 占位列：Grok 评估文本（第一版 Grok 接入前恒为 null；API 契约要求该字段） ----------
alter table public.innovation_submissions
  add column if not exists assessment text;

-- ============================================================
-- 公共辅助函数
-- ============================================================

-- 辅助函数0：解析 UUID，非法输入统一报 22023 中文（避免 PG 默认英文 22P02 泄漏）
create or replace function public.innovation_parse_uuid(t text)
returns uuid language plpgsql stable security definer set search_path = public as $$
begin
  if t is null or t = '' then
    return null;
  end if;
  return t::uuid;
exception when others then
  raise exception '参数 % 不是有效的 UUID', t using errcode = '22023';
end;
$$;

-- 辅助函数1：当前用户是该项目的成员（负责人或组员）
create or replace function public.innovation_is_member(pid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.projects p
    where p.id = pid
      and (p.owner_id = auth.uid()
           or exists (select 1 from public.project_members pm
                      where pm.project_id = p.id and pm.student_id = auth.uid()))
  );
$$;

-- 辅助函数2：当前用户是该项目的指导导师（projects.mentor_id，建档时写入）
create or replace function public.innovation_is_mentor(pid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.projects p
    where p.id = pid and p.mentor_id = auth.uid()
  );
$$;

-- 派生算法（statuses / current 的唯一标准）：
--   某项目某阶段的状态 = 该 project+stage 按 submitted_at asc, created_at asc 的最后一条 submission.status；
--   无提交 → 'preparing'。
create or replace function public.innovation_stage_status(pid uuid, st text)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(
    (select s.status
     from public.innovation_submissions s
     where s.project_id = pid and s.stage = st
     order by s.submitted_at desc, s.created_at desc
     limit 1),
    'preparing'
  );
$$;

-- current：按 opening → midterm → final，第一个状态 ≠ 'approved' 的阶段；全 approved → 'final'
create or replace function public.innovation_current_stage(pid uuid)
returns text language sql stable security definer set search_path = public as $$
  select case
    when public.innovation_stage_status(pid, 'opening') <> 'approved' then 'opening'
    when public.innovation_stage_status(pid, 'midterm') <> 'approved' then 'midterm'
    else 'final'
  end;
$$;

-- ============================================================
-- 3.1 innovation_list_projects
-- 权限：role ∈ mentor / admin / super_admin
-- ============================================================
create or replace function public.innovation_list_projects(payload jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  r record;
  result jsonb := '[]'::jsonb;
begin
  -- 权限校验
  if not (public.auth_role() in ('mentor', 'admin', 'super_admin')) then
    raise exception '无权访问项目列表' using errcode = '42501';
  end if;

  for r in
    select p.id,
           p.name,
           pr.real_name as mentor_name,
           public.innovation_current_stage(p.id) as current_stage,
           jsonb_build_object(
             'opening', public.innovation_stage_status(p.id, 'opening'),
             'midterm', public.innovation_stage_status(p.id, 'midterm'),
             'final',   public.innovation_stage_status(p.id, 'final')
           ) as statuses
    from public.projects p
    left join public.profiles pr on pr.id = p.mentor_id
    where (public.auth_role() = 'mentor' and p.mentor_id = auth.uid())
       or public.is_content_manager()
    order by p.created_at desc
  loop
    result := result || jsonb_build_object(
      'id',       r.id,
      'name',     r.name,
      'mentor',   r.mentor_name,
      'current',  r.current_stage,
      'statuses', r.statuses
    );
  end loop;
  return result;
end;
$$;

-- ============================================================
-- 3.2 innovation_get_stage
-- payload：projectId、stageId
-- 权限：innovation_is_mentor(projectId) 或 is_content_manager()
-- ============================================================
create or replace function public.innovation_get_stage(payload jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_project_id   uuid := public.innovation_parse_uuid(payload->>'projectId');
  v_stage        text := payload->>'stageId';
  v_project_name text;
  v_req          jsonb := null;
  v_subs         jsonb := '[]'::jsonb;
  s record;
  f record;
  v_files        jsonb;
begin
  -- 权限校验
  if not (public.innovation_is_mentor(v_project_id) or public.is_content_manager()) then
    raise exception '无权查看该阶段' using errcode = '42501';
  end if;
  -- 参数校验
  if v_stage not in ('opening', 'midterm', 'final') then
    raise exception '阶段参数无效' using errcode = '22023';
  end if;
  select name into v_project_name from public.projects where id = v_project_id;
  if not found then
    raise exception '项目不存在' using errcode = '22023';
  end if;

  -- 阶段要求（无则 null）
  select jsonb_build_object(
           'materials', to_jsonb(materials),
           'deadline',  to_jsonb(deadline),
           'criteria',  criteria
         )
    into v_req
    from public.innovation_stage_requirements
   where project_id = v_project_id and stage = v_stage;

  -- 提交列表（从早到晚）
  for s in
    select sb.id,
           sb.submitted_at,
           sb.status,
           sb.file_ids,
           sb.assessment,
           sp.real_name as submitter_name,
           rv.feedback  as review_feedback,
           rv.created_at as review_created_at
      from public.innovation_submissions sb
      left join public.profiles sp on sp.id = sb.submitted_by
      left join public.innovation_reviews rv on rv.submission_id = sb.id
     where sb.project_id = v_project_id and sb.stage = v_stage
     order by sb.submitted_at asc, sb.created_at asc
  loop
    v_files := '[]'::jsonb;
    for f in
      select id, storage_path
        from public.files
       where id = any (s.file_ids)
    loop
      v_files := v_files || jsonb_build_object('id', f.id, 'path', f.storage_path);
    end loop;

    v_subs := v_subs || jsonb_build_object(
      'id',           s.id,
      'submittedBy',  s.submitter_name,
      'submittedAt',  to_jsonb(s.submitted_at),
      'files',        v_files,
      'assessment',   to_jsonb(s.assessment),
      'status',       s.status,
      'feedback',     s.review_feedback,
      'reviewedAt',   to_jsonb(s.review_created_at)
    );
  end loop;

  return jsonb_build_object(
    'projectName',  v_project_name,
    'requirements', v_req,
    'submissions',  v_subs
  );
end;
$$;

-- ============================================================
-- 3.3 innovation_review_submission
-- payload：projectId、stageId、submissionId、decision、feedback
-- 权限：innovation_is_mentor(projectId) 或 is_content_manager()
-- 原子完成：锁定 → 校验 pending → 校验最新 → 写审核 → 改状态
-- ============================================================
create or replace function public.innovation_review_submission(payload jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_project_id    uuid := public.innovation_parse_uuid(payload->>'projectId');
  v_stage         text := payload->>'stageId';
  v_submission_id uuid := public.innovation_parse_uuid(payload->>'submissionId');
  v_decision      text := payload->>'decision';
  v_feedback      text := payload->>'feedback';
  v_status        text;
  v_latest_id     uuid;
begin
  -- 权限校验
  if not (public.innovation_is_mentor(v_project_id) or public.is_content_manager()) then
    raise exception '无权审核该提交' using errcode = '42501';
  end if;
  -- 参数校验
  if v_decision not in ('approved', 'returned') then
    raise exception 'decision 参数无效' using errcode = '22023';
  end if;

  -- 1) 锁定提交行；不存在或不属于该 project+stage → 报错
  select status into v_status
    from public.innovation_submissions
   where id = v_submission_id
     and project_id = v_project_id
     and stage = v_stage
   for update;
  if not found then
    raise exception '提交不存在或不属于该项目阶段' using errcode = '22023';
  end if;

  -- 2) 幂等：必须是 pending，重复调用报错、不重复处理
  if v_status <> 'pending' then
    raise exception '该提交已审核' using errcode = '22023';
  end if;

  -- 3) 只能审核该 project+stage 的最新一条提交
  select id into v_latest_id
    from public.innovation_submissions
   where project_id = v_project_id and stage = v_stage
   order by submitted_at desc, created_at desc
   limit 1;
  if v_latest_id <> v_submission_id then
    raise exception '只能审核最新提交' using errcode = '22023';
  end if;

  -- 写审核（submission_id unique 约束兜底）
  insert into public.innovation_reviews (submission_id, mentor_id, decision, feedback)
  values (v_submission_id, auth.uid(), v_decision, v_feedback);

  -- 流转提交状态
  update public.innovation_submissions
     set status = v_decision
   where id = v_submission_id;

  -- TODO: 企业微信通知（通过/退回事件）—— 后续接入，v1 不实现
  return jsonb_build_object('ok', true);
end;
$$;

-- ============================================================
-- 3.4 innovation_set_requirements
-- payload：projectId、stageId、materials、deadline、criteria
-- 权限：innovation_is_mentor(projectId) 或 is_content_manager()
-- 覆盖式布置：on conflict (project_id, stage) do update
-- ============================================================
create or replace function public.innovation_set_requirements(payload jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_project_id uuid := public.innovation_parse_uuid(payload->>'projectId');
  v_stage      text := payload->>'stageId';
  v_materials  text[];
  v_deadline   date;
  v_criteria   text := payload->>'criteria';
begin
  -- 权限校验
  if not (public.innovation_is_mentor(v_project_id) or public.is_content_manager()) then
    raise exception '无权设置阶段要求' using errcode = '42501';
  end if;
  -- 参数校验
  if v_stage not in ('opening', 'midterm', 'final') then
    raise exception '阶段参数无效' using errcode = '22023';
  end if;
  if payload->'materials' is not null and jsonb_typeof(payload->'materials') <> 'array' then
    raise exception 'materials 必须为字符串数组' using errcode = '22023';
  end if;
  v_materials := array(
    select jsonb_array_elements_text(coalesce(payload->'materials', '[]'::jsonb))
  );

  if payload->>'deadline' is not null and payload->>'deadline' <> '' then
    begin
      v_deadline := (payload->>'deadline')::date;
    exception when others then
      raise exception 'deadline 格式无效，应为 YYYY-MM-DD' using errcode = '22023';
    end;
  end if;

  insert into public.innovation_stage_requirements
         (project_id, stage, materials, deadline, criteria)
  values (v_project_id, v_stage, v_materials, v_deadline, v_criteria)
  on conflict (project_id, stage) do update
    set materials  = excluded.materials,
        deadline   = excluded.deadline,
        criteria   = excluded.criteria,
        updated_at = now();

  return jsonb_build_object('ok', true);
end;
$$;

-- ============================================================
-- 3.5 innovation_list_accounts
-- payload：空对象
-- 权限：is_content_manager()
-- v1：只返回 student / mentor 账号（是否含 admin 待联调确认）
-- ============================================================
create or replace function public.innovation_list_accounts(payload jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  result jsonb := '[]'::jsonb;
  r record;
begin
  -- 权限校验
  if not public.is_content_manager() then
    raise exception '无权查看账号列表' using errcode = '42501';
  end if;

  for r in
    select id, real_name, role
      from public.profiles
     where role in ('student', 'mentor')
     order by real_name
  loop
    result := result || jsonb_build_object(
      'id',   r.id,
      'name', r.real_name,
      'role', r.role
    );
  end loop;
  return result;
end;
$$;

-- ============================================================
-- 3.6 innovation_create_project
-- payload：name、mentorId、ownerId、memberIds（字符串数组）
-- 权限：is_content_manager()
-- 服务端逐条核对账号角色；一个事务内建项目 + 成员
-- ============================================================
create or replace function public.innovation_create_project(payload jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_name        text := payload->>'name';
  v_mentor_id   uuid := public.innovation_parse_uuid(payload->>'mentorId');
  v_owner_id    uuid := public.innovation_parse_uuid(payload->>'ownerId');
  v_member_ids  uuid[];
  v_role        user_role;
  v_project_id  uuid;
  mid           uuid;
  seen          uuid[] := '{}';
begin
  -- 权限校验
  if not public.is_content_manager() then
    raise exception '无权创建项目' using errcode = '42501';
  end if;
  if v_name is null or v_name = '' then
    raise exception '项目名称不能为空' using errcode = '22023';
  end if;

  -- 校验导师角色
  select role into v_role from public.profiles where id = v_mentor_id;
  if not found or v_role <> 'mentor' then
    raise exception '导师账号无效' using errcode = '22023';
  end if;
  -- 校验负责人角色
  select role into v_role from public.profiles where id = v_owner_id;
  if not found or v_role <> 'student' then
    raise exception '负责人账号无效' using errcode = '22023';
  end if;

  -- 解析 memberIds
  if payload->'memberIds' is not null and jsonb_typeof(payload->'memberIds') <> 'array' then
    raise exception 'memberIds 必须为字符串数组' using errcode = '22023';
  end if;
  v_member_ids := array(
    select public.innovation_parse_uuid(jsonb_array_elements_text(coalesce(payload->'memberIds', '[]'::jsonb)))
  );

  -- 校验每个成员角色
  foreach mid in array v_member_ids loop
    select role into v_role from public.profiles where id = mid;
    if not found or v_role <> 'student' then
      raise exception '成员账号无效：%', mid using errcode = '22023';
    end if;
  end loop;

  -- 建项目
  insert into public.projects (name, owner_id, mentor_id, status)
  values (v_name, v_owner_id, v_mentor_id, 'active')
  returning id into v_project_id;

  -- 负责人入成员表
  insert into public.project_members (project_id, student_id, role)
  values (v_project_id, v_owner_id, '负责人');

  -- 其余成员：去重、去掉 ownerId，on conflict 兜底
  foreach mid in array v_member_ids loop
    if mid = v_owner_id then
      continue;
    end if;
    if mid = any (seen) then
      continue;
    end if;
    seen := seen || mid;
    insert into public.project_members (project_id, student_id, role)
    values (v_project_id, mid, '成员')
    on conflict (project_id, student_id) do nothing;
  end loop;

  return jsonb_build_object('id', v_project_id);
end;
$$;

-- ============================================================
-- 自查清单（AI 自查，人复核）
-- ============================================================
-- [x] 6 个函数全部 security definer 且 set search_path = public（含 5 个辅助函数）
-- [x] 每个函数第一段是权限校验，无一处信任 payload 身份（mentorId/ownerId 仅业务参数）
-- [x] review_submission 含 for update + status='pending' + 最新提交校验，三步齐全
-- [x] create_project 逐条校验了 mentor/owner/member 三角色
-- [x] assessment 列已 add（占位，恒 null）；企业微信 / Grok / 文件临时 URL 均只留 TODO 未实现
-- [x] 未修改 0005 文件（assessment 列的 add column 属于 0006 自身迁移动作）
-- [x] payload 字段名 camelCase：projectId/stageId/submissionId/decision/feedback/
--                  materials/deadline/criteria/name/mentorId/ownerId/memberIds
-- [x] 返回 JSON key camelCase：id/name/mentor/current/statuses/projectName/requirements/
--                  submissions/submittedBy/submittedAt/files/assessment/status/feedback/
--                  reviewedAt/materials/deadline/criteria/ok/role
-- [x] 所有 raise 带 errcode：权限 42501、参数/业务 22023，错误信息中文
-- [~] 与设计稿的极小偏差（已确认安全）：
--       · add column 加了 if not exists（幂等，与 0004 风格一致，不影响语义）
--       · 新增 innovation_parse_uuid 辅助函数（集中处理非法 UUID → 22023 中文，
--         否则 PG 会抛默认英文 22P02）；未改变任何业务逻辑
