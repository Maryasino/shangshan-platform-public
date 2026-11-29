-- ============================================================
-- 0007_innovation_student.sql · 大创学生端数据层
-- 依据：提示词 B（学生端数据层 0007）
-- 依赖：0005_innovation.sql、0006_innovation_rpc.sql（已复审定稿）
-- 铁律（与 0006 一致）：
--   · 全部函数 security definer + set search_path = public
--   · 每个函数第一步 = 权限校验；身份只认 auth.uid()/auth_role()/is_content_manager()/innovation_is_*
--   · 权限错误 42501；参数/业务错误 22023；错误信息中文
--   · 签名统一 innovation_xxx(payload jsonb default '{}'::jsonb) returns jsonb；返回 key 用 camelCase
--   · 不修改 0005；0006 中仅 create or replace 替换 innovation_get_stage
-- ============================================================

-- ============================================================
-- 1. 新表：innovation_files（上传文件记录）
-- 写入只由 storage-signed 以 service role 完成（单写路径），
-- 故此处只设只读策略，不设 insert/update/delete 策略。
-- ============================================================
create table public.innovation_files (
  id           uuid primary key default gen_random_uuid(),
  project_id   uuid not null references public.projects(id) on delete cascade,
  stage        text not null check (stage in ('opening','midterm','final')),
  uploaded_by  uuid not null references public.profiles(id),
  storage_path text not null,
  file_name    text not null,
  mime_type    text,
  size_bytes   bigint,
  created_at   timestamptz not null default now()
);

create index innovation_files_project_stage_idx
  on public.innovation_files (project_id, stage);

alter table public.innovation_files enable row level security;

-- 只读口径：项目成员 / 项目导师（projects.mentor_id）/ 管理员
create policy "ifile_read" on public.innovation_files for select
  using (
    exists (
      select 1 from public.projects p
      where p.id = innovation_files.project_id
        and (
          p.owner_id = auth.uid()
          or exists (select 1 from public.project_members pm
                     where pm.project_id = p.id and pm.student_id = auth.uid())
          or p.mentor_id = auth.uid()
        )
    )
    or public.is_content_manager()
  );

