import "dotenv/config";
import { readFile } from "node:fs/promises";
import bcrypt from "bcryptjs";
import express from "express";
import cors from "cors";
import helmet from "helmet";
import rateLimit from "express-rate-limit";
import { createServer } from "node:http";
import jwt from "jsonwebtoken";
import { createHash, randomBytes } from "node:crypto";
import { Server } from "socket.io";
import { z } from "zod";
import { pool } from "./db.js";
import { notifyUser } from "./notifications.js";
import { registerStorageRoutes } from "./storage.js";
import { registerChatRoutes } from "./chat.js";
import { registerRoadReportRoutes } from "./road_reports.js";

const app=express();
const httpServer=createServer(app);
const io=new Server(httpServer,{cors:{origin:(process.env.CORS_ORIGINS??"*").split(","),methods:["GET","POST"]}});
app.use(helmet());
app.use(cors({origin:(process.env.CORS_ORIGINS??"*").split(",")}));
app.use(express.json({limit:"1mb"}));
app.use(rateLimit({windowMs:60_000,limit:120,standardHeaders:true,legacyHeaders:false}));
const secret: string = process.env.JWT_SECRET ?? "";
if(!secret) throw new Error("JWT_SECRET is required");
type Role="customer"|"restaurant"|"biker"|"admin";
type Claims={sub:string;role:Role;restaurantId?:string};
function auth(req:any,res:any,next:any){try{const h=req.headers.authorization??"";const token=h.startsWith("Bearer ")?h.slice(7):"";req.user=jwt.verify(token,secret) as unknown as Claims;next();}catch{return res.status(401).json({error:"unauthorized"});}}
function roles(...allowed:Role[]){return (req:any,res:any,next:any)=>allowed.includes(req.user.role)?next():res.status(403).json({error:"forbidden"});}
registerStorageRoutes(app, auth, pool);
registerChatRoutes(app, auth, pool, io);
registerRoadReportRoutes(app, auth, pool, io, notifyUser);
app.get("/health",(_req,res)=>res.json({ok:true,service:"track-biker-api",time:new Date().toISOString()}));
app.post("/v1/device-tokens",auth,async(req:any,res)=>{
 const parsed=z.object({token:z.string().min(20),platform:z.enum(["android","ios"])}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 await pool.query("insert into device_tokens(user_id,token,platform) values($1,$2,$3) on conflict(token) do update set user_id=excluded.user_id,platform=excluded.platform,enabled=true",[req.user.sub,parsed.data.token,parsed.data.platform]);
 res.status(201).json({registered:true});
});
app.post("/v1/orders",auth,roles("customer"),async(req:any,res)=>{
 const schema=z.object({restaurantId:z.string().uuid(),addressId:z.string().uuid(),items:z.array(z.object({productId:z.string().uuid(),quantity:z.number().int().min(1).max(50)})).min(1),notes:z.string().max(500).optional()});
 const parsed=schema.safeParse(req.body); if(!parsed.success)return res.status(400).json({error:"invalid_payload",details:parsed.error.flatten()});
 const c=await pool.connect();
 try{
  await c.query("begin");
  const restaurant=await c.query("select id,owner_user_id,accepting_orders from restaurants where id=$1 and active=true for update",[parsed.data.restaurantId]);
  if(!restaurant.rowCount||!restaurant.rows[0].accepting_orders)throw new Error("restaurant_unavailable");
  const address=await c.query("select id from addresses where id=$1 and user_id=$2",[parsed.data.addressId,req.user.sub]);
  if(!address.rowCount)throw new Error("address_not_found");
  const ids=parsed.data.items.map(i=>i.productId);
  const products=await c.query("select id,name,price_iqd,available from products where restaurant_id=$1 and id=any($2::uuid[]) for share",[parsed.data.restaurantId,ids]);
  if(products.rowCount!==new Set(ids).size||products.rows.some((p:any)=>!p.available))throw new Error("product_unavailable");
  let total=0; const map=new Map(products.rows.map((p:any)=>[p.id,p]));
  for(const item of parsed.data.items)total+=Number(map.get(item.productId).price_iqd)*item.quantity;
  const order=await c.query("insert into orders(customer_user_id,restaurant_id,address_id,status,total_iqd,notes) values($1,$2,$3,'pending_restaurant',$4,$5) returning id,status,total_iqd,created_at",[req.user.sub,parsed.data.restaurantId,parsed.data.addressId,total,parsed.data.notes??null]);
  for(const item of parsed.data.items){const p:any=map.get(item.productId);await c.query("insert into order_items(order_id,product_id,product_name,unit_price_iqd,quantity) values($1,$2,$3,$4,$5)",[order.rows[0].id,p.id,p.name,p.price_iqd,item.quantity]);}
  await c.query("insert into order_status_history(order_id,status,changed_by) values($1,'pending_restaurant',$2)",[order.rows[0].id,req.user.sub]);
  await c.query("commit");
  const restaurantOwner=restaurant.rows[0].owner_user_id;
  await notifyUser(restaurantOwner,"طلب جديد من Track Biker",`لديك طلب جديد رقم ${order.rows[0].id}`,{type:"new_order",orderId:order.rows[0].id});
  io.to(`restaurant:${parsed.data.restaurantId}`).emit("order:new",order.rows[0]);
  res.status(201).json({order:order.rows[0],paymentMethod:"cash_on_delivery"});
 }catch(e:any){await c.query("rollback");res.status(400).json({error:e.message==="restaurant_unavailable"||e.message==="address_not_found"||e.message==="product_unavailable"?e.message:"order_create_failed"});}
 finally{c.release();}
});
app.post("/v1/orders/:id/restaurant-decision",auth,roles("restaurant"),async(req:any,res)=>{
 const parsed=z.object({decision:z.enum(["accept","reject"]),reason:z.string().max(300).optional(),prepMinutes:z.number().int().min(1).max(240).optional()}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 const c=await pool.connect();
 try{
  await c.query("begin");
  const q=await c.query("select o.*,r.id as rid from orders o join restaurants r on r.id=o.restaurant_id where o.id=$1 and r.owner_user_id=$2 for update",[req.params.id,req.user.sub]);
  if(!q.rowCount)throw new Error("order_not_found");
  if(q.rows[0].status!=="pending_restaurant")throw new Error("order_already_processed");
  const status=parsed.data.decision==="accept"?"preparing":"rejected";
  const updated=await c.query("update orders set status=$2,rejection_reason=$3,prep_minutes=$4,updated_at=now() where id=$1 returning *",[req.params.id,status,parsed.data.reason??null,parsed.data.prepMinutes??null]);
  await c.query("insert into order_status_history(order_id,status,changed_by,note) values($1,$2,$3,$4)",[req.params.id,status,req.user.sub,parsed.data.reason??null]);
  await c.query("commit");
  const customer=q.rows[0].customer_user_id;
  await notifyUser(customer,status==="preparing"?"المطعم قبل طلبك":"تعذر قبول طلبك",status==="preparing"?"بدأ المطعم بتحضير طلبك":(parsed.data.reason??"يرجى اختيار مطعم آخر"),{type:"order_update",orderId:req.params.id,status});
  io.to(`order:${req.params.id}`).emit("order:status",updated.rows[0]);
  res.json({order:updated.rows[0]});
 }catch(e:any){await c.query("rollback");res.status(409).json({error:e.message});}finally{c.release();}
});
app.post("/v1/orders/:id/offer-biker",auth,roles("admin","restaurant"),async(req:any,res)=>{
 const c=await pool.connect();
 try{
  await c.query("begin");
  const q=await c.query("select o.*,r.owner_user_id from orders o join restaurants r on r.id=o.restaurant_id where o.id=$1 for update",[req.params.id]);
  if(!q.rowCount)throw new Error("order_not_found");
  if(req.user.role==="restaurant"&&q.rows[0].owner_user_id!==req.user.sub)throw new Error("forbidden");
  if(!["preparing","ready_for_pickup"].includes(q.rows[0].status))throw new Error("order_not_ready");
  const bikers=await c.query("select user_id from biker_profiles where is_available=true and is_active=true");
  await c.query("update orders set status='finding_biker',updated_at=now() where id=$1",[req.params.id]);
  await c.query("commit");
  for(const b of bikers.rows){await notifyUser(b.user_id,"New delivery request","A delivery is available. Open Track Biker BIKER to review it.",{type:"delivery_offer",orderId:req.params.id});}
  io.emit("dispatch:new",{orderId:req.params.id});
  res.json({offeredTo:bikers.rowCount});
 }catch(e:any){await c.query("rollback");res.status(409).json({error:e.message});}finally{c.release();}
});
app.post("/v1/orders/:id/claim",auth,roles("biker"),async(req:any,res)=>{
 const c=await pool.connect();
 try{
  await c.query("begin");
  const q=await c.query("select * from orders where id=$1 for update",[req.params.id]);
  if(!q.rowCount||q.rows[0].status!=="finding_biker")throw new Error("offer_unavailable");
  await c.query("insert into order_bikers(order_id,biker_user_id) values($1,$2)",[req.params.id,req.user.sub]);
  const updated=await c.query("update orders set status='biker_assigned',biker_user_id=$2,updated_at=now() where id=$1 returning *",[req.params.id,req.user.sub]);
  await c.query("insert into order_status_history(order_id,status,changed_by) values($1,'biker_assigned',$2)",[req.params.id,req.user.sub]);
  await c.query("commit");
  await notifyUser(q.rows[0].customer_user_id,"تم تعيين مندوب لطلبك","مندوب Track Biker في طريقه لاستلام طلبك.",{type:"order_update",orderId:req.params.id,status:"biker_assigned"});
  io.to(`restaurant:${q.rows[0].restaurant_id}`).emit("order:biker_assigned",updated.rows[0]);
  res.json({order:updated.rows[0]});
 }catch(e:any){await c.query("rollback");res.status(409).json({error:e.message});}finally{c.release();}
});
app.post("/v1/orders/:id/status",auth,async(req:any,res)=>{
 const parsed=z.object({status:z.enum(["picked_up","delivering","delivered"]),latitude:z.number().min(-90).max(90).optional(),longitude:z.number().min(-180).max(180).optional()}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 const c=await pool.connect();
 try{
  await c.query("begin");
  const q=await c.query("select * from orders where id=$1 for update",[req.params.id]);
  if(!q.rowCount)throw new Error("order_not_found");
  const o=q.rows[0];
  if(req.user.role!=="admin"&&o.biker_user_id!==req.user.sub)throw new Error("forbidden");
  const allowed:Record<string,string[]>={picked_up:["biker_assigned"],delivering:["picked_up"],delivered:["delivering"]};
  if(!allowed[parsed.data.status].includes(o.status))throw new Error("invalid_transition");
  await c.query("update orders set status=$2,updated_at=now() where id=$1",[req.params.id,parsed.data.status]);
  await c.query("insert into order_status_history(order_id,status,changed_by) values($1,$2,$3)",[req.params.id,parsed.data.status,req.user.sub]);
  if(parsed.data.latitude!==undefined&&parsed.data.longitude!==undefined)await c.query("insert into biker_locations(order_id,biker_user_id,latitude,longitude) values($1,$2,$3,$4)",[req.params.id,req.user.sub,parsed.data.latitude,parsed.data.longitude]);
  await c.query("commit");
  await notifyUser(o.customer_user_id,"تحديث طلب Track Biker",`حالة طلبك: ${parsed.data.status}`,{type:"order_update",orderId:req.params.id,status:parsed.data.status});
  io.to(`order:${req.params.id}`).emit("order:status",{orderId:req.params.id,status:parsed.data.status});
  res.json({orderId:req.params.id,status:parsed.data.status});
 }catch(e:any){await c.query("rollback");res.status(409).json({error:e.message});}finally{c.release();}
});


app.post("/v1/admin/restaurants",auth,roles("admin"),async(req:any,res)=>{
 const parsed=z.object({name:z.string().min(2).max(120),description:z.string().max(500).optional(),phone:z.string().max(20).optional(),addressText:z.string().max(300).optional(),latitude:z.number().min(-90).max(90).optional(),longitude:z.number().min(-180).max(180).optional()}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload",details:parsed.error.flatten()});
 try{
  const q=await pool.query("insert into restaurants(owner_user_id,name,description,phone,address_text,latitude,longitude) values($1,$2,$3,$4,$5,$6,$7) returning id,name,owner_user_id,active,phone,address_text,latitude,longitude,created_at",[req.user.sub,parsed.data.name.trim(),parsed.data.description?.trim()||null,parsed.data.phone?.trim()||null,parsed.data.addressText?.trim()||null,parsed.data.latitude??null,parsed.data.longitude??null]);
  res.status(201).json({restaurant:q.rows[0]});
 }catch(e:any){res.status(500).json({error:"restaurant_create_failed"});}
});
app.get("/v1/admin/restaurants",auth,roles("admin"),async(_req,res)=>{
 const q=await pool.query("select id,name,owner_user_id,active from restaurants where active=true order by name");
 res.json({restaurants:q.rows});
});
app.get("/v1/admin/bikers",auth,roles("admin"),async(_req,res)=>{
 const q=await pool.query("select rb.restaurant_id,r.name as restaurant_name,u.id as biker_user_id,u.full_name from restaurant_bikers rb join restaurants r on r.id=rb.restaurant_id join users u on u.id=rb.biker_user_id where rb.active=true and r.active=true and u.active=true order by r.name,u.full_name");
 res.json({bikers:q.rows});
});
app.post("/v1/admin/restaurants/:restaurantId/manager",auth,roles("admin"),async(req:any,res)=>{
 const parsed=z.object({fullName:z.string().min(2).max(100),username:z.string().min(3).max(32).regex(/^[a-zA-Z0-9_.-]+$/),password:z.string().min(12).max(72)}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 const c=await pool.connect();
 try{
  await c.query("begin");
  const r=await c.query("select id from restaurants where id=$1 and active=true",[req.params.restaurantId]);
  if(!r.rowCount)throw new Error("restaurant_not_found");
  const hash=await bcrypt.hash(parsed.data.password,12);
  const u=await c.query("insert into users(username,password_hash,full_name,role) values($1,$2,$3,'restaurant') returning id,full_name,username,role",[parsed.data.username.toLowerCase(),hash,parsed.data.fullName]);
  await c.query("update restaurants set owner_user_id=$2 where id=$1",[req.params.restaurantId,u.rows[0].id]);
  await c.query("commit");res.status(201).json({manager:u.rows[0],restaurantId:req.params.restaurantId});
 }catch(e:any){await c.query("rollback");res.status(409).json({error:e.code==="23505"?"username_already_registered":e.message==="restaurant_not_found"?e.message:"manager_create_failed"});}finally{c.release();}
});

/* Restaurant-owned courier management and shift lifecycle. All timestamps are
   stored as timestamptz; clients should display them in Asia/Baghdad. */
async function restaurantForOwner(userId:string){
 const r=await pool.query("select id from restaurants where owner_user_id=$1 and active=true limit 1",[userId]);
 return r.rows[0]?.id as string|undefined;
}
app.get("/v1/biker/profile",auth,roles("biker"),async(req:any,res)=>{
 const q=await pool.query("select u.id,u.full_name,u.username,p.vehicle_type,p.plate_number,p.photo_url from users u left join biker_profiles p on p.user_id=u.id where u.id=$1",[req.user.sub]);
 if(!q.rowCount)return res.status(404).json({error:"profile_not_found"});
 res.json({profile:q.rows[0]});
});
app.post("/v1/biker/profile",auth,roles("biker"),async(req:any,res)=>{
 const parsed=z.object({photoUrl:z.string().url().max(1000).nullable().optional(),plateNumber:z.string().max(30).nullable().optional()}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 await pool.query("insert into biker_profiles(user_id,photo_url,plate_number) values($1,$2,$3) on conflict(user_id) do update set photo_url=coalesce($2,biker_profiles.photo_url),plate_number=coalesce($3,biker_profiles.plate_number)",[req.user.sub,parsed.data.photoUrl??null,parsed.data.plateNumber??null]);
 await pool.query("insert into biker_activity_log(restaurant_id,biker_user_id,event_type) select restaurant_id,$1,'profile_updated' from restaurant_bikers where biker_user_id=$1 and active=true",[req.user.sub]);
 res.json({profile:(await pool.query("select u.id,u.full_name,u.username,p.vehicle_type,p.plate_number,p.photo_url from users u left join biker_profiles p on p.user_id=u.id where u.id=$1",[req.user.sub])).rows[0]});
});
app.get("/v1/restaurant/reports/shifts",auth,roles("restaurant"),async(req:any,res)=>{
 const restaurantId=await restaurantForOwner(req.user.sub);if(!restaurantId)return res.status(403).json({error:"restaurant_not_configured"});
 const q=await pool.query("select u.id as biker_user_id,u.full_name as biker_name,count(s.id)::int as shifts_count,coalesce(sum(extract(epoch from (coalesce(s.actual_ended_at,case when s.status='active' then now() else null end)-s.actual_started_at))/3600) filter(where s.actual_started_at is not null),0)::numeric(10,2) as worked_hours,count(*) filter(where s.status='ended')::int as ended_shifts,max(s.actual_ended_at) as last_ended_at from restaurant_bikers rb join users u on u.id=rb.biker_user_id left join biker_shifts s on s.biker_user_id=u.id and s.restaurant_id=rb.restaurant_id and s.status in ('active','end_requested','ended') where rb.restaurant_id=$1 group by u.id,u.full_name order by u.full_name",[restaurantId]);
 res.json({reports:q.rows});
});
app.get("/v1/restaurant/bikers/:bikerId/activity",auth,roles("restaurant"),async(req:any,res)=>{
 const restaurantId=await restaurantForOwner(req.user.sub);if(!restaurantId)return res.status(403).json({error:"restaurant_not_configured"});
 const owned=await pool.query("select 1 from restaurant_bikers where restaurant_id=$1 and biker_user_id=$2",[restaurantId,req.params.bikerId]);
 if(!owned.rowCount)return res.status(404).json({error:"biker_not_found"});
 const q=await pool.query("select id,event_type,details,created_at from biker_activity_log where restaurant_id=$1 and biker_user_id=$2 order by created_at desc limit 100",[restaurantId,req.params.bikerId]);
 res.json({activity:q.rows});
});
app.post("/v1/restaurant/bikers",auth,roles("restaurant"),async(req:any,res)=>{
 const parsed=z.object({fullName:z.string().min(2).max(100),username:z.string().min(3).max(32).regex(/^[a-zA-Z0-9_.-]+$/),password:z.string().min(10).max(72),vehicleType:z.enum(["motorcycle","car","bicycle"]).default("motorcycle")}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 const restaurantId=await restaurantForOwner(req.user.sub); if(!restaurantId)return res.status(403).json({error:"restaurant_not_configured"});
 const c=await pool.connect();
 try{
  await c.query("begin");
  const hash=await bcrypt.hash(parsed.data.password,12);
  const u=await c.query("insert into users(username,password_hash,full_name,role) values($1,$2,$3,'biker') returning id,full_name,username,role",[parsed.data.username.toLowerCase(),hash,parsed.data.fullName]);
  await c.query("insert into biker_profiles(user_id,vehicle_type) values($1,$2)",[u.rows[0].id,parsed.data.vehicleType]);
  await c.query("insert into restaurant_bikers(restaurant_id,biker_user_id) values($1,$2)",[restaurantId,u.rows[0].id]);
  await c.query("commit"); res.status(201).json({biker:u.rows[0]});
 }catch(e:any){await c.query("rollback");res.status(409).json({error:e.code==="23505"?"username_already_registered":"biker_create_failed"});}finally{c.release();}
});
app.get("/v1/restaurant/bikers",auth,roles("restaurant"),async(req:any,res)=>{
 const restaurantId=await restaurantForOwner(req.user.sub); if(!restaurantId)return res.status(403).json({error:"restaurant_not_configured"});
 const q=await pool.query("select u.id,u.full_name,u.phone_e164,rb.active,p.photo_url,lp.latitude,lp.longitude,lp.speed_kmh,lp.movement_state,lp.recorded_at from restaurant_bikers rb join users u on u.id=rb.biker_user_id left join biker_profiles p on p.user_id=u.id left join live_biker_locations lp on lp.biker_user_id=u.id and lp.restaurant_id=rb.restaurant_id where rb.restaurant_id=$1 order by u.full_name",[restaurantId]);
 res.json({bikers:q.rows});
});
app.post("/v1/restaurant/shifts",auth,roles("restaurant"),async(req:any,res)=>{
 const parsed=z.object({bikerUserId:z.string().uuid(),startsAt:z.string().datetime({offset:true}),endsAt:z.string().datetime({offset:true}),durationDays:z.union([z.literal(1),z.literal(10),z.literal(15),z.literal(30)]).default(1)}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 const start=new Date(parsed.data.startsAt),end=new Date(parsed.data.endsAt),durationMs=end.getTime()-start.getTime();
 if(durationMs<=0||durationMs>24*60*60*1000)return res.status(400).json({error:"invalid_shift_range"});
 const restaurantId=await restaurantForOwner(req.user.sub);if(!restaurantId)return res.status(403).json({error:"restaurant_not_configured"});
 const owned=await pool.query("select 1 from restaurant_bikers where restaurant_id=$1 and biker_user_id=$2 and active=true",[restaurantId,parsed.data.bikerUserId]);
 if(!owned.rowCount)return res.status(404).json({error:"biker_not_found"});
 const days=parsed.data.durationDays;
 const client=await pool.connect();
 try{
  await client.query("begin");
  const scheduled=[];
  for(let day=0;day<days;day++){
   const s=new Date(start.getTime()+day*86400000),e=new Date(end.getTime()+day*86400000);
   const overlap=await client.query("select 1 from biker_shifts where biker_user_id=$1 and status not in ('ended','cancelled') and tstzrange(scheduled_start,scheduled_end,'[)') && tstzrange($2::timestamptz,$3::timestamptz,'[)')",[parsed.data.bikerUserId,s.toISOString(),e.toISOString()]);
   if(overlap.rowCount)throw Object.assign(new Error("shift_overlap"),{code:"shift_overlap",day});
   const q=await client.query("insert into biker_shifts(restaurant_id,biker_user_id,scheduled_start,scheduled_end,created_by) values($1,$2,$3,$4,$5) returning *",[restaurantId,parsed.data.bikerUserId,s.toISOString(),e.toISOString(),req.user.sub]);
   scheduled.push(q.rows[0]);
  }
  await client.query("commit");
  const name=await pool.query("select full_name from users where id=$1",[parsed.data.bikerUserId]);
  await notifyUser(parsed.data.bikerUserId,"تم إعداد جدول دوامك",`تم تحديد دوامك اليومي لمدة ${days} يوم. نتمنى لك يوماً موفقاً وإنجازاً رائعاً!`,{type:"shift_series_scheduled",count:String(days)});
  for(const shift of scheduled)io.to("user:"+parsed.data.bikerUserId).emit("shift:scheduled",shift);
  res.status(201).json({shifts:scheduled,count:scheduled.length,timezone:"Asia/Baghdad"});
 }catch(error:any){await client.query("rollback");if(error.code==="shift_overlap")return res.status(409).json({error:"shift_overlap",day:error.day});throw error;}finally{client.release();}
});
app.get("/v1/restaurant/shifts",auth,roles("restaurant"),async(req:any,res)=>{
 const restaurantId=await restaurantForOwner(req.user.sub); if(!restaurantId)return res.status(403).json({error:"restaurant_not_configured"});
 const q=await pool.query("select s.*,u.full_name as biker_name from biker_shifts s join users u on u.id=s.biker_user_id where s.restaurant_id=$1 order by s.scheduled_start desc limit 250",[restaurantId]);
 res.json({shifts:q.rows,timezone:"Asia/Baghdad"});
});
app.get("/v1/biker/shift",auth,roles("biker"),async(req:any,res)=>{
 const q=await pool.query("select s.*,r.name as restaurant_name from biker_shifts s join restaurants r on r.id=s.restaurant_id where s.biker_user_id=$1 and s.status not in ('ended','cancelled') order by s.scheduled_start limit 1",[req.user.sub]);
 res.json({shift:q.rows[0]??null,timezone:"Asia/Baghdad"});
});
app.post("/v1/biker/shifts/:id/start",auth,roles("biker"),async(req:any,res)=>{
 const q=await pool.query("update biker_shifts set status='active',actual_started_at=coalesce(actual_started_at,now()) where id=$1 and biker_user_id=$2 and status in ('scheduled','awaiting_start') and scheduled_start<=now() and scheduled_end>now() returning *",[req.params.id,req.user.sub]);
 if(!q.rowCount)return res.status(409).json({error:"shift_not_startable"});
 await pool.query("insert into biker_activity_log(restaurant_id,biker_user_id,event_type) values($1,$2,'shift_started')",[q.rows[0].restaurant_id,req.user.sub]);
 io.to("restaurant:"+q.rows[0].restaurant_id).emit("shift:started",q.rows[0]);
 res.json({shift:q.rows[0]});
});
app.post("/v1/biker/shifts/:id/end-request",auth,roles("biker"),async(req:any,res)=>{
 const parsed=z.object({note:z.string().max(300).optional()}).safeParse(req.body??{});if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 const c=await pool.connect();
 try{
  await c.query("begin");
  const s=await c.query("select * from biker_shifts where id=$1 and biker_user_id=$2 for update",[req.params.id,req.user.sub]);
  if(!s.rowCount||s.rows[0].status!=="active")throw new Error("shift_not_active");
  const existing=await c.query("select id from shift_end_requests where shift_id=$1 and status='pending'",[req.params.id]);
  if(existing.rowCount)throw new Error("request_already_pending");
  const r=await c.query("insert into shift_end_requests(shift_id,restaurant_id,biker_user_id,biker_note) values($1,$2,$3,$4) returning *",[req.params.id,s.rows[0].restaurant_id,req.user.sub,parsed.data.note??null]);
  await c.query("update biker_shifts set status='end_requested' where id=$1",[req.params.id]);
  await c.query("insert into biker_activity_log(restaurant_id,biker_user_id,event_type,details) values($1,$2,'shift_end_requested',jsonb_build_object('shift_id',$3))",[s.rows[0].restaurant_id,req.user.sub,req.params.id]);
  await c.query("commit");
  const owner=await pool.query("select owner_user_id from restaurants where id=$1",[s.rows[0].restaurant_id]);
  if(owner.rowCount)await notifyUser(owner.rows[0].owner_user_id,"طلب إنهاء شفت", "أرسل أحد السائقين طلباً لإنهاء شفته.",{type:"shift_end_request",requestId:r.rows[0].id,shiftId:req.params.id});
  io.to("restaurant:"+s.rows[0].restaurant_id).emit("shift:end_request",r.rows[0]);
  res.status(201).json({request:r.rows[0]});
 }catch(e:any){await c.query("rollback");res.status(409).json({error:e.message});}finally{c.release();}
});
app.get("/v1/restaurant/shift-end-requests",auth,roles("restaurant"),async(req:any,res)=>{
 const restaurantId=await restaurantForOwner(req.user.sub);if(!restaurantId)return res.status(403).json({error:"restaurant_not_configured"});
 const q=await pool.query("select er.*,u.full_name as biker_name,s.scheduled_start,s.scheduled_end from shift_end_requests er join users u on u.id=er.biker_user_id join biker_shifts s on s.id=er.shift_id where er.restaurant_id=$1 and er.status='pending' order by er.requested_at",[restaurantId]);
 res.json({requests:q.rows});
});
app.post("/v1/restaurant/shift-end-requests/:id/decision",auth,roles("restaurant"),async(req:any,res)=>{
 const parsed=z.object({decision:z.enum(["approve","reject"]),note:z.string().max(300).optional()}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 const restaurantId=await restaurantForOwner(req.user.sub);if(!restaurantId)return res.status(403).json({error:"restaurant_not_configured"});
 const c=await pool.connect();
 try{
  await c.query("begin");
  const q=await c.query("select er.*,s.id as sid from shift_end_requests er join biker_shifts s on s.id=er.shift_id where er.id=$1 and er.restaurant_id=$2 and er.status='pending' for update",[req.params.id,restaurantId]);
  if(!q.rowCount)throw new Error("request_not_found");
  const status=parsed.data.decision==="approve"?"approved":"rejected";
  await c.query("update shift_end_requests set status=$2,manager_note=$3,decided_at=now(),decided_by=$4 where id=$1",[req.params.id,status,parsed.data.note??null,req.user.sub]);
  const shiftStatus=status==="approved"?"ended":"active";
  const ended=await c.query("update biker_shifts set status=$2,actual_ended_at=case when $2='ended' then now() else actual_ended_at end where id=$1 returning *",[q.rows[0].sid,shiftStatus]);
  if(status==="approved")await c.query("delete from live_biker_locations where biker_user_id=$1",[q.rows[0].biker_user_id]);
  await c.query("commit");
  await pool.query("insert into biker_activity_log(restaurant_id,biker_user_id,actor_user_id,event_type,details) values($1,$2,$3,'shift_end_decision',jsonb_build_object('decision',$4,'shift_id',$5))",[restaurantId,q.rows[0].biker_user_id,req.user.sub,status,q.rows[0].sid]);
  await notifyUser(q.rows[0].biker_user_id,status==="approved"?"تمت الموافقة على إنهاء الشفت":"تم رفض طلب إنهاء الشفت",parsed.data.note??(status==="approved"?"انتهى الشفت.":"يرجى الاستمرار في الشفت."),{type:"shift_end_decision",decision:status,shiftId:q.rows[0].sid});
  io.to("user:"+q.rows[0].biker_user_id).emit("shift:end_decision",{decision:status,shift:ended.rows[0],note:parsed.data.note??null});
  res.json({decision:status,shift:ended.rows[0]});
 }catch(e:any){await c.query("rollback");res.status(409).json({error:e.message});}finally{c.release();}
});
app.post("/v1/biker/location",auth,roles("biker"),async(req:any,res)=>{
 const parsed=z.object({latitude:z.number().min(-90).max(90),longitude:z.number().min(-180).max(180),speedKmh:z.number().min(0).max(300).optional(),heading:z.number().min(0).max(360).optional(),accuracyM:z.number().min(0).max(10000).optional()}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 const shift=await pool.query("select s.id,s.restaurant_id,u.full_name from biker_shifts s join users u on u.id=s.biker_user_id where s.biker_user_id=$1 and s.status in ('active','end_requested') order by s.actual_started_at desc limit 1",[req.user.sub]);
 if(!shift.rowCount)return res.status(403).json({error:"no_active_shift"});
 const d=parsed.data;
 const state=d.speedKmh==null?"unknown":d.speedKmh<2.5?"stopped":"moving";
 const q=await pool.query(`
  insert into live_biker_locations(biker_user_id,restaurant_id,shift_id,latitude,longitude,speed_kmh,heading,accuracy_m,movement_state,traffic_state,slow_since,recorded_at)
  values($1::uuid,$2::uuid,$3::uuid,$4::numeric,$5::numeric,$6::numeric,$7::numeric,$8::numeric,$9::text,
   CASE WHEN $6::numeric IS NULL THEN 'unknown' WHEN $6::numeric < 2.5 THEN 'stopped' WHEN $6::numeric < 12 THEN 'slow' ELSE 'moving' END,
   CASE WHEN $6::numeric BETWEEN 2.5 AND 12 THEN now() ELSE NULL END,now())
  on conflict(biker_user_id) do update set
   restaurant_id=excluded.restaurant_id,shift_id=excluded.shift_id,latitude=excluded.latitude,longitude=excluded.longitude,
   speed_kmh=excluded.speed_kmh,heading=excluded.heading,accuracy_m=excluded.accuracy_m,movement_state=excluded.movement_state,
   slow_since=CASE WHEN excluded.speed_kmh BETWEEN 2.5 AND 12 THEN COALESCE(live_biker_locations.slow_since,now()) ELSE NULL END,
   traffic_state=CASE
    WHEN excluded.speed_kmh IS NULL THEN 'unknown'
    WHEN excluded.speed_kmh < 2.5 THEN 'stopped'
    WHEN excluded.speed_kmh < 12 THEN CASE WHEN COALESCE(live_biker_locations.slow_since,now())<=now()-interval '45 seconds' THEN 'congested' ELSE 'slow' END
    ELSE 'moving' END,
   recorded_at=now()
  returning *`,
 [req.user.sub,shift.rows[0].restaurant_id,shift.rows[0].id,d.latitude,d.longitude,d.speedKmh??null,d.heading??null,d.accuracyM??null,state]);
 await ensureBikerHistoryTable();
 await pool.query("insert into biker_location_history(restaurant_id,biker_user_id,shift_id,latitude,longitude,speed_kmh,accuracy_m,movement_state,recorded_at) values($1,$2,$3,$4,$5,$6,$7,$8,now())",[shift.rows[0].restaurant_id,req.user.sub,shift.rows[0].id,d.latitude,d.longitude,d.speedKmh??null,d.accuracyM??null,state]);
 await pool.query(`insert into biker_connectivity_status(biker_user_id,restaurant_id,shift_id,last_seen_at,gps_enabled,internet_state,last_gps_at,last_state,updated_at)
 values($1,$2,$3,now(),true,'online',now(),'online',now())
 on conflict(biker_user_id) do update set restaurant_id=excluded.restaurant_id,shift_id=excluded.shift_id,last_seen_at=now(),gps_enabled=true,internet_state='online',last_gps_at=now(),last_state=CASE WHEN biker_connectivity_status.last_state='gps_off' THEN 'gps_restored' ELSE 'online' END,updated_at=now()`,
 [req.user.sub,shift.rows[0].restaurant_id,shift.rows[0].id]);
 const location={...q.rows[0],biker_name:shift.rows[0].full_name,full_name:shift.rows[0].full_name};
 io.to("restaurant:"+shift.rows[0].restaurant_id).emit("biker:location",location);
 res.json({location});
});
let bikerHistoryTableReady:Promise<void>|null=null;
async function ensureBikerHistoryTable(){
 if(!bikerHistoryTableReady)bikerHistoryTableReady=pool.query(`
  CREATE TABLE IF NOT EXISTS biker_location_history(
   id bigserial PRIMARY KEY,
   restaurant_id uuid NOT NULL REFERENCES restaurants(id) ON DELETE CASCADE,
   biker_user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
   shift_id uuid NOT NULL REFERENCES biker_shifts(id) ON DELETE CASCADE,
   latitude numeric(10,7) NOT NULL CHECK(latitude BETWEEN -90 AND 90),
   longitude numeric(10,7) NOT NULL CHECK(longitude BETWEEN -180 AND 180),
   speed_kmh numeric(6,2),accuracy_m numeric(7,2),
   movement_state text NOT NULL DEFAULT 'unknown',
   recorded_at timestamptz NOT NULL DEFAULT now()
  );
  CREATE INDEX IF NOT EXISTS biker_location_history_driver_time_idx ON biker_location_history(restaurant_id,biker_user_id,recorded_at DESC);
 `).then(()=>undefined).catch((e)=>{bikerHistoryTableReady=null;throw e;});
 await bikerHistoryTableReady;
}
app.get("/v1/restaurant/bikers/:bikerId/route-history",auth,roles("restaurant"),async(req:any,res)=>{
 await ensureBikerHistoryTable();
 const restaurantId=await restaurantForOwner(req.user.sub);
 if(!restaurantId)return res.status(403).json({error:"restaurant_not_configured"});
 const owned=await pool.query("select 1 from restaurant_bikers where restaurant_id=$1 and biker_user_id=$2 and active=true",[restaurantId,req.params.bikerId]);
 if(!owned.rowCount)return res.status(404).json({error:"biker_not_found"});
 const parsed=z.object({from:z.string().datetime({offset:true}),to:z.string().datetime({offset:true})}).safeParse(req.query);
 if(!parsed.success)return res.status(400).json({error:"invalid_date_range"});
 const from=new Date(parsed.data.from),to=new Date(parsed.data.to);
 if(to<=from||to.getTime()-from.getTime()>31*24*60*60*1000)return res.status(400).json({error:"date_range_must_be_within_31_days"});
 const q=await pool.query("select latitude,longitude,speed_kmh,accuracy_m,movement_state,recorded_at from biker_location_history where restaurant_id=$1 and biker_user_id=$2 and recorded_at >= $3 and recorded_at <= $4 order by recorded_at asc limit 20000",[restaurantId,req.params.bikerId,from.toISOString(),to.toISOString()]);
 await ensureConnectivityTable();
 const gpsOff=await pool.query(`select a.detected_at,a.title,l.latitude,l.longitude from biker_connectivity_alerts a left join lateral (select h.latitude,h.longitude from biker_location_history h where h.restaurant_id=a.restaurant_id and h.biker_user_id=a.biker_user_id and h.recorded_at<=a.detected_at order by h.recorded_at desc limit 1) l on true where a.restaurant_id=$1 and a.biker_user_id=$2 and a.state='gps_off' and a.detected_at >= $3 and a.detected_at <= $4 order by a.detected_at asc limit 200`,[restaurantId,req.params.bikerId,from.toISOString(),to.toISOString()]);
 const pts=q.rows; let distanceKm=0,stops=0,stopStarted:any=null,stopLat:any=null,stopLon:any=null; const stopDetails:any[]=[];
 const rad=(v:number)=>v*Math.PI/180;
 const dist=(a:any,b:any)=>{const dLat=rad(Number(b.latitude)-Number(a.latitude)),dLon=rad(Number(b.longitude)-Number(a.longitude));const x=Math.sin(dLat/2)**2+Math.cos(rad(Number(a.latitude)))*Math.cos(rad(Number(b.latitude)))*Math.sin(dLon/2)**2;return 6371*2*Math.atan2(Math.sqrt(x),Math.sqrt(1-x));};
 for(let i=0;i<pts.length;i++){
  if(i>0){const d=dist(pts[i-1],pts[i]);if(d<1)distanceKm+=d;}
  const stopped=pts[i].movement_state==="stopped"||(pts[i].speed_kmh!=null&&Number(pts[i].speed_kmh)<2.5);
  if(stopped&&stopStarted==null){stopStarted=pts[i].recorded_at;stopLat=pts[i].latitude;stopLon=pts[i].longitude;}
  if((!stopped||i===pts.length-1)&&stopStarted!=null){const end=stopped?pts[i].recorded_at:pts[i-1].recorded_at;const durationMinutes=(new Date(end).getTime()-new Date(stopStarted).getTime())/60000;if(durationMinutes>=3){stops++;stopDetails.push({latitude:stopLat,longitude:stopLon,startedAt:stopStarted,endedAt:end,durationMinutes:Number(durationMinutes.toFixed(1))});}stopStarted=null;stopLat=null;stopLon=null;}
 }
 res.json({points:pts,distanceKm:Number(distanceKm.toFixed(2)),stops,stopDetails,gpsOffEvents:gpsOff.rows.map((row:any)=>({detectedAt:row.detected_at,title:row.title,latitude:row.latitude,longitude:row.longitude})),pointCount:pts.length,from:from.toISOString(),to:to.toISOString(),retention:"available_since_feature_activation"});
});
app.post("/v1/restaurant/bikers/:bikerId/alerts",auth,roles("restaurant"),async(req:any,res)=>{
 const parsed=z.object({type:z.enum(["delay","slow_speed","stopped","weather","safety","general"]),title:z.string().min(2).max(100),message:z.string().min(3).max(500),severity:z.enum(["info","warning","urgent"]).default("warning")}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 const restaurantId=await restaurantForOwner(req.user.sub);if(!restaurantId)return res.status(403).json({error:"restaurant_not_configured"});
 const target=await pool.query("select u.id,u.full_name from restaurant_bikers rb join users u on u.id=rb.biker_user_id where rb.restaurant_id=$1 and rb.biker_user_id=$2 and rb.active=true",[restaurantId,req.params.bikerId]);
 if(!target.rowCount)return res.status(404).json({error:"biker_not_found_in_restaurant"});
 const d=parsed.data;
 const q=await pool.query("insert into biker_alerts(restaurant_id,biker_user_id,created_by,type,title,message,severity) values($1,$2,$3,$4,$5,$6,$7) returning *",[restaurantId,req.params.bikerId,req.user.sub,d.type,d.title,d.message,d.severity]);
 await pool.query("insert into biker_activity_log(restaurant_id,biker_user_id,actor_user_id,event_type,details) values($1,$2,$3,'alert_sent',jsonb_build_object('title',$4,'severity',$5))",[restaurantId,req.params.bikerId,req.user.sub,d.title,d.severity]);
 const alert=q.rows[0];
 io.to("user:"+req.params.bikerId).emit("biker:alert",alert);
 const push=await notifyUser(req.params.bikerId,d.title,d.message,{type:"biker_alert",alertId:String(alert.id),severity:d.severity});
 res.status(201).json({alert,push});
});
app.get("/v1/biker/alerts",auth,roles("biker"),async(req:any,res)=>{
 const q=await pool.query("select id,type,title,message,severity,created_at,acknowledged_at from biker_alerts where biker_user_id=$1 order by created_at desc limit 50",[req.user.sub]);
 res.json({alerts:q.rows});
});
app.post("/v1/biker/alerts/:id/acknowledge",auth,roles("biker"),async(req:any,res)=>{
 const q=await pool.query("update biker_alerts set acknowledged_at=now() where id=$1 and biker_user_id=$2 returning id,acknowledged_at",[req.params.id,req.user.sub]);
 if(!q.rowCount)return res.status(404).json({error:"alert_not_found"});
 res.json({acknowledged:true,alert:q.rows[0]});
});
app.post("/v1/restaurant/weather/notify",auth,roles("restaurant"),async(req:any,res)=>{
 const restaurantId=await restaurantForOwner(req.user.sub);if(!restaurantId)return res.status(403).json({error:"restaurant_not_configured"});
 const r=await pool.query("select latitude,longitude,name from restaurants where id=$1 and active=true",[restaurantId]);
 if(!r.rowCount||r.rows[0].latitude==null||r.rows[0].longitude==null)return res.status(409).json({error:"restaurant_location_required"});
 try{
  const lat=Number(r.rows[0].latitude),lon=Number(r.rows[0].longitude);
  const url="https://api.open-meteo.com/v1/forecast?latitude="+encodeURIComponent(lat)+"&longitude="+encodeURIComponent(lon)+"&current=precipitation,rain,showers,weather_code&hourly=precipitation_probability&forecast_days=1&timezone=Asia%2FBaghdad";
  const response=await fetch(url,{signal:AbortSignal.timeout(8000)});if(!response.ok)throw new Error("weather_provider_unavailable");
  const weather:any=await response.json();if(!weather.current||!weather.hourly)throw new Error("weather_data_unavailable");
  const currentRain=Number(weather.current.precipitation??0)>0||Number(weather.current.rain??0)>0||Number(weather.current.showers??0)>0;
  const nextHours=(weather.hourly.precipitation_probability??[]).slice(0,6).map((v:any)=>Number(v??0));
  const maxProbability=nextHours.length?Math.max(...nextHours):0;
  if(!currentRain&&maxProbability<70)return res.json({sent:0,reason:"no_rain_expected",source:"Open-Meteo",observedAt:weather.current.time,maxProbability});
  const message=currentRain?"أمطار مرصودة حالياً قرب المطعم. يرجى القيادة بحذر وترك مسافة أمان.":"احتمال هطول أمطار خلال الساعات الست القادمة: "+maxProbability+"%. يرجى الاستعداد والقيادة بحذر.";
  const bikers=await pool.query("select biker_user_id from restaurant_bikers where restaurant_id=$1 and active=true",[restaurantId]);
  let sent=0,skipped=0;
  for(const b of bikers.rows){
   const recent=await pool.query("select 1 from biker_alerts where restaurant_id=$1 and biker_user_id=$2 and type='weather' and created_at>now()-interval '3 hours' limit 1",[restaurantId,b.biker_user_id]);
   if(recent.rowCount){skipped++;continue;}
   const title=currentRain?"تنبيه طقس: أمطار حالية":"تنبيه طقس: أمطار متوقعة";
   const inserted=await pool.query("insert into biker_alerts(restaurant_id,biker_user_id,created_by,type,title,message,severity) values($1,$2,$3,'weather',$4,$5,'warning') returning *",[restaurantId,b.biker_user_id,req.user.sub,title,message]);
   io.to("user:"+b.biker_user_id).emit("biker:alert",inserted.rows[0]);
   await notifyUser(b.biker_user_id,title,message,{type:"biker_alert",alertId:String(inserted.rows[0].id),severity:"warning"});
   sent++;
  }
  return res.json({sent,skipped,source:"Open-Meteo",observedAt:weather.current.time,maxProbability,currentRain});
 }catch(error){console.error("Automatic weather alert failed",error);return res.status(502).json({error:"weather_provider_unavailable"});}
});
app.get("/v1/restaurant/weather",auth,roles("restaurant"),async(req:any,res)=>{
 const restaurantId=await restaurantForOwner(req.user.sub);if(!restaurantId)return res.status(403).json({error:"restaurant_not_configured"});
 const r=await pool.query("select latitude,longitude,name from restaurants where id=$1 and active=true",[restaurantId]);
 if(!r.rowCount||r.rows[0].latitude==null||r.rows[0].longitude==null)return res.status(409).json({error:"restaurant_location_required"});
 try{
  const lat=Number(r.rows[0].latitude),lon=Number(r.rows[0].longitude);
  const url="https://api.open-meteo.com/v1/forecast?latitude="+encodeURIComponent(lat)+"&longitude="+encodeURIComponent(lon)+"&current=precipitation,rain,showers,weather_code,wind_speed_10m&hourly=precipitation_probability&forecast_days=1&timezone=Asia%2FBaghdad";
  const response=await fetch(url,{signal:AbortSignal.timeout(8000)});
  if(!response.ok)throw new Error("weather_provider_unavailable");
  const data:any=await response.json();
  if(!data.current||!data.current.time)throw new Error("weather_data_unavailable");
  return res.json({source:"Open-Meteo",restaurantName:r.rows[0].name,latitude:lat,longitude:lon,observedAt:data.current.time,current:data.current,hourly:data.hourly?{time:data.hourly.time.slice(0,8),precipitation_probability:data.hourly.precipitation_probability.slice(0,8)}:null});
 }catch(error){console.error("Weather provider request failed",error);return res.status(502).json({error:"weather_provider_unavailable"});}
});
app.get("/v1/restaurant/alerts",auth,roles("restaurant"),async(req:any,res)=>{
 const restaurantId=await restaurantForOwner(req.user.sub);if(!restaurantId)return res.status(403).json({error:"restaurant_not_configured"});
 const q=await pool.query("select a.*,u.full_name as biker_name from biker_alerts a join users u on u.id=a.biker_user_id where a.restaurant_id=$1 order by a.created_at desc limit 100",[restaurantId]);
 res.json({alerts:q.rows});
});
app.get("/v1/restaurant/bikers/:bikerId/documents",auth,roles("restaurant"),async(req:any,res)=>{
 const restaurantId=await restaurantForOwner(req.user.sub);if(!restaurantId)return res.status(403).json({error:"restaurant_not_configured"});
 const owned=await pool.query("select 1 from restaurant_bikers where restaurant_id=$1 and biker_user_id=$2 and active=true",[restaurantId,req.params.bikerId]);
 if(!owned.rowCount)return res.status(404).json({error:"biker_not_found"});
 const q=await pool.query("select id,document_type,storage_path,card_number,created_at from employee_documents where restaurant_id=$1 and biker_user_id=$2 order by document_type",[restaurantId,req.params.bikerId]);
 res.json({documents:q.rows});
});
app.post("/v1/restaurant/bikers/:bikerId/documents",auth,roles("restaurant"),async(req:any,res)=>{
 const parsed=z.object({documentType:z.enum(["national_front","national_back","residence_front","residence_back"]),storagePath:z.string().min(1).max(500),cardNumber:z.string().max(100).optional().nullable()}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 const restaurantId=await restaurantForOwner(req.user.sub);if(!restaurantId)return res.status(403).json({error:"restaurant_not_configured"});
 const owned=await pool.query("select 1 from restaurant_bikers where restaurant_id=$1 and biker_user_id=$2 and active=true",[restaurantId,req.params.bikerId]);
 if(!owned.rowCount)return res.status(404).json({error:"biker_not_found"});
 const expectedPrefix="employee-documents/"+restaurantId+"/"+req.params.bikerId+"/"+parsed.data.documentType+"-";
 if(!parsed.data.storagePath.startsWith(expectedPrefix))return res.status(400).json({error:"invalid_document_path"});
 const q=await pool.query("insert into employee_documents(restaurant_id,biker_user_id,document_type,storage_path,card_number,uploaded_by) values($1,$2,$3,$4,$5,$6) on conflict(biker_user_id,document_type) do update set storage_path=excluded.storage_path,card_number=coalesce(excluded.card_number,employee_documents.card_number),uploaded_by=excluded.uploaded_by,created_at=now() returning id,document_type,storage_path,card_number,created_at",[restaurantId,req.params.bikerId,parsed.data.documentType,parsed.data.storagePath,parsed.data.cardNumber?.trim()||null,req.user.sub]);
 res.status(201).json({document:q.rows[0]});
});
app.get("/v1/biker/documents",auth,roles("biker"),async(req:any,res)=>{
 const q=await pool.query("select id,document_type,storage_path,created_at from employee_documents where biker_user_id=$1 order by document_type",[req.user.sub]);
 res.json({documents:q.rows});
});
let connectivityTableReady:Promise<void>|null=null;
async function ensureConnectivityTable(){
 if(!connectivityTableReady)connectivityTableReady=pool.query(`
 CREATE TABLE IF NOT EXISTS biker_connectivity_status(
  biker_user_id uuid PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
  restaurant_id uuid NOT NULL REFERENCES restaurants(id) ON DELETE CASCADE,
  shift_id uuid NOT NULL REFERENCES biker_shifts(id) ON DELETE CASCADE,
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  gps_enabled boolean NOT NULL DEFAULT true,
  internet_state text NOT NULL DEFAULT 'online',
  last_gps_at timestamptz,
  last_state text NOT NULL DEFAULT 'online',
  last_alerted_state text,
  updated_at timestamptz NOT NULL DEFAULT now()
 );
 CREATE TABLE IF NOT EXISTS biker_connectivity_alerts(
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id uuid NOT NULL REFERENCES restaurants(id) ON DELETE CASCADE,
  biker_user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  state text NOT NULL CHECK(state IN ('gps_off','internet_lost','back_online','gps_restored')),
  title text NOT NULL,message text NOT NULL,
  detected_at timestamptz NOT NULL DEFAULT now(),
  resolved_at timestamptz,
  notified_at timestamptz
 );
 CREATE INDEX IF NOT EXISTS biker_connectivity_alerts_restaurant_time_idx ON biker_connectivity_alerts(restaurant_id,detected_at DESC);
 `).then(()=>undefined).catch(e=>{connectivityTableReady=null;throw e;});
 await connectivityTableReady;
}
app.post("/v1/biker/connectivity",auth,roles("biker"),async(req:any,res)=>{
 const parsed=z.object({gpsEnabled:z.boolean()}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 await ensureConnectivityTable();
 const shift=await pool.query("select s.id,s.restaurant_id,u.full_name from biker_shifts s join users u on u.id=s.biker_user_id where s.biker_user_id=$1 and s.status in ('active','end_requested') order by s.actual_started_at desc limit 1",[req.user.sub]);
 if(!shift.rowCount)return res.status(409).json({error:"no_active_shift"});
 const previous=await pool.query("select gps_enabled,last_state from biker_connectivity_status where biker_user_id=$1",[req.user.sub]);
 const wasGpsEnabled=previous.rowCount?previous.rows[0].gps_enabled!==false:true;
 const gpsDisabledNow=!parsed.data.gpsEnabled&&wasGpsEnabled;
 const gpsRestoredNow=parsed.data.gpsEnabled&&previous.rowCount&&previous.rows[0].last_state==='gps_off';
 await pool.query(`insert into biker_connectivity_status(biker_user_id,restaurant_id,shift_id,last_seen_at,gps_enabled,internet_state,last_gps_at,last_state,updated_at)
 values($1,$2,$3,now(),$4,'online',CASE WHEN $4 THEN now() ELSE null END,CASE WHEN $4 THEN 'online' ELSE 'gps_off' END,now())
 on conflict(biker_user_id) do update set restaurant_id=excluded.restaurant_id,shift_id=excluded.shift_id,last_seen_at=now(),gps_enabled=excluded.gps_enabled,internet_state='online',last_gps_at=CASE WHEN excluded.gps_enabled THEN now() ELSE biker_connectivity_status.last_gps_at END,last_state=CASE WHEN excluded.gps_enabled THEN 'online' ELSE 'gps_off' END,updated_at=now()`,
 [req.user.sub,shift.rows[0].restaurant_id,shift.rows[0].id,parsed.data.gpsEnabled]);
 if(gpsDisabledNow){
  const title="تم إيقاف GPS للمندوب";
  const message=`المندوب ${shift.rows[0].full_name} أوقف خدمة GPS أثناء الشفت.`;
  const alert=await pool.query("insert into biker_connectivity_alerts(restaurant_id,biker_user_id,state,title,message) values($1,$2,'gps_off',$3,$4) returning *",[shift.rows[0].restaurant_id,req.user.sub,title,message]);
  const owner=await pool.query("select owner_user_id from restaurants where id=$1",[shift.rows[0].restaurant_id]);
  io.to("restaurant:"+shift.rows[0].restaurant_id).emit("biker:connectivity",alert.rows[0]);
  if(owner.rowCount){
   io.to("user:"+owner.rows[0].owner_user_id).emit("biker:connectivity",alert.rows[0]);
   const push=await notifyUser(owner.rows[0].owner_user_id,title,message,{type:"biker_connectivity",alertId:String(alert.rows[0].id),state:"gps_off",bikerId:req.user.sub});
   return res.json({ok:true,alert:alert.rows[0],push});
  }
 }
 if(gpsRestoredNow){
  const title="تمت استعادة GPS للمندوب";
  const message=`عاد GPS للعمل لدى المندوب ${shift.rows[0].full_name}.`;
  const alert=await pool.query("insert into biker_connectivity_alerts(restaurant_id,biker_user_id,state,title,message,resolved_at) values($1,$2,'gps_restored',$3,$4,now()) returning *",[shift.rows[0].restaurant_id,req.user.sub,title,message]);
  const owner=await pool.query("select owner_user_id from restaurants where id=$1",[shift.rows[0].restaurant_id]);
  io.to("restaurant:"+shift.rows[0].restaurant_id).emit("biker:connectivity",alert.rows[0]);
  if(owner.rowCount){
   io.to("user:"+owner.rows[0].owner_user_id).emit("biker:connectivity",alert.rows[0]);
   await notifyUser(owner.rows[0].owner_user_id,title,message,{type:"biker_connectivity",alertId:String(alert.rows[0].id),state:"gps_restored",bikerId:req.user.sub});
  }
 }
 res.json({ok:true});
});
app.get("/v1/restaurant/connectivity-alerts",auth,roles("restaurant"),async(req:any,res)=>{
 const restaurantId=await restaurantForOwner(req.user.sub);if(!restaurantId)return res.status(403).json({error:"restaurant_not_configured"});
 await ensureConnectivityTable();
 const q=await pool.query("select a.*,u.full_name as biker_name from biker_connectivity_alerts a join users u on u.id=a.biker_user_id where a.restaurant_id=$1 order by a.detected_at desc limit 100",[restaurantId]);
 res.json({alerts:q.rows});
});
app.get("/v1/restaurant/live-locations",auth,roles("restaurant"),async(req:any,res)=>{
 const restaurantId=await restaurantForOwner(req.user.sub);if(!restaurantId)return res.status(403).json({error:"restaurant_not_configured"});
 const q=await pool.query("select l.*,u.full_name as biker_name,p.photo_url from live_biker_locations l join users u on u.id=l.biker_user_id left join biker_profiles p on p.user_id=u.id join biker_shifts s on s.id=l.shift_id where l.restaurant_id=$1 and s.status in ('active','end_requested') order by l.recorded_at desc",[restaurantId]);
 res.json({locations:q.rows});
});

io.use((socket,next)=>{try{const token=socket.handshake.auth?.token;if(!token)return next(new Error("unauthorized"));socket.data.user=jwt.verify(token,secret) as unknown as Claims;next();}catch{return next(new Error("unauthorized"));}});
io.on("connection",async(socket)=>{
 const u=socket.data.user as Claims;
 socket.join(`user:${u.sub}`);
 if(u.restaurantId)socket.join(`restaurant:${u.restaurantId}`);
 const orderId=socket.handshake.auth?.orderId;
 if(typeof orderId==="string")socket.join(`order:${orderId}`);
 try{
  let q;
  if(u.role==="admin")q=await pool.query("select id from chat_conversations where active=true");
  else if(u.role==="restaurant")q=await pool.query("select c.id from chat_conversations c join restaurants r on r.id=c.restaurant_id where r.owner_user_id=$1 and r.active=true and c.active=true",[u.sub]);
  else if(u.role==="biker")q=await pool.query("select id from chat_conversations where biker_user_id=$1 and restaurant_id=$2 and active=true",[u.sub,u.restaurantId??null]);
  else q={rows:[]};
  for(const row of q.rows)socket.join(`chat:${row.id}`);
 }catch(error){console.error("Chat socket room authorization failed",error);}
});

// Promote due scheduled shifts and notify the assigned courier using Baghdad wall-clock schedules
// represented as absolute timestamptz instants in PostgreSQL.
setInterval(async()=>{
 try{
  await ensureConnectivityTable();
  const offline=await pool.query(`select cs.*,u.full_name from biker_connectivity_status cs join users u on u.id=cs.biker_user_id join biker_shifts s on s.id=cs.shift_id where s.status in ('active','end_requested') and cs.last_seen_at<now()-interval '2 minutes' and cs.last_state<>'internet_lost'`);
  for(const d of offline.rows){
   await pool.query("update biker_connectivity_status set last_state='internet_lost',last_alerted_state='internet_lost',updated_at=now() where biker_user_id=$1",[d.biker_user_id]);
   const a=await pool.query("insert into biker_connectivity_alerts(restaurant_id,biker_user_id,state,title,message) values($1,$2,'internet_lost',$3,$4) returning id",[d.restaurant_id,d.biker_user_id,'انقطع اتصال المندوب بالإنترنت',`المندوب ${d.full_name} لم يصل منه تحديث منذ أكثر من دقيقتين. آخر اتصال: ${new Date(d.last_seen_at).toLocaleString('ar-IQ',{timeZone:'Asia/Baghdad'})}`]);
   const owner=await pool.query("select owner_user_id from restaurants where id=$1",[d.restaurant_id]);
   if(owner.rowCount)await notifyUser(owner.rows[0].owner_user_id,'انقطاع الإنترنت عن مندوب',`المندوب ${d.full_name} منقطع منذ أكثر من دقيقتين.`,{type:'biker_connectivity',alertId:a.rows[0].id,state:'internet_lost',bikerId:d.biker_user_id});
  }
  const gpsOff=await pool.query(`select cs.*,u.full_name from biker_connectivity_status cs join users u on u.id=cs.biker_user_id join biker_shifts s on s.id=cs.shift_id where s.status in ('active','end_requested') and cs.gps_enabled=false and cs.last_seen_at>now()-interval '2 minutes' and cs.last_state<>'gps_off'`);
  for(const d of gpsOff.rows){
   await pool.query("update biker_connectivity_status set last_state='gps_off',last_alerted_state='gps_off',updated_at=now() where biker_user_id=$1",[d.biker_user_id]);
   const a=await pool.query("insert into biker_connectivity_alerts(restaurant_id,biker_user_id,state,title,message) values($1,$2,'gps_off',$3,$4) returning id",[d.restaurant_id,d.biker_user_id,'تم إيقاف GPS',`المندوب ${d.full_name} أوقف خدمة الموقع أثناء الشفت.`]);
   const owner=await pool.query("select owner_user_id from restaurants where id=$1",[d.restaurant_id]);
   if(owner.rowCount)await notifyUser(owner.rows[0].owner_user_id,'تم إيقاف GPS للمندوب',`المندوب ${d.full_name} أوقف خدمة GPS.`,{type:'biker_connectivity',alertId:a.rows[0].id,state:'gps_off',bikerId:d.biker_user_id});
  }
  const expired=await pool.query("update biker_shifts set status='ended',actual_ended_at=coalesce(actual_ended_at,scheduled_end) where status in ('scheduled','awaiting_start','active','end_requested') and scheduled_end<=now() returning id,biker_user_id");
  for(const shift of expired.rows){await pool.query("delete from live_biker_locations where biker_user_id=$1",[shift.biker_user_id]);await pool.query("update shift_end_requests set status='rejected',manager_note='انتهى وقت الشفت المجدول تلقائياً',decided_at=now() where shift_id=$1 and status='pending'",[shift.id]);io.to(`user:${shift.biker_user_id}`).emit('shift:expired',{shiftId:shift.id});}
  const due=await pool.query("update biker_shifts set status='awaiting_start' where status='scheduled' and scheduled_start<=now() and scheduled_end>now() returning id,biker_user_id");
  for(const shift of due.rows){
   await notifyUser(shift.biker_user_id,"صباح النشاط! حان وقت انطلاقتك 🌟","نتمنى لك شفتاً موفقاً وآمناً. ابدأ يومك بابتسامة، وقدّم أفضل ما لديك. بالتوفيق يا بطل!",{type:"shift_started_time",shiftId:shift.id});
   io.to(`user:${shift.biker_user_id}`).emit("shift:due",{shiftId:shift.id});
  }
 }catch(error){console.error("Shift start notifier failed",error);}
},30000);

app.post("/v1/auth/register-customer",async(req:any,res)=>{
 const parsed=z.object({fullName:z.string().min(2).max(100),phone:z.string().regex(/^\\+?[0-9]{8,15}$/),password:z.string().min(10).max(72)}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 try{
  const hash=await bcrypt.hash(parsed.data.password,12);
  const u=await pool.query("insert into users(phone_e164,password_hash,full_name,role) values($1,$2,$3,'customer') returning id,full_name,role",[parsed.data.phone,hash,parsed.data.fullName]);
  const token=jwt.sign({sub:u.rows[0].id,role:"customer"},secret,{expiresIn:"7d"});
  res.status(201).json({user:u.rows[0],token,tokenType:"Bearer"});
 }catch(e:any){res.status(409).json({error:e.code==="23505"?"account_exists":"registration_failed"});}
});
app.get("/v1/auth/session",auth,roles("admin","restaurant","biker"),async(req:any,res)=>{
 const q=await pool.query("select id,full_name,role,active from users where id=$1",[req.user.sub]);
 if(!q.rowCount||!q.rows[0].active)return res.status(401).json({error:"session_invalid"});
 const u=q.rows[0];let restaurantId=req.user.restaurantId??null;
 if(u.role==="restaurant"){const r=await pool.query("select id from restaurants where owner_user_id=$1 and active=true limit 1",[u.id]);if(!r.rowCount)return res.status(403).json({error:"restaurant_not_configured"});restaurantId=r.rows[0].id;}
 if(u.role==="biker"){const r=await pool.query("select restaurant_id from restaurant_bikers where biker_user_id=$1 and active=true limit 1",[u.id]);if(!r.rowCount)return res.status(403).json({error:"biker_not_assigned"});restaurantId=r.rows[0].restaurant_id;}
 res.json({user:{id:u.id,fullName:u.full_name,role:u.role,restaurantId}});
});
app.post("/v1/auth/change-password",auth,roles("admin","restaurant","biker"),async(req:any,res)=>{
 const parsed=z.object({oldPassword:z.string().min(1).max(72),newPassword:z.string().min(12).max(72),confirmPassword:z.string().min(12).max(72)}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 if(parsed.data.newPassword!==parsed.data.confirmPassword)return res.status(400).json({error:"password_confirmation_mismatch"});
 if(parsed.data.oldPassword===parsed.data.newPassword)return res.status(400).json({error:"password_must_be_different"});
 const q=await pool.query("select password_hash from users where id=$1 and active=true",[req.user.sub]);
 if(!q.rowCount||!q.rows[0].password_hash||!(await bcrypt.compare(parsed.data.oldPassword,q.rows[0].password_hash)))return res.status(401).json({error:"old_password_incorrect"});
 const hash=await bcrypt.hash(parsed.data.newPassword,12);
 await pool.query("update users set password_hash=$2 where id=$1",[req.user.sub,hash]);
 res.json({changed:true});
});
app.post("/v1/auth/refresh",async(req:any,res)=>{
 const parsed=z.object({refreshToken:z.string().min(32).max(200)}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 const hash=createHash("sha256").update(parsed.data.refreshToken).digest("hex");
 const q=await pool.query("select s.id,u.id as user_id,u.full_name,u.role from auth_sessions s join users u on u.id=s.user_id where s.token_hash=$1 and s.revoked_at is null and s.expires_at>now() and u.active=true",[hash]);
 if(!q.rowCount)return res.status(401).json({error:"refresh_token_invalid"});
 const row=q.rows[0];const extra:any={sub:row.user_id,role:row.role};
 if(row.role==="restaurant"){const r=await pool.query("select id from restaurants where owner_user_id=$1 and active=true limit 1",[row.user_id]);if(!r.rowCount)return res.status(403).json({error:"restaurant_not_configured"});extra.restaurantId=r.rows[0].id;}
 if(row.role==="biker"){const r=await pool.query("select restaurant_id from restaurant_bikers where biker_user_id=$1 and active=true limit 1",[row.user_id]);if(!r.rowCount)return res.status(403).json({error:"biker_not_assigned"});extra.restaurantId=r.rows[0].restaurant_id;}
 const nextRefresh=randomBytes(48).toString("base64url");
 const nextHash=createHash("sha256").update(nextRefresh).digest("hex");
 await pool.query("update auth_sessions set revoked_at=now() where id=$1",[row.id]);
 await pool.query("insert into auth_sessions(user_id,token_hash,expires_at) values($1,$2,now()+interval '90 days')",[row.user_id,nextHash]);
 const token=jwt.sign(extra,secret,{expiresIn:"7d"});
 return res.json({token,refreshToken:nextRefresh,user:{id:row.user_id,fullName:row.full_name,role:row.role,restaurantId:extra.restaurantId??null}});
});
app.post("/v1/auth/logout",auth,async(req:any,res)=>{
 const parsed=z.object({refreshToken:z.string().min(32).max(200).optional()}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 if(parsed.data.refreshToken){const hash=createHash("sha256").update(parsed.data.refreshToken).digest("hex");await pool.query("update auth_sessions set revoked_at=now() where user_id=$1 and token_hash=$2 and revoked_at is null",[req.user.sub,hash]);}
 return res.json({loggedOut:true});
});
app.post("/v1/auth/login",async(req:any,res)=>{
 const parsed=z.object({username:z.string().min(3).max(64),password:z.string().min(1).max(72)}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 const q=await pool.query("select id,full_name,role,password_hash,active from users where lower(username)=lower($1)",[parsed.data.username.trim()]);
 if(!q.rowCount||!q.rows[0].active||!q.rows[0].password_hash||!(await bcrypt.compare(parsed.data.password,q.rows[0].password_hash)))return res.status(401).json({error:"invalid_credentials"});
 const u=q.rows[0]; const extra:any={sub:u.id,role:u.role};
 if(u.role==="restaurant"){const r=await pool.query("select id from restaurants where owner_user_id=$1 and active=true limit 1",[u.id]);if(!r.rowCount)return res.status(403).json({error:"restaurant_not_configured"});extra.restaurantId=r.rows[0].id;} else if(u.role==="biker"){const r=await pool.query("select restaurant_id from restaurant_bikers where biker_user_id=$1 and active=true limit 1",[u.id]);if(!r.rowCount)return res.status(403).json({error:"biker_not_assigned"});extra.restaurantId=r.rows[0].restaurant_id;}
 const token=jwt.sign(extra,secret,{expiresIn:"7d"});
 const refreshToken=randomBytes(48).toString("base64url");
 const refreshHash=createHash("sha256").update(refreshToken).digest("hex");
 await pool.query("insert into auth_sessions(user_id,token_hash,expires_at) values($1,$2,now()+interval '90 days')",[u.id,refreshHash]);
 res.json({user:{id:u.id,fullName:u.full_name,role:u.role,restaurantId:extra.restaurantId??null},token,refreshToken,tokenType:"Bearer"});
});
app.get("/v1/restaurants",async(_req,res)=>{
 const q=await pool.query("select id,name,description,address_text,latitude,longitude from restaurants where active=true and accepting_orders=true order by name");
 res.json({restaurants:q.rows});
});
app.get("/v1/restaurants/:id/products",async(req,res)=>{
 const q=await pool.query("select id,name,description,price_iqd,image_url from products where restaurant_id=$1 and available=true order by name",[req.params.id]);
 res.json({products:q.rows});
});
app.post("/v1/restaurant/products",auth,roles("restaurant"),async(req:any,res)=>{
 const parsed=z.object({name:z.string().min(2).max(120),description:z.string().max(500).optional(),priceIqd:z.number().int().min(0),categoryId:z.string().uuid().optional(),imageUrl:z.string().url().optional()}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 const r=await pool.query("select id from restaurants where owner_user_id=$1 and active=true limit 1",[req.user.sub]);
 if(!r.rowCount)return res.status(403).json({error:"restaurant_not_configured"});
 const d=parsed.data;const p=await pool.query("insert into products(restaurant_id,name,description,price_iqd,category_id,image_url) values($1,$2,$3,$4,$5,$6) returning *",[r.rows[0].id,d.name,d.description??null,d.priceIqd,d.categoryId??null,d.imageUrl??null]);
 res.status(201).json({product:p.rows[0]});
});
app.get("/v1/restaurant/orders",auth,roles("restaurant"),async(req:any,res)=>{
 const r=await pool.query("select id from restaurants where owner_user_id=$1 and active=true limit 1",[req.user.sub]);
 if(!r.rowCount)return res.status(403).json({error:"restaurant_not_configured"});
 const q=await pool.query("select o.*,a.district,a.neighborhood,a.street,a.landmark from orders o join addresses a on a.id=o.address_id where o.restaurant_id=$1 order by o.created_at desc limit 100",[r.rows[0].id]);
 res.json({orders:q.rows});
});
app.get("/v1/customer/orders",auth,roles("customer"),async(req:any,res)=>{
 const q=await pool.query("select o.*,r.name as restaurant_name from orders o join restaurants r on r.id=o.restaurant_id where o.customer_user_id=$1 order by o.created_at desc limit 100",[req.user.sub]);
 res.json({orders:q.rows});
});
app.get("/v1/biker/offers",auth,roles("biker"),async(_req,res)=>{
 const q=await pool.query("select o.id,o.total_iqd,o.delivery_fee_iqd,o.created_at,r.name as restaurant_name,r.address_text as pickup_address,a.district,a.neighborhood,a.street,a.landmark from orders o join restaurants r on r.id=o.restaurant_id join addresses a on a.id=o.address_id where o.status='finding_biker' order by o.created_at");
 res.json({offers:q.rows});
});
const port=Number(process.env.PORT??3000);
async function start(){
 const sql=await readFile(new URL("../db/schema.sql",import.meta.url),"utf8");
 await pool.query(sql);
 await pool.query("ALTER TABLE users ADD COLUMN IF NOT EXISTS username text");
 await pool.query("CREATE UNIQUE INDEX IF NOT EXISTS users_username_lower_uidx ON users(lower(username)) WHERE username IS NOT NULL");
 await pool.query(`CREATE TABLE IF NOT EXISTS biker_alerts(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),restaurant_id uuid NOT NULL REFERENCES restaurants(id) ON DELETE CASCADE,biker_user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,created_by uuid NOT NULL REFERENCES users(id),type text NOT NULL CHECK(type IN ('delay','slow_speed','stopped','weather','safety','general')),title text NOT NULL,message text NOT NULL,severity text NOT NULL DEFAULT 'warning' CHECK(severity IN ('info','warning','urgent')),created_at timestamptz NOT NULL DEFAULT now(),acknowledged_at timestamptz)`);
 await pool.query("CREATE INDEX IF NOT EXISTS biker_alerts_biker_time_idx ON biker_alerts(biker_user_id,created_at DESC)");
 await pool.query("ALTER TABLE biker_profiles ADD COLUMN IF NOT EXISTS photo_url text");
 await pool.query("ALTER TABLE live_biker_locations ADD COLUMN IF NOT EXISTS traffic_state text NOT NULL DEFAULT 'unknown' CHECK(traffic_state IN ('moving','stopped','slow','congested','unknown'))");
 await pool.query("ALTER TABLE live_biker_locations ADD COLUMN IF NOT EXISTS slow_since timestamptz");
 await pool.query(`CREATE TABLE IF NOT EXISTS employee_documents(
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id uuid NOT NULL REFERENCES restaurants(id) ON DELETE CASCADE,
  biker_user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  document_type text NOT NULL CHECK(document_type IN ('national_front','national_back','residence_front','residence_back')),
  storage_path text NOT NULL UNIQUE,
  uploaded_by uuid NOT NULL REFERENCES users(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(biker_user_id,document_type)
 )`);
 await pool.query("ALTER TABLE employee_documents ADD COLUMN IF NOT EXISTS card_number text");
 await pool.query("CREATE INDEX IF NOT EXISTS employee_documents_restaurant_idx ON employee_documents(restaurant_id,biker_user_id)");
 await pool.query(`CREATE TABLE IF NOT EXISTS biker_activity_log(id bigserial PRIMARY KEY,restaurant_id uuid NOT NULL REFERENCES restaurants(id) ON DELETE CASCADE,biker_user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,actor_user_id uuid REFERENCES users(id),event_type text NOT NULL,details jsonb NOT NULL DEFAULT '{}'::jsonb,created_at timestamptz NOT NULL DEFAULT now())`);
 await pool.query("CREATE INDEX IF NOT EXISTS biker_activity_restaurant_time_idx ON biker_activity_log(restaurant_id,created_at DESC)");
 await pool.query("CREATE INDEX IF NOT EXISTS biker_activity_biker_time_idx ON biker_activity_log(biker_user_id,created_at DESC)");
 await pool.query(`CREATE TABLE IF NOT EXISTS auth_sessions(
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  token_hash text NOT NULL UNIQUE,
  expires_at timestamptz NOT NULL,
  revoked_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
 )`);
 await pool.query("CREATE INDEX IF NOT EXISTS auth_sessions_user_idx ON auth_sessions(user_id,expires_at DESC)");
 await pool.query(`CREATE TABLE IF NOT EXISTS chat_conversations(
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id uuid NOT NULL REFERENCES restaurants(id) ON DELETE CASCADE,
  biker_user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  last_message_at timestamptz,
  UNIQUE(restaurant_id,biker_user_id)
 )`);
 await pool.query(`CREATE TABLE IF NOT EXISTS chat_messages(
  id bigserial PRIMARY KEY,
  conversation_id uuid NOT NULL REFERENCES chat_conversations(id) ON DELETE CASCADE,
  sender_user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  message_type text NOT NULL CHECK(message_type IN ('text','image','audio')),
  body text,
  media_path text,
  created_at timestamptz NOT NULL DEFAULT now(),
  delivered_at timestamptz,
  read_at timestamptz,
  CHECK((message_type='text' AND body IS NOT NULL AND media_path IS NULL) OR
        (message_type IN ('image','audio') AND body IS NULL AND media_path IS NOT NULL))
 )`);
 await pool.query("CREATE INDEX IF NOT EXISTS chat_messages_conversation_id_idx ON chat_messages(conversation_id,id DESC)");
 await pool.query("CREATE INDEX IF NOT EXISTS chat_messages_unread_idx ON chat_messages(conversation_id,read_at) WHERE read_at IS NULL");
 console.log("Track Biker PostgreSQL schema is ready");
 await pool.query("update users set username=phone_e164 where username is null and phone_e164 is not null");
 const adminPhone=(process.env.ADMIN_PHONE??process.env.ADMIN_USER??"").trim();
 const adminUsername=(process.env.ADMIN_LOGIN??"admin").trim().toLowerCase();
 const adminPassword=(process.env.ADMIN_PASS??"").trim();
 if(adminPassword){
  if(adminPassword.length<16) throw new Error("ADMIN_PASS must be at least 16 characters");
  const hash=await bcrypt.hash(adminPassword,12);
  if(adminPhone){
   const existing=await pool.query("select id from users where phone_e164=$1 limit 1",[adminPhone]);
   if(existing.rowCount) await pool.query("update users set username=$2,password_hash=$3,full_name=$4,role='admin',active=true where id=$1",[existing.rows[0].id,adminUsername,hash,"مدير النظام"]);
   else await pool.query("insert into users(username,phone_e164,password_hash,full_name,role,active) values($1,$2,$3,$4,'admin',true)",[adminUsername,adminPhone,hash,"مدير النظام"]);
  } else {
   await pool.query("insert into users(username,password_hash,full_name,role,active) values($1,$2,$3,'admin',true) on conflict ((lower(username))) where username is not null do update set password_hash=excluded.password_hash,full_name=excluded.full_name,role='admin',active=true",[adminUsername,hash,"مدير النظام"]);
  }
  console.log("Primary administrator account provisioned");
 } else {
  console.warn("Primary administrator not provisioned: ADMIN_PASS is missing");
 }
 httpServer.listen(port,"0.0.0.0",()=>console.log(`Track Biker API listening on ${port}`));
}
start().catch((error)=>{console.error("Startup failed",error);process.exit(1);});

