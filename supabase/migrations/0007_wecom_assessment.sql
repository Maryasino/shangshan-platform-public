-- ============================================================
-- 0007_wecom_assessment.sql · C 组在 B 组表上的增量列
-- 1. profiles 增加企业微信 userid（管理员手工维护，注册流程暂不收集）
-- 2. project_stage_submissions 增加 assessment（AI 评估文本，
--    innovation-assess 覆盖式写入；D 组审核流程暂不消费）
-- 说明：本文件在 B 组的 0005/0006 之后执行（编号顺延，避免与 B 组冲突）
-- ============================================================

-- ---------- 企业微信 userid ----------
alter table public.profiles
  add column if not exists wecom_userid text unique;

-- ---------- AI 评估文本 ----------
alter table public.project_stage_submissions
  add column if not exists assessment text;