-- ============================================================
-- 2. innovation_my_projects
-- 权限：已登录即可
-- 返回该用户作为 owner 或 project_members 的项目，形状与 innovation_list_projects 一致
-- ============================================================
create or replace function public.innovation_my_projects(payload jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  r record;
  result jsonb := '[]'::jsonb;
begin
  -- 权限校验
  if auth.uid() is null then
    raise exception '请先登录' using errcode = '42501';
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
     where p.owner_id = auth.uid()
        or exists (select 1 from public.project_members pm
                    where pm.project_id = p.id and pm.student_id = auth.uid())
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
-- 3. innovation_get_my_stage
-- payload：projectId、stageId
-- 权限：innovation_is_member(projectId) 或 is_content_manager()
-- 返回形状与 innovation_get_stage 完全一致；files 取自 innovation_files
-- ============================================================
create or replace function public.innovation_get_my_stage(payload jsonb default '{}'::jsonb)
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
  if not (public.innovation_is_member(v_project_id) or public.is_content_manager()) then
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
      select id, file_name, storage_path
        from public.innovation_files
       where id = any (s.file_ids)
    loop
      v_files := v_files || jsonb_build_object(
        'id',   f.id,
        'name', f.file_name,
        'path', f.storage_path
      );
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
-- 4. innovation_list_stage_files
-- payload：projectId、stageId
-- 权限：innovation_is_member(projectId) 或 is_content_manager()
-- ============================================================
create or replace function public.innovation_list_stage_files(payload jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_project_id uuid := public.innovation_parse_uuid(payload->>'projectId');
  v_stage      text := payload->>'stageId';
  result       jsonb := '[]'::jsonb;
  r record;
begin
  -- 权限校验
  if not (public.innovation_is_member(v_project_id) or public.is_content_manager()) then
    raise exception '无权查看该阶段文件' using errcode = '42501';
  end if;
  -- 参数校验
  if v_stage not in ('opening', 'midterm', 'final') then
    raise exception '阶段参数无效' using errcode = '22023';
  end if;

  for r in
    select f.id,
           f.file_name,
           f.storage_path,
           f.created_at,
           f.size_bytes,
           pr.real_name as uploader_name
      from public.innovation_files f
      left join public.profiles pr on pr.id = f.uploaded_by
     where f.project_id = v_project_id and f.stage = v_stage
     order by f.created_at asc
  loop
    result := result || jsonb_build_object(
      'id',         r.id,
      'name',       r.file_name,
      'path',       r.storage_path,
      'uploadedBy', r.uploader_name,
      'uploadedAt', to_jsonb(r.created_at),
      'size',       to_jsonb(r.size_bytes)
    );
  end loop;
  return result;
end;
$$;

-- ============================================================
-- 5. innovation_submit（正式提交）
-- payload：projectId、stageId、fileIds（字符串数组）
-- 权限：innovation_is_member(projectId)
-- 状态机：无提交 / returned → 放行；pending → 拒绝；approved → 拒绝
-- ============================================================
create or replace function public.innovation_submit(payload jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_project_id  uuid := public.innovation_parse_uuid(payload->>'projectId');
  v_stage       text := payload->>'stageId';
  v_file_ids    uuid[];
  v_file_count  int;
  v_last_status text;
  v_new_id      uuid;
begin
  -- 权限校验
  if not public.innovation_is_member(v_project_id) then
    raise exception '无权提交该阶段' using errcode = '42501';
  end if;

  -- 1) 阶段枚举
  if v_stage not in ('opening', 'midterm', 'final') then
    raise exception '阶段参数无效' using errcode = '22023';
  end if;

  -- 2) fileIds 必须为非空数组，且每个是合法 UUID
  if payload->'fileIds' is null or jsonb_typeof(payload->'fileIds') <> 'array' then
    raise exception 'fileIds 必须为非空字符串数组' using errcode = '22023';
  end if;
  v_file_ids := array(
    select distinct public.innovation_parse_uuid(t.v)
      from jsonb_array_elements_text(payload->'fileIds') as t(v)
  );
  if v_file_ids is null or cardinality(v_file_ids) = 0 then
    raise exception 'fileIds 必须为非空字符串数组' using errcode = '22023';
  end if;

  -- 3) 每个文件必须存在于 innovation_files 且属于该项目该阶段
  select count(*) into v_file_count
    from public.innovation_files
   where id = any (v_file_ids)
     and project_id = v_project_id
     and stage = v_stage;
  if v_file_count <> cardinality(v_file_ids) then
    raise exception '文件不属于该项目阶段' using errcode = '22023';
  end if;

  -- 4) 锁定项目行：同一项目的提交串行执行，防止并发产生多条 pending
  perform 1 from public.projects where id = v_project_id for update;

  -- 5) 状态机：最新一条提交必须不存在或为 returned
  select status into v_last_status
    from public.innovation_submissions
   where project_id = v_project_id and stage = v_stage
   order by submitted_at desc, created_at desc
   limit 1;
  if found then
    if v_last_status = 'pending' then
      raise exception '已有待审核提交' using errcode = '22023';
    end if;
    if v_last_status = 'approved' then
      raise exception '该阶段已通过' using errcode = '22023';
    end if;
  end if;

  -- 正式提交：函数以 definer 身份插入（绕过 isub_insert_member 策略），
  -- 故 submitted_by 必须在此显式绑定 auth.uid()
  insert into public.innovation_submissions
         (project_id, stage, submitted_by, status, file_ids)
  values (v_project_id, v_stage, auth.uid(), 'pending', v_file_ids)
  returning id into v_new_id;

  -- TODO: 企业微信通知（提交事件）—— 后续接入，v1 不实现
  return jsonb_build_object('ok', true, 'id', v_new_id);
end;
$$;

-- ============================================================
-- 6. 替换 innovation_get_stage（仅改 files 来源：files → innovation_files）
-- payload：projectId、stageId
-- 权限：innovation_is_mentor(projectId) 或 is_content_manager()
-- 其余逻辑、权限、返回形状与 0006 版一致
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
      select id, file_name, storage_path
        from public.innovation_files
       where id = any (s.file_ids)
    loop
      v_files := v_files || jsonb_build_object(
        'id',   f.id,
        'name', f.file_name,
        'path', f.storage_path
      );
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
-- 自查清单
-- ============================================================
-- [x] innovation_files 无任何写策略（仅 ifile_read 读策略），读覆盖成员/导师/管理员三口径
-- [x] 4 个新 RPC + 替换的 get_stage 全部 security definer + set search_path = public
-- [x] 每个函数第一段为权限校验，未信任 payload 身份
-- [x] innovation_submit 状态机：无提交放行 / returned 放行 / pending 拒绝 / approved 拒绝
-- [x] innovation_submit 在状态机校验前对 projects 行加 for update 锁，同一项目提交串行，
--     防止并发请求同时读到"无 pending"而各插一条 pending
-- [x] innovation_submit 校验 fileIds 属于该项目该阶段（count 比对 + 去重后 cardinality）
-- [x] innovation_get_stage 替换后除 files 来源外行为不变
-- [x] 未改 0005；未改 0006 文件（仅在本文件 create or replace 覆盖 get_stage）
-- [x] 所有 raise 带 42501/22023，中文信息
-- [x] 返回 key camelCase：id/name/mentor/current/statuses/projectName/requirements/
--                  submissions/submittedBy/submittedAt/files/assessment/status/feedback/
--                  reviewedAt/uploadedBy/uploadedAt/size/ok
-- [~] 说明：innovation_list_stage_files 额外做了 stage 枚举校验（22023），
--      避免非法 stage 返回空数组而非明确参数错误；其余逻辑严格按提示词。
