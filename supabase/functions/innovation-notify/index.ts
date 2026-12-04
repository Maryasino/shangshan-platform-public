// ============================================================
// Edge Function · innovation-notify
// 大创事件 → 企业微信自建应用消息（corpid + agentid + secret，定向发到人）
//
// 设计决策：
//   · 触发方：前端在 innovation_submit / innovation_review_submission 成功后
//     调用本函数；通知是旁路，**调用方必须忽略本函数的错误**（通知失败不影响主流程）。
//   · 接收人只在服务端判定，绝不采信请求体；profiles.wecom_userid 由管理员
//     手工维护，为空的接收人跳过（不报错）；全部为空时返回 notified:0 优雅降级。
//   · 消息内容最小化：只含事件类型 + 项目名 + 阶段 + 链接，
//     不含 feedback / decision / 评估内容。
//   · 幂等：以 audit_logs(action='innovation.notified'、entity_id=submissionId、
//     detail->>'event'=event) 去重，重复调用直接返回 notified:0。
//     企业微信失败返回 502 且不写审计（允许重试），成功才写审计。
//   · 链接域名取 PLATFORM_BASE_URL（默认 https://shangshan.pages.dev），不硬编码。
//
// 错误码：400 参数 / 401 未登录 / 403 无权限 / 500 未配置或查询失败 / 502 企业微信失败
// ============================================================
import { serve } from "https://deno.land/std@0.224.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const supabase = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, // service role 仅存在于 Edge Function 环境
);

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const STAGES = ["opening", "midterm", "final"];
const EVENTS = ["submitted", "reviewed"];
const STAGE_LABELS: Record<string, string> = {
  opening: "开题",
  midterm: "中期",
  final: "结题",
};
const DEFAULT_BASE_URL = "https://shangshan.pages.dev";
const WECOM_API = "https://qyapi.weixin.qq.com/cgi-bin";

type ProjectRow = {
  id: string;
  name: string;
  owner_id: string;
  mentor_id: string | null;
};

type ReceiverRow = {
  id: string;
  wecom_userid: string | null;
};

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

// 管理员判定：profiles.role ∈ admin / super_admin（service role 查真实数据）
async function isAdmin(userId: string): Promise<boolean> {
  const { data } = await supabase
    .from("profiles")
    .select("role")
    .eq("id", userId)
    .maybeSingle();
  return data?.role === "admin" || data?.role === "super_admin";
}

// 项目成员判定：project_members 中存在该学生
// （负责人 / 导师已用 projects 行直接判定，这里不再重复查 projects）
async function isProjectMember(projectId: string, userId: string): Promise<boolean> {
  const { data } = await supabase
    .from("project_members")
    .select("project_id")
    .eq("project_id", projectId)
    .eq("student_id", userId)
    .maybeSingle();
  return !!data;
}

// 企业微信 ① gettoken
async function getAccessToken(corpid: string, secret: string): Promise<string> {
  const url = `${WECOM_API}/gettoken?corpid=${encodeURIComponent(corpid)}` +
    `&corpsecret=${encodeURIComponent(secret)}`;
  const resp = await fetch(url);
  if (!resp.ok) {
    throw new Error(`企业微信获取 token 失败（HTTP ${resp.status}）`);
  }
  const data = (await resp.json()) as {
    errcode?: number;
    errmsg?: string;
    access_token?: string;
  };
  if (data.errcode !== 0 || !data.access_token) {
    throw new Error(`企业微信获取 token 失败（errcode=${data.errcode ?? -1}）`);
  }
  return data.access_token;
}

// 企业微信 ② message/send（textcard）
async function sendTextCard(
  accessToken: string,
  payload: {
    touser: string;
    agentid: number;
    textcard: { title: string; description: string; url: string };
  },
): Promise<void> {
  const resp = await fetch(
    `${WECOM_API}/message/send?access_token=${encodeURIComponent(accessToken)}`,
    {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ ...payload, msgtype: "textcard" }),
    },
  );
  if (!resp.ok) {
    throw new Error(`企业微信消息发送失败（HTTP ${resp.status}）`);
  }
  const data = (await resp.json()) as { errcode?: number; errmsg?: string };
  if (data.errcode !== 0) {
    throw new Error(`企业微信消息发送失败（errcode=${data.errcode ?? -1}）`);
  }
}

serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  try {
    // ---------- 1) 认证（401） ----------
    const authHeader = req.headers.get("Authorization") || "";
    const {
      data: { user },
      error: authError,
    } = await supabase.auth.getUser(authHeader.replace("Bearer ", ""));
    if (authError || !user) {
      return json({ error: "未登录" }, 401);
    }

    // 参数校验（400）：四个字段全部必填，event / stageId 枚举，ID 必须合法 UUID
    const body = await req.json().catch(() => null);
    const event = typeof body?.event === "string" ? body.event : "";
    const projectId = typeof body?.projectId === "string" ? body.projectId : "";
    const stageId = typeof body?.stageId === "string" ? body.stageId : "";
    const submissionId = typeof body?.submissionId === "string" ? body.submissionId : "";
    if (
      !EVENTS.includes(event) ||
      !STAGES.includes(stageId) ||
      !UUID_RE.test(projectId) ||
      !UUID_RE.test(submissionId)
    ) {
      return json({ error: "event / projectId / stageId / submissionId 缺失或格式无效" }, 400);
    }

    // ---------- 2) 权限校验（403）——先于任何业务数据读取 ----------
    const { data: projectData, error: projectError } = await supabase
      .from("projects")
      .select("id, name, owner_id, mentor_id")
      .eq("id", projectId)
      .maybeSingle();
    if (projectError) {
      return json({ error: "读取项目信息失败" }, 500);
    }
    const project = projectData as ProjectRow | null;
    if (!project) {
      return json({ error: "无权发送该项目的通知" }, 403);
    }

    const allowed = (await isAdmin(user.id)) ||
      project.owner_id === user.id ||
      project.mentor_id === user.id ||
      (await isProjectMember(projectId, user.id));
    if (!allowed) {
      return json({ error: "无权发送该项目的通知" }, 403);
    }

    // ---------- 3) 幂等去重 ----------
    const { data: notified, error: dupError } = await supabase
      .from("audit_logs")
      .select("id")
      .eq("action", "innovation.notified")
      .eq("entity_id", submissionId)
      .eq("detail->>event", event)
      .maybeSingle();
    if (dupError) {
      return json({ error: "查询通知记录失败" }, 500);
    }
    if (notified) {
      return json({ ok: true, notified: 0 });
    }

    // ---------- 4) 接收人服务端判定（绝不来自请求体） ----------
    let receiverIds: string[] = [];
    if (event === "submitted") {
      // 学生提交/重交 → 项目导师
      if (project.mentor_id) receiverIds = [project.mentor_id];
    } else {
      // 导师通过/退回 → 项目全部成员（负责人 + 成员表）
      const { data: members, error: memberError } = await supabase
        .from("project_members")
        .select("student_id")
        .eq("project_id", projectId);
      if (memberError) {
        return json({ error: "读取项目成员失败" }, 500);
      }
      receiverIds = [
        ...new Set([
          project.owner_id,
          ...((members ?? []) as { student_id: string }[]).map((m) => m.student_id),
        ]),
      ];
    }
    if (receiverIds.length === 0) {
      return json({ ok: true, notified: 0 });
    }

    const { data: receiverData, error: profileError } = await supabase
      .from("profiles")
      .select("id, wecom_userid")
      .in("id", receiverIds);
    if (profileError) {
      return json({ error: "读取接收人信息失败" }, 500);
    }
    // wecom_userid 为空 → 跳过该接收人（不报错）；去重后一次发送
    const wecomUserIds = [
      ...new Set(
        ((receiverData ?? []) as ReceiverRow[])
          .map((p) => (p.wecom_userid ?? "").trim())
          .filter((v) => v !== ""),
      ),
    ];
    if (wecomUserIds.length === 0) {
      return json({ ok: true, notified: 0 });
    }

    // ---------- 5) 环境变量 + 企业微信调用 ----------
    const corpid = Deno.env.get("WECOM_CORPID") || "";
    const secret = Deno.env.get("WECOM_SECRET") || "";
    const agentIdRaw = Deno.env.get("WECOM_AGENTID") || "";
    const baseUrl = (Deno.env.get("PLATFORM_BASE_URL") || DEFAULT_BASE_URL).replace(/\/+$/, "");
    const agentId = Number(agentIdRaw);
    if (!corpid || !secret || !agentIdRaw || !Number.isInteger(agentId) || !baseUrl) {
      return json({ error: "通知服务未配置" }, 500);
    }

    // 消息模板（内容最小化，不含 feedback / decision 原文）
    const stageLabel = STAGE_LABELS[stageId];
    const textcard = event === "submitted"
      ? {
        title: "大创材料提交提醒",
        description: `项目「${project.name}」${stageLabel} 有新提交待审核，点击查看。`,
        url: `${baseUrl}/#/mentor/projects/${projectId}/${stageId}?submission=${submissionId}`,
      }
      : {
        title: "大创审核结果",
        description: `项目「${project.name}」${stageLabel} 有新的审核结果，点击查看。`,
        url: `${baseUrl}/#/student/project/${projectId}?stage=${stageId}&submission=${submissionId}`,
      };

    try {
      const accessToken = await getAccessToken(corpid, secret);
      await sendTextCard(accessToken, {
        touser: wecomUserIds.join("|"),
        agentid: agentId,
        textcard,
      });
    } catch (e) {
      // 502：不写审计，允许调用方重试
      return json({ error: String((e as Error)?.message ?? e) }, 502);
    }

    // ---------- 6) 成功才写审计（幂等依据；不记录消息文本、不记录 userid） ----------
    // 通知已发出，审计写入失败不回滚（调用方无需感知）
    await supabase.from("audit_logs").insert({
      actor_id: user.id,
      action: "innovation.notified",
      entity: "project_stage_submissions",
      entity_id: submissionId,
      detail: { event, receivers: wecomUserIds.length },
    });

    // ---------- 7) 返回 ----------
    return json({ ok: true, notified: wecomUserIds.length });
  } catch (e) {
    return json({ error: String((e as Error)?.message ?? e) }, 500);
  }
});
