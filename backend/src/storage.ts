import { randomUUID } from "node:crypto";
import type { Express, Request, RequestHandler, Response } from "express";
import type { Pool } from "pg";
import { z } from "zod";

type Role = "customer" | "restaurant" | "biker" | "admin";
type Claims = { sub: string; role: Role; restaurantId?: string };
type AuthenticatedRequest = Request & { user: Claims };

const BUCKET = "track-media";
const MIME_EXTENSIONS: Record<string, string> = {
  "image/jpeg": "jpg",
  "image/png": "png",
  "image/webp": "webp",
  "audio/mpeg": "mp3",
  "audio/mp4": "m4a",
  "audio/aac": "aac",
  "audio/ogg": "ogg",
  "audio/wav": "wav",
  "audio/webm": "webm",
};
const MAX_IMAGE_BYTES = 8 * 1024 * 1024;
const MAX_AUDIO_BYTES = 15 * 1024 * 1024;

function storageConfig() {
  const url = (process.env.SUPABASE_URL ?? "").replace(/\/$/, "");
  const key = process.env.SUPABASE_SECRET_KEY ?? process.env.SUPABASE_SERVICE_ROLE_KEY ?? "";
  if (!url || !key) throw new Error("supabase_storage_not_configured");
  return { url, key };
}

function storagePathUrl(url: string, action: "upload/sign" | "sign", path: string) {
  const encoded = path.split("/").map(encodeURIComponent).join("/");
  return `${url}/storage/v1/object/${action}/${BUCKET}/${encoded}`;
}

async function storageRequest(url: string, key: string, init: RequestInit) {
  const response = await fetch(url, {
    ...init,
    headers: {
      apikey: key,
      Authorization: `Bearer ${key}`,
      ...(init.headers ?? {}),
    },
  });
  const body = await response.json().catch(() => ({}));
  if (!response.ok) {
    const error = typeof body?.message === "string" ? body.message : "storage_request_failed";
    throw new Error(error);
  }
  return body as Record<string, any>;
}

async function assertRestaurantBiker(pool: Pool, restaurantId: string, bikerId: string) {
  const q = await pool.query(
    "select 1 from restaurant_bikers rb join restaurants r on r.id=rb.restaurant_id where rb.restaurant_id=$1 and rb.biker_user_id=$2 and rb.active=true and r.active=true",
    [restaurantId, bikerId],
  );
  return Boolean(q.rowCount);
}

async function canAccessPath(pool: Pool, user: Claims, path: string) {
  const parts = path.split("/");
  if (parts.length !== 4 || parts.some((part) => !part || part === "." || part === "..")) return false;

  if (parts[0] === "bikers" && parts[3].startsWith("profile-")) {
    const [, restaurantId, bikerId] = parts;
    if (user.role === "biker" && user.sub !== bikerId) return false;
    if (user.role === "restaurant") {
      const owner = await pool.query(
        "select 1 from restaurants where id=$1 and owner_user_id=$2 and active=true",
        [restaurantId, user.sub],
      );
      if (!owner.rowCount) return false;
    } else if (user.role === "biker") {
      if (user.restaurantId !== restaurantId) return false;
    } else if (user.role !== "admin") return false;
    return assertRestaurantBiker(pool, restaurantId, bikerId);
  }

  if (parts[0] === "employee-documents") {
    const [, restaurantId, bikerId] = parts;
    if (user.role === "biker") {
      if (user.sub !== bikerId || user.restaurantId !== restaurantId) return false;
    } else if (user.role === "restaurant") {
      const owner = await pool.query(
        "select 1 from restaurants where id=$1 and owner_user_id=$2 and active=true",
        [restaurantId, user.sub],
      );
      if (!owner.rowCount) return false;
    } else if (user.role !== "admin") return false;
    return assertRestaurantBiker(pool, restaurantId, bikerId);
  }

  if (parts[0] === "road-reports") {
    const [, restaurantId, bikerId] = parts;
    if (user.role === "biker") {
      if (user.sub !== bikerId || user.restaurantId !== restaurantId) return false;
    } else if (user.role === "restaurant") {
      const owner = await pool.query(
        "select 1 from restaurants where id=$1 and owner_user_id=$2 and active=true",
        [restaurantId, user.sub],
      );
      if (!owner.rowCount) return false;
    } else if (user.role !== "admin") return false;
    return assertRestaurantBiker(pool, restaurantId, bikerId);
  }
  if (parts[0] === "messages") {
    const [, restaurantId, bikerId] = parts;
    if (user.role === "biker") {
      if (user.sub !== bikerId || user.restaurantId !== restaurantId) return false;
    } else if (user.role === "restaurant") {
      const owner = await pool.query(
        "select 1 from restaurants where id=$1 and owner_user_id=$2 and active=true",
        [restaurantId, user.sub],
      );
      if (!owner.rowCount) return false;
    } else if (user.role !== "admin") return false;
    return assertRestaurantBiker(pool, restaurantId, bikerId);
  }
  return false;
}

