// ============================================================
// Edge Function · storage-signed
// 文件上传：签发预签名 PUT URL，前端直传 COS / Supabase Storage
// 上传完成后由本函数（service role）写入 files 表与审计日志
// 前端只持有匿名 key，无法直接获得服务端权限
//
// 大创扩展：
//   · 上传模式带上 projectId + stage → 校验项目成员/管理员后，
//     目录固定 innovation/{projectId}/{stage}，元数据写入 innovation_files
//   · 下载模式（action = "download" + fileId）→ 按项目关系或旧表归属
//     校验后签发 60 秒有效的下载链接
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

// 合法 UUID（下载/建档参数校验用）
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const STAGES = ["opening", "midterm", "final"];

// 管理员判定：profiles.role ∈ admin / super_admin（service role 查真实数据）
async function isAdmin(userId: string): Promise<boolean> {
  const { data } = await supabase
    .from("profiles")
    .select("role")
    .eq("id", userId)
    .maybeSingle();
  return data?.role === "admin" || data?.role === "super_admin";
}

// 项目成员判定：projects.owner_id = 用户 或 project_members.student_id = 用户
async function isProjectMember(projectId: string, userId: string): Promise<boolean> {
  const { data: project } = await supabase
    .from("projects")
    .select("owner_id")
    .eq("id", projectId)
    .maybeSingle();
  if (!project) return false;
  if (project.owner_id === userId) return true;

  const { data: member } = await supabase
    .from("project_members")
    .select("project_id")
    .eq("project_id", projectId)
    .eq("student_id", userId)
    .maybeSingle();
  return !!member;
}

// 项目导师判定：projects.mentor_id = 用户
async function isProjectMentor(projectId: string, userId: string): Promise<boolean> {
  const { data } = await supabase
    .from("projects")
    .select("id")
    .eq("id", projectId)
    .eq("mentor_id", userId)
    .maybeSingle();
  return !!data;
}

serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  try {
    const authHeader = req.headers.get("Authorization") || "";
    // 校验调用者身份（学生/导师/管理员）
    const {
      data: { user },
      error: authError,
    } = await supabase.auth.getUser(authHeader.replace("Bearer ", ""));
    if (authError || !user) {
      return new Response(JSON.stringify({ error: "未登录" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const body = await req.json();

    // ========================================================
    // 下载模式：action = "download" + fileId
    // ========================================================
    if (body?.action === "download") {
      const fileId = body?.fileId;

      // 1) fileId 校验
      if (!fileId || !UUID_RE.test(String(fileId))) {
        return new Response(JSON.stringify({ error: "fileId 缺失或格式无效" }), {
          status: 400,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      const admin = await isAdmin(user.id);

      // 2) 先查大创文件表
      const { data: innovFile, error: innovError } = await supabase
        .from("innovation_files")
        .select("id, project_id, storage_path, file_name, mime_type")
        .eq("id", fileId)
        .maybeSingle();
      if (innovError) {
        return new Response(JSON.stringify({ error: "读取文件记录失败" }), {
          status: 500,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      if (innovFile) {
        // 项目成员 / 项目导师 / 管理员
        if (!admin) {
          const [member, mentor] = await Promise.all([
            isProjectMember(innovFile.project_id, user.id),
            isProjectMentor(innovFile.project_id, user.id),
          ]);
          if (!member && !mentor) {
            return new Response(JSON.stringify({ error: "无权下载该文件" }), {
              status: 403,
              headers: { ...corsHeaders, "Content-Type": "application/json" },
            });
          }
        }

        const { data: signed, error: signError } = await supabase.storage
          .from("shangshan-files")
          .createSignedUrl(innovFile.storage_path, 60, { download: innovFile.file_name });
        if (signError || !signed) {
          return new Response(JSON.stringify({ error: "签名失败" }), {
            status: 500,
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          });
        }

        return new Response(
          JSON.stringify({
            signedUrl: signed.signedUrl,
            fileName: innovFile.file_name,
            mimeType: innovFile.mime_type,
          }),
          { headers: { ...corsHeaders, "Content-Type": "application/json" } },
        );
      }

      // 3) 回落到旧表 files（旧模块兼容）
      const { data: oldFile, error: oldError } = await supabase
        .from("files")
        .select("id, owner_id, storage_path, mime_type")
        .eq("id", fileId)
        .maybeSingle();
      if (oldError) {
        return new Response(JSON.stringify({ error: "读取文件记录失败" }), {
          status: 500,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      if (!oldFile || (oldFile.owner_id !== user.id && !admin)) {
        return new Response(JSON.stringify({ error: "无权下载该文件" }), {
          status: 403,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      // 旧表无 file_name 列，用存储路径末段作为下载名
      const legacyName = oldFile.storage_path.split("/").pop() || "download";
      const { data: legacySigned, error: legacySignError } = await supabase.storage
        .from("shangshan-files")
        .createSignedUrl(oldFile.storage_path, 60, { download: legacyName });
      if (legacySignError || !legacySigned) {
        return new Response(JSON.stringify({ error: "签名失败" }), {
          status: 500,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      return new Response(
        JSON.stringify({
          signedUrl: legacySigned.signedUrl,
          fileName: legacyName,
          mimeType: oldFile.mime_type,
        }),
        { headers: { ...corsHeaders, "Content-Type": "application/json" } },
      );
    }

    // ========================================================
    // 上传模式
    // ========================================================
    const { fileName, mimeType, folder = "uploads", projectId, stage } = body;

    const hasProject = projectId !== undefined && projectId !== null && projectId !== "";
    const hasStage = stage !== undefined && stage !== null && stage !== "";
    if (hasProject !== hasStage) {
      return new Response(JSON.stringify({ error: "projectId 与 stage 必须同时提供" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // ---------- 大创上传：projectId + stage 都提供 ----------
    if (hasProject && hasStage) {
      // 1) stage 枚举
      if (!STAGES.includes(stage)) {
        return new Response(JSON.stringify({ error: "stage 参数无效" }), {
          status: 400,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }
      // 2) projectId 合法性
      if (!UUID_RE.test(String(projectId))) {
        return new Response(JSON.stringify({ error: "projectId 格式无效" }), {
          status: 400,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }
      // 3) 权限校验必须在签发 URL 之前
      const admin = await isAdmin(user.id);
      if (!admin && !(await isProjectMember(projectId, user.id))) {
        return new Response(JSON.stringify({ error: "无权向该项目上传文件" }), {
          status: 403,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      // 4) 目录固定 innovation/{projectId}/{stage}，忽略请求体的 folder
      const safeName = fileName.replace(/[^\w.\-\u4e00-\u9fa5]/g, "_");
      const objectPath = `innovation/${projectId}/${stage}/${user.id}/${Date.now()}_${safeName}`;

      const { data, error } = await supabase.storage
        .from("shangshan-files")
        .createSignedUploadUrl(objectPath);
      if (error) {
        return new Response(JSON.stringify({ error: error.message }), {
          status: 500,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      // 5) 写入 innovation_files + 审计日志（service role，绕开 RLS）
      const { data: fileRow, error: insertError } = await supabase
        .from("innovation_files")
        .insert({
          project_id: projectId,
          stage,
          uploaded_by: user.id,
          storage_path: objectPath,
          file_name: fileName,
          mime_type: mimeType || null,
          size_bytes: null,
        })
        .select("id")
        .single();
      if (insertError || !fileRow) {
        return new Response(JSON.stringify({ error: "文件记录写入失败" }), {
          status: 500,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      await supabase.from("audit_logs").insert({
        actor_id: user.id,
        action: "file.signed_upload_innovation",
        entity: "innovation_files",
        detail: { path: objectPath, projectId, stage, fileId: fileRow.id },
      });

      // 6) 返回体与旧版一致，额外带 fileId
      return new Response(
        JSON.stringify({
          signedUrl: data.signedUrl,
          token: data.token,
          path: objectPath,
          fileId: fileRow.id,
        }),
        { headers: { ...corsHeaders, "Content-Type": "application/json" } },
      );
    }

    // ---------- 旧上传逻辑：完全保持原样 ----------
    const safeName = fileName.replace(/[^\w.\-\u4e00-\u9fa5]/g, "_");
    const objectPath = `${folder}/${user.id}/${Date.now()}_${safeName}`;

    // Supabase Storage 预签名上传（腾讯云 COS 接入时替换为 COS 预签名）
    const { data, error } = await supabase.storage
      .from("shangshan-files")
      .createSignedUploadUrl(objectPath);

    if (error) {
      return new Response(JSON.stringify({ error: error.message }), {
        status: 500,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // 记录文件元数据（service role 写入，绕开 RLS）
    await supabase.from("files").insert({
      owner_id: user.id,
      storage_path: objectPath,
      mime_type: mimeType || null,
    });
    await supabase.from("audit_logs").insert({
      actor_id: user.id,
      action: "file.signed_upload",
      entity: "files",
      detail: { path: objectPath },
    });

    return new Response(
      JSON.stringify({ signedUrl: data.signedUrl, token: data.token, path: objectPath }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" } },
    );
  } catch (e) {
    return new Response(JSON.stringify({ error: String((e as Error)?.message ?? e) }), {
      status: 500,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
});
