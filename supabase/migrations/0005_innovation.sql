-- ============================================================
-- 0005_innovation.sql · 大创（创新创业训练）数据层
-- 依据：innovation-migration-design.md（定稿）
-- 约定：
--   · 旧表 submissions / reviews 一律不碰，新表统一 innovation_ 前缀
--   · 阶段 stage 为枚举列（opening/midterm/final），不建独立阶段表
--   · statuses / current 为派生值，在 RPC 中计算，本表不建列
--   · 本项目所有表均启用 RLS（见 0002_rls.sql），故新表同步补策略；
--     若你希望 RLS 另起文件，可把下方「RLS」段整体移走。
-- ============================================================

-- ---------- 表1：阶段要求（导师布置，一个项目一个阶段一条） ----------
create table public.innovation_stage_requirements (
  id          uuid primary key default gen_random_uuid(),
  project_id  uuid not null references public.projects(id) on delete cascade,
  stage       text not null check (stage in ('opening','midterm','final')),
  materials   text[] not null default '{}',
  deadline    date,
  criteria    text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  unique (project_id, stage)
);

-- 复用 0001 已定义的通用触发器：updated_at 自动刷新
create trigger trg_innovation_stage_requirements_updated
  before update on public.innovation_stage_requirements
  for each row execute function public.set_updated_at();

-- ---------- 表2：大创提交（每次正式提交 = 一条新记录） ----------
create table public.innovation_submissions (
  id           uuid primary key default gen_random_uuid(),
  project_id   uuid not null references public.projects(id) on delete cascade,
  stage        text not null check (stage in ('opening','midterm','final')),
  submitted_by uuid not null references public.profiles(id),   -- 默认 on delete restrict，与旧表 submissions.student_id 一致
  submitted_at timestamptz not null default now(),
  status       text not null default 'pending'
               check (status in ('pending','returned','approved')),  -- 不含 preparing（派生值）
  file_ids     uuid[] not null default '{}',
  created_at   timestamptz not null default now()
);

-- 查询高频组合：某项目某阶段的提交，按时间倒序
create index innovation_submissions_project_stage_idx
  on public.innovation_submissions (project_id, stage, submitted_at desc);

-- 外键列补索引（PostgreSQL 不会为外键自动建索引；级联删除与按人查询会用到）
create index innovation_submissions_submitted_by_idx
  on public.innovation_submissions (submitted_by);

-- ---------- 表3：大创审核（一次提交最多一条审核） ----------
create table public.innovation_reviews (
  id            uuid primary key default gen_random_uuid(),
  submission_id uuid not null unique references public.innovation_submissions(id) on delete cascade,
  mentor_id     uuid not null references public.profiles(id),   -- 默认 on delete restrict
  decision      text not null check (decision in ('approved','returned')),
  feedback      text,
  created_at    timestamptz not null default now()
);

create index innovation_reviews_mentor_id_idx
  on public.innovation_reviews (mentor_id);

-- ============================================================
-- RLS（口径：成员 = owner 或 project_members；导师 = projects.mentor_id；管理员 = is_content_manager()）
-- ============================================================
alter table public.innovation_stage_requirements enable row level security;
alter table public.innovation_submissions        enable row level security;
alter table public.innovation_reviews            enable row level security;

-- ---- 阶段要求：成员/导师/管理员可读；仅项目导师或管理员可写 ----
create policy "isr_read" on public.innovation_stage_requirements for select
  using (
    exists (
      select 1 from public.projects p
      where p.id = innovation_stage_requirements.project_id
        and (
          p.owner_id = auth.uid()
          or exists (select 1 from public.project_members pm
                     where pm.project_id = p.id and pm.student_id = auth.uid())
          or p.mentor_id = auth.uid()
        )
    )
    or public.is_content_manager()
  );

create policy "isr_write_mentor" on public.innovation_stage_requirements for all
  using (
    exists (
      select 1 from public.projects p
      where p.id = innovation_stage_requirements.project_id
        and p.mentor_id = auth.uid()
    )
    or public.is_content_manager()
  )
  with check (
    exists (
      select 1 from public.projects p
      where p.id = innovation_stage_requirements.project_id
        and p.mentor_id = auth.uid()
    )
    or public.is_content_manager()
  );

-- ---- 提交：成员/导师/管理员可读；成员可新增（提交人必须是本人），记录不可改 ----
create policy "isub_read" on public.innovation_submissions for select
  using (
    exists (
      select 1 from public.projects p
      where p.id = innovation_submissions.project_id
        and (
          p.owner_id = auth.uid()
          or exists (select 1 from public.project_members pm
                     where pm.project_id = p.id and pm.student_id = auth.uid())
          or p.mentor_id = auth.uid()
        )
    )
    or public.is_content_manager()
  );

create policy "isub_insert_member" on public.innovation_submissions for insert
  with check (
    submitted_by = auth.uid()
    and exists (
      select 1 from public.projects p
      where p.id = innovation_submissions.project_id
        and (
          p.owner_id = auth.uid()
          or exists (select 1 from public.project_members pm
                     where pm.project_id = p.id and pm.student_id = auth.uid())
        )
    )
  );

-- ---- 审核：导师本人/成员/管理员可读；仅项目导师（或管理员）可新增 ----
create policy "irv_read" on public.innovation_reviews for select
  using (
    mentor_id = auth.uid()
    or exists (
      select 1
      from public.innovation_submissions s
      join public.projects p on p.id = s.project_id
      where s.id = innovation_reviews.submission_id
        and (
          p.owner_id = auth.uid()
          or exists (select 1 from public.project_members pm
                     where pm.project_id = p.id and pm.student_id = auth.uid())
          or p.mentor_id = auth.uid()
        )
    )
    or public.is_content_manager()
  );

create policy "irv_insert_mentor" on public.innovation_reviews for insert
  with check (
    mentor_id = auth.uid()
    and (
      exists (
        select 1
        from public.innovation_submissions s
        join public.projects p on p.id = s.project_id
        where s.id = innovation_reviews.submission_id
          and p.mentor_id = auth.uid()
      )
      or public.is_content_manager()
    )
  );

-- ============================================================
-- 人工核对清单（对照 innovation-migration-design.md）
-- ============================================================
-- [x] 没有 alter / drop 旧表 submissions、reviews
-- [x] unique(project_id, stage) 在表1存在
-- [x] submission_id unique 在表3存在（unique 约束 → 自动建唯一索引）
-- [x] stage 枚举拼写 opening/midterm/final
-- [x] status 枚举拼写 pending/returned/approved（不含 preparing）
-- [x] decision 枚举拼写 approved/returned
-- [x] 外键 on delete 行为明确：
--       stage_requirements.project_id → cascade
--       submissions.project_id        → cascade
--       submissions.submitted_by      → restrict（默认，与旧表一致）
--       reviews.submission_id         → cascade
--       reviews.mentor_id             → restrict（默认）
-- [+] 额外补充（设计稿未列，但项目惯例要求）：
--       · 三表均 enable row level security + 策略
--       · stage_requirements.updated_at 触发器（复用 set_updated_at()）
--       · 外键列 submitted_by / mentor_id 索引
