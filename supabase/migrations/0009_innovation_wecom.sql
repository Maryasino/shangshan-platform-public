-- ============================================================
-- 0009_innovation_wecom.sql · 大创企业微信通知
-- 1. profiles 增加企业微信 userid（管理员手工维护，注册流程暂不收集）
-- 说明：无需新增 RLS 策略（列随表既有策略走；实际读取仅 service role 场景）
-- ============================================================

-- ---------- 企业微信 userid ----------
alter table public.profiles
  add column if not exists wecom_userid text unique;
