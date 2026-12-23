import type { Express, Request, RequestHandler, Response } from "express";
import type { Pool } from "pg";
import type { Server } from "socket.io";
import { z } from "zod";
import { notifyUser } from "./notifications.js";

type Role = "restaurant" | "biker" | "admin";
type Claims = { sub: string; role: Role; restaurantId?: string };
type AuthenticatedRequest = Request & { user: Claims };

async function restaurantOwnedBy(pool: Pool, restaurantId: string, userId: string) {
  const q = await pool.query(
    "select 1 from restaurants where id=$1 and owner_user_id=$2 and active=true",
    [restaurantId, userId],
  );
  return Boolean(q.rowCount);
}

async function assignedBiker(pool: Pool, restaurantId: string, bikerId: string) {
  const q = await pool.query(
    "select 1 from restaurant_bikers rb join users u on u.id=rb.biker_user_id where rb.restaurant_id=$1 and rb.biker_user_id=$2 and rb.active=true and u.active=true",
    [restaurantId, bikerId],
  );
  return Boolean(q.rowCount);
}

async function canAccessConversation(pool: Pool, user: Claims, conversationId: string) {
  const q = await pool.query(
    "select id,restaurant_id,biker_user_id from chat_conversations where id=$1 and active=true",
    [conversationId],
  );
  if (!q.rowCount) return null;
  const conversation = q.rows[0];
  if (user.role === "admin") return conversation;
  if (user.role === "biker" &&
      user.sub === conversation.biker_user_id &&
      user.restaurantId === conversation.restaurant_id) return conversation;
  if (user.role === "restaurant" &&
      await restaurantOwnedBy(pool, conversation.restaurant_id, user.sub)) return conversation;
  return null;
}

