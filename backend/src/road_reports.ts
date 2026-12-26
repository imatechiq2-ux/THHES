import type { Express, RequestHandler } from "express";
import type { Pool } from "pg";
import type { Server } from "socket.io";

type Claims = { sub: string; role: "customer" | "restaurant" | "biker" | "admin"; restaurantId?: string };
type Notify = (userId: string, title: string, body: string, data?: Record<string, string>) => Promise<unknown>;

export function registerRoadReportRoutes(
  app: Express,
  auth: RequestHandler,
  pool: Pool,
  io: Server,
  notifyUser: Notify,
) {
  let ready: Promise<void> | null = null;
  async function ensureTable() {
    if (!ready) ready = pool.query(`
      CREATE TABLE IF NOT EXISTS biker_road_reports (
        id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
        restaurant_id uuid NOT NULL REFERENCES restaurants(id) ON DELETE CASCADE,
        biker_user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        shift_id uuid NOT NULL REFERENCES biker_shifts(id) ON DELETE CASCADE,
        report_type text NOT NULL CHECK (report_type IN ('traffic','accident','road_closed','checkpoint','obstacle','other')),
        description text NOT NULL DEFAULT '',
        latitude numeric(10,7) NOT NULL CHECK (latitude BETWEEN -90 AND 90),
        longitude numeric(10,7) NOT NULL CHECK (longitude BETWEEN -180 AND 180),
        image_path text,
        status text NOT NULL DEFAULT 'new' CHECK (status IN ('new','acknowledged','resolved','dismissed')),
        manager_note text,
        created_at timestamptz NOT NULL DEFAULT now(),
        updated_at timestamptz NOT NULL DEFAULT now()
      );
      CREATE INDEX IF NOT EXISTS biker_road_reports_restaurant_time_idx
        ON biker_road_reports(restaurant_id, created_at DESC);
      CREATE INDEX IF NOT EXISTS biker_road_reports_biker_time_idx
        ON biker_road_reports(biker_user_id, created_at DESC);
    `).then(() => undefined).catch((error) => { ready = null; throw error; });
    await ready;
  }

  app.post("/v1/biker/road-reports", auth, async (req: any, res) => {
    const user = req.user as Claims;
    if (user.role !== "biker") return res.status(403).json({ error: "forbidden" });
    const parsed = (await import("zod")).z.object({
      type: (await import("zod")).z.enum(["traffic","accident","road_closed","checkpoint","obstacle","other"]),
      description: (await import("zod")).z.string().max(1000).default(""),
      latitude: (await import("zod")).z.number().min(-90).max(90),
      longitude: (await import("zod")).z.number().min(-180).max(180),
      imagePath: (await import("zod")).z.string().max(500).optional().nullable(),
    }).safeParse(req.body);
    if (!parsed.success) return res.status(400).json({ error: "invalid_payload" });
    await ensureTable();
    const shift = await pool.query(
      "select id,restaurant_id from biker_shifts where biker_user_id=$1 and status in ('active','end_requested') order by actual_started_at desc limit 1",
      [user.sub],
    );
    if (!shift.rowCount) return res.status(409).json({ error: "no_active_shift" });
    const { id: shiftId, restaurant_id: restaurantId } = shift.rows[0];
    if (parsed.data.imagePath && !parsed.data.imagePath.startsWith(`road-reports/${restaurantId}/${user.sub}/`)) {
      return res.status(400).json({ error: "invalid_image_path" });
    }
    const report = await pool.query(
      "insert into biker_road_reports(restaurant_id,biker_user_id,shift_id,report_type,description,latitude,longitude,image_path) values($1,$2,$3,$4,$5,$6,$7,$8) returning *",
      [restaurantId,user.sub,shiftId,parsed.data.type,parsed.data.description,parsed.data.latitude,parsed.data.longitude,parsed.data.imagePath ?? null],
    );
    const owner = await pool.query("select owner_user_id from restaurants where id=$1 and active=true", [restaurantId]);
    io.to(`restaurant:${restaurantId}`).emit("biker:road_report", report.rows[0]);
    if (owner.rowCount) {
      await notifyUser(owner.rows[0].owner_user_id, "بلاغ طريق جديد من السائق", parsed.data.description || "تم إرسال بلاغ طريق مع الموقع.", {
        type: "biker_road_report", reportId: report.rows[0].id, bikerId: user.sub,
      });
    }
    return res.status(201).json({ report: report.rows[0] });
  });

  app.get("/v1/biker/road-reports", auth, async (req: any, res) => {
    const user = req.user as Claims;
    if (user.role !== "biker") return res.status(403).json({ error: "forbidden" });
    await ensureTable();
    const result = await pool.query(
      "select * from biker_road_reports where biker_user_id=$1 order by created_at desc limit 100",
      [user.sub],
    );
    return res.json({ reports: result.rows });
  });

  app.get("/v1/restaurant/road-reports", auth, async (req: any, res) => {
    const user = req.user as Claims;
    if (user.role !== "restaurant") return res.status(403).json({ error: "forbidden" });
    const restaurant = await pool.query(
      "select id from restaurants where owner_user_id=$1 and active=true limit 1",
      [user.sub],
    );
    if (!restaurant.rowCount) return res.status(403).json({ error: "restaurant_not_configured" });
    await ensureTable();
    const result = await pool.query(
      "select rr.*,u.full_name as biker_name,p.photo_url from biker_road_reports rr join users u on u.id=rr.biker_user_id left join biker_profiles p on p.biker_user_id=rr.biker_user_id where rr.restaurant_id=$1 order by rr.created_at desc limit 200",
      [restaurant.rows[0].id],
    );
    return res.json({ reports: result.rows });
  });

  app.patch("/v1/restaurant/road-reports/:id", auth, async (req: any, res) => {
    const user = req.user as Claims;
    if (user.role !== "restaurant") return res.status(403).json({ error: "forbidden" });
    const parsed = (await import("zod")).z.object({
      status: (await import("zod")).z.enum(["acknowledged","resolved","dismissed"]),
      managerNote: (await import("zod")).z.string().max(500).optional().default(""),
    }).safeParse(req.body);
    if (!parsed.success) return res.status(400).json({ error: "invalid_payload" });
    const restaurant = await pool.query("select id from restaurants where owner_user_id=$1 and active=true limit 1", [user.sub]);
    if (!restaurant.rowCount) return res.status(403).json({ error: "restaurant_not_configured" });
    await ensureTable();
    const result = await pool.query(
      "update biker_road_reports set status=$3,manager_note=$4,updated_at=now() where id=$1 and restaurant_id=$2 returning *",
      [req.params.id,restaurant.rows[0].id,parsed.data.status,parsed.data.managerNote],
    );
    if (!result.rowCount) return res.status(404).json({ error: "road_report_not_found" });
    io.to(`user:${result.rows[0].biker_user_id}`).emit("biker:road_report_update", result.rows[0]);
    return res.json({ report: result.rows[0] });
  });
}