export function registerStorageRoutes(app: Express, auth: RequestHandler, pool: Pool) {
  app.post("/v1/storage/upload-url", auth, async (req: Request, res: Response) => {
    const user = (req as AuthenticatedRequest).user;
    const parsed = z.object({
      purpose: z.enum(["biker_photo", "message_media", "employee_document", "biker_road_report"]),
      documentType: z.enum(["national_front", "national_back", "residence_front", "residence_back"]).optional(),
      bikerUserId: z.string().uuid().optional(),
      restaurantId: z.string().uuid().optional(),
      contentType: z.string().min(1).max(100),
      sizeBytes: z.number().int().positive(),
    }).safeParse(req.body);
    if (!parsed.success) return res.status(400).json({ error: "invalid_payload" });

    const { purpose, contentType, sizeBytes } = parsed.data;
    const extension = MIME_EXTENSIONS[contentType];
    if (!extension) return res.status(415).json({ error: "unsupported_media_type" });
    const isImage = contentType.startsWith("image/");
    if ((purpose === "biker_photo" || purpose === "employee_document" || purpose === "biker_road_report") && (!isImage || sizeBytes > MAX_IMAGE_BYTES)) {
      return res.status(413).json({ error: "image_limit_exceeded" });
    }
    if (purpose === "message_media" && sizeBytes > (isImage ? MAX_IMAGE_BYTES : MAX_AUDIO_BYTES)) {
      return res.status(413).json({ error: "media_limit_exceeded" });
    }

    let restaurantId = "";
    let bikerId = "";
    if (purpose === "biker_photo" || purpose === "biker_road_report") {
      if (user.role !== "biker") return res.status(403).json({ error: "forbidden" });
      restaurantId = user.restaurantId ?? "";
      bikerId = user.sub;
    } else if (purpose === "employee_document") {
      if (user.role !== "restaurant" && user.role !== "admin") return res.status(403).json({ error: "forbidden" });
      restaurantId = parsed.data.restaurantId ?? "";
      bikerId = parsed.data.bikerUserId ?? "";
      if (!restaurantId || !bikerId || !parsed.data.documentType) return res.status(400).json({ error: "document_details_required" });
      if (user.role === "restaurant") {
        const owner = await pool.query(
          "select 1 from restaurants where id=$1 and owner_user_id=$2 and active=true",
          [restaurantId, user.sub],
        );
        if (!owner.rowCount) return res.status(403).json({ error: "forbidden" });
      }
    } else {
      if (user.role !== "restaurant" && user.role !== "admin") return res.status(403).json({ error: "forbidden" });
      restaurantId = parsed.data.restaurantId ?? "";
      bikerId = parsed.data.bikerUserId ?? "";
      if (!restaurantId || !bikerId) return res.status(400).json({ error: "restaurant_and_biker_required" });
      if (user.role === "restaurant") {
        const owner = await pool.query(
          "select 1 from restaurants where id=$1 and owner_user_id=$2 and active=true",
          [restaurantId, user.sub],
        );
        if (!owner.rowCount) return res.status(403).json({ error: "forbidden" });
      }
    }

    if (!restaurantId || !(await assertRestaurantBiker(pool, restaurantId, bikerId))) {
      return res.status(403).json({ error: "biker_not_in_restaurant" });
    }

    try {
      const folder = purpose === "biker_photo"
        ? `bikers/${restaurantId}/${bikerId}/profile-${randomUUID()}.${extension}`
        : purpose === "employee_document"
          ? `employee-documents/${restaurantId}/${bikerId}/${parsed.data.documentType}-${randomUUID()}.${extension}`
          : purpose === "biker_road_report"
            ? `road-reports/${restaurantId}/${bikerId}/${randomUUID()}.${extension}`
            : `messages/${restaurantId}/${bikerId}/${randomUUID()}.${extension}`;
      const { url, key } = storageConfig();
      const result = await storageRequest(storagePathUrl(url, "upload/sign", folder), key, {
        method: "POST",
        headers: { "content-type": "application/json", "x-upsert": "false" },
        body: JSON.stringify({}),
      });
      if (typeof result.token !== "string") throw new Error("storage_signed_token_missing");
      return res.status(201).json({
        bucket: BUCKET,
        path: folder,
        token: result.token,
        expiresInSeconds: 7200,
        uploadUrl: `${url}/storage/v1/object/upload/sign/${BUCKET}/${folder.split("/").map(encodeURIComponent).join("/")}?token=${encodeURIComponent(result.token)}`,
      });
    } catch (error) {
      console.error("Storage upload URL creation failed", error);
      return res.status(502).json({ error: "storage_unavailable" });
    }
  });

  app.post("/v1/storage/download-url", auth, async (req: Request, res: Response) => {
    const user = (req as AuthenticatedRequest).user;
    const parsed = z.object({ path: z.string().min(1).max(500) }).safeParse(req.body);
    if (!parsed.success) return res.status(400).json({ error: "invalid_payload" });
    try {
      if (!(await canAccessPath(pool, user, parsed.data.path))) {
        return res.status(403).json({ error: "forbidden" });
      }
      const { url, key } = storageConfig();
      const result = await storageRequest(storagePathUrl(url, "sign", parsed.data.path), key, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ expiresIn: 900 }),
      });
      const signed = typeof result.signedURL === "string" ? result.signedURL : result.signedUrl;
      if (typeof signed !== "string") throw new Error("storage_signed_url_missing");
      const signedUrl = signed.startsWith("http") ? signed : `${url}/storage/v1${signed.startsWith("/") ? "" : "/"}${signed}`;
      return res.json({ signedUrl, expiresInSeconds: 900 });
    } catch (error) {
      console.error("Storage download URL creation failed", error);
      return res.status(502).json({ error: "storage_unavailable" });
    }
  });
}