export function registerChatRoutes(
  app: Express,
  auth: RequestHandler,
  pool: Pool,
  io: Server,
) {
  app.get("/v1/chat/conversations", auth, async (req: Request, res: Response) => {
    const user = (req as AuthenticatedRequest).user;
    let rows;
    if (user.role === "admin") {
      const q = await pool.query(
        `select c.id,c.restaurant_id,r.name as restaurant_name,c.biker_user_id,u.full_name as biker_name,
                c.last_message_at,c.created_at,
                (select body from chat_messages m where m.conversation_id=c.id order by m.id desc limit 1) as last_message,
                (select count(*)::int from chat_messages m where m.conversation_id=c.id and m.sender_user_id<>$1 and m.read_at is null) as unread_count
           from chat_conversations c join restaurants r on r.id=c.restaurant_id
           join users u on u.id=c.biker_user_id where c.active=true order by c.last_message_at desc nulls last`,
        [user.sub],
      );
      rows = q.rows;
    } else if (user.role === "restaurant") {
      const q = await pool.query(
        `select c.id,c.restaurant_id,r.name as restaurant_name,c.biker_user_id,u.full_name as biker_name,
                c.last_message_at,c.created_at,
                (select body from chat_messages m where m.conversation_id=c.id order by m.id desc limit 1) as last_message,
                (select count(*)::int from chat_messages m where m.conversation_id=c.id and m.sender_user_id<>$2 and m.read_at is null) as unread_count
           from chat_conversations c join restaurants r on r.id=c.restaurant_id
           join users u on u.id=c.biker_user_id where c.restaurant_id=$1 and c.active=true
           order by c.last_message_at desc nulls last`,
        [user.restaurantId ?? null, user.sub],
      );
      rows = q.rows;
    } else if (user.role === "biker") {
      const q = await pool.query(
        `select c.id,c.restaurant_id,r.name as restaurant_name,c.biker_user_id,u.full_name as biker_name,
                c.last_message_at,c.created_at,
                (select body from chat_messages m where m.conversation_id=c.id order by m.id desc limit 1) as last_message,
                (select count(*)::int from chat_messages m where m.conversation_id=c.id and m.sender_user_id<>$2 and m.read_at is null) as unread_count
           from chat_conversations c join restaurants r on r.id=c.restaurant_id
           join users u on u.id=c.biker_user_id where c.biker_user_id=$1 and c.restaurant_id=$3 and c.active=true
           order by c.last_message_at desc nulls last`,
        [user.sub, user.sub, user.restaurantId ?? null],
      );
      rows = q.rows;
    } else {
      return res.status(403).json({ error: "forbidden" });
    }
    return res.json({ conversations: rows });
  });

  app.post("/v1/chat/conversations", auth, async (req: Request, res: Response) => {
    const user = (req as AuthenticatedRequest).user;
    if (user.role !== "restaurant" && user.role !== "admin") {
      return res.status(403).json({ error: "forbidden" });
    }
    const parsed = z.object({
      restaurantId: z.string().uuid().optional(),
      bikerUserId: z.string().uuid(),
    }).safeParse(req.body);
    if (!parsed.success) return res.status(400).json({ error: "invalid_payload" });
    const restaurantId = user.role === "restaurant"
      ? user.restaurantId
      : parsed.data.restaurantId;
    if (!restaurantId) return res.status(400).json({ error: "restaurant_required" });
    if (user.role === "restaurant" &&
        !(await restaurantOwnedBy(pool, restaurantId, user.sub))) {
      return res.status(403).json({ error: "forbidden" });
    }
    if (!(await assignedBiker(pool, restaurantId, parsed.data.bikerUserId))) {
      return res.status(404).json({ error: "biker_not_found_in_restaurant" });
    }
    const q = await pool.query(
      `insert into chat_conversations(restaurant_id,biker_user_id)
       values($1,$2) on conflict(restaurant_id,biker_user_id)
       do update set active=true returning id,restaurant_id,biker_user_id`,
      [restaurantId, parsed.data.bikerUserId],
    );
    return res.status(201).json({ conversation: q.rows[0] });
  });

  app.get("/v1/chat/conversations/:id/messages", auth, async (req: Request, res: Response) => {
    const user = (req as AuthenticatedRequest).user;
    const conversation = await canAccessConversation(pool, user, String(req.params.id));
    if (!conversation) return res.status(404).json({ error: "conversation_not_found" });
    const before = Number(req.query.before ?? Number.MAX_SAFE_INTEGER);
    const limit = Math.min(Math.max(Number(req.query.limit ?? 50), 1), 100);
    if (!Number.isSafeInteger(before) || before < 1) {
      return res.status(400).json({ error: "invalid_cursor" });
    }
    const q = await pool.query(
      `select m.id,m.sender_user_id,u.full_name as sender_name,m.message_type,m.body,m.media_path,
              m.created_at,m.delivered_at,m.read_at
         from chat_messages m join users u on u.id=m.sender_user_id
        where m.conversation_id=$1 and m.id<$2 order by m.id desc limit $3`,
      [conversation.id, before, limit],
    );
    await pool.query(
      "update chat_messages set delivered_at=coalesce(delivered_at,now()) where conversation_id=$1 and sender_user_id<>$2 and delivered_at is null",
      [conversation.id, user.sub],
    );
    await pool.query(
      "update chat_messages set read_at=coalesce(read_at,now()) where conversation_id=$1 and sender_user_id<>$2 and read_at is null",
      [conversation.id, user.sub],
    );
    io.to(`chat:${conversation.id}`).emit("chat:read", {
      conversationId: conversation.id, readerUserId: user.sub,
    });
    return res.json({ messages: q.rows.reverse() });
  });

  app.post("/v1/chat/conversations/:id/messages", auth, async (req: Request, res: Response) => {
    const user = (req as AuthenticatedRequest).user;
    const conversation = await canAccessConversation(pool, user, String(req.params.id));
    if (!conversation) return res.status(404).json({ error: "conversation_not_found" });
    const parsed = z.object({
      type: z.enum(["text", "image", "audio"]),
      body: z.string().max(4000).optional(),
      mediaPath: z.string().max(500).optional(),
    }).safeParse(req.body);
    if (!parsed.success) return res.status(400).json({ error: "invalid_payload" });
    const { type, body, mediaPath } = parsed.data;
    if (type === "text" && !body?.trim()) {
      return res.status(400).json({ error: "message_text_required" });
    }
    if (type !== "text") {
      const expected = `messages/${conversation.restaurant_id}/${conversation.biker_user_id}/`;
      if (!mediaPath?.startsWith(expected) ||
          mediaPath.split("/").length !== 4 ||
          mediaPath.includes("..")) {
        return res.status(400).json({ error: "invalid_media_path" });
      }
    }
    const recipientId = user.sub === conversation.biker_user_id
      ? (await pool.query("select owner_user_id from restaurants where id=$1", [conversation.restaurant_id])).rows[0]?.owner_user_id
      : conversation.biker_user_id;
    if (!recipientId) return res.status(409).json({ error: "recipient_not_found" });
    const q = await pool.query(
      `insert into chat_messages(conversation_id,sender_user_id,message_type,body,media_path,delivered_at)
       values($1,$2,$3,$4,$5,null)
       returning id,conversation_id,sender_user_id,message_type,body,media_path,created_at,delivered_at,read_at`,
      [conversation.id, user.sub, type, type === "text" ? body!.trim() : null, mediaPath ?? null],
    );
    await pool.query(
      "update chat_conversations set last_message_at=now() where id=$1",
      [conversation.id],
    );
    const message = q.rows[0];
    io.to(`chat:${conversation.id}`).emit("chat:message", message);
    await notifyUser(
      recipientId,
      "رسالة جديدة",
      type === "text" ? body!.trim().slice(0, 120) : type === "image" ? "أرسل لك صورة" : "أرسل لك تسجيلاً صوتياً",
      { type: "chat_message", conversationId: conversation.id, messageId: String(message.id) },
    );
    return res.status(201).json({ message });
  });
}
