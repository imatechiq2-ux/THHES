import "dotenv/config";
import { readFile } from "node:fs/promises";
import bcrypt from "bcryptjs";
import express from "express";
import cors from "cors";
import helmet from "helmet";
import rateLimit from "express-rate-limit";
import { createServer } from "node:http";
import jwt from "jsonwebtoken";
import { Server } from "socket.io";
import { z } from "zod";
import { pool } from "./db.js";
import { notifyUser } from "./notifications.js";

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
app.get("/health",(_req,res)=>res.json({ok:true,service:"zadfood-api",time:new Date().toISOString()}));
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
  await notifyUser(restaurantOwner,"طلب جديد من زاد فود",`لديك طلب جديد رقم ${order.rows[0].id}`,{type:"new_order",orderId:order.rows[0].id});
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
  for(const b of bikers.rows){await notifyUser(b.user_id,"New delivery request","A delivery is available. Open ZADFOOD BIKER to review it.",{type:"delivery_offer",orderId:req.params.id});}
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
  await notifyUser(q.rows[0].customer_user_id,"تم تعيين مندوب لطلبك","مندوب زاد فود في طريقه لاستلام طلبك.",{type:"order_update",orderId:req.params.id,status:"biker_assigned"});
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
  await notifyUser(o.customer_user_id,"تحديث طلب زاد فود",`حالة طلبك: ${parsed.data.status}`,{type:"order_update",orderId:req.params.id,status:parsed.data.status});
  io.to(`order:${req.params.id}`).emit("order:status",{orderId:req.params.id,status:parsed.data.status});
  res.json({orderId:req.params.id,status:parsed.data.status});
 }catch(e:any){await c.query("rollback");res.status(409).json({error:e.message});}finally{c.release();}
});
io.use((socket,next)=>{try{const token=socket.handshake.auth?.token;if(!token)return next(new Error("unauthorized"));socket.data.user=jwt.verify(token,secret) as unknown as Claims;next();}catch{return next(new Error("unauthorized"));}});
io.on("connection",(socket)=>{const u=socket.data.user as Claims;socket.join(`user:${u.sub}`);if(u.restaurantId)socket.join(`restaurant:${u.restaurantId}`);const orderId=socket.handshake.auth?.orderId;if(typeof orderId==="string")socket.join(`order:${orderId}`);});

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
app.post("/v1/auth/login",async(req:any,res)=>{
 const parsed=z.object({phone:z.string().min(8).max(20),password:z.string().min(1).max(72)}).safeParse(req.body);
 if(!parsed.success)return res.status(400).json({error:"invalid_payload"});
 const q=await pool.query("select id,full_name,role,password_hash,active from users where phone_e164=$1",[parsed.data.phone]);
 if(!q.rowCount||!q.rows[0].active||!q.rows[0].password_hash||!(await bcrypt.compare(parsed.data.password,q.rows[0].password_hash)))return res.status(401).json({error:"invalid_credentials"});
 const u=q.rows[0]; const extra:any={sub:u.id,role:u.role};
 if(u.role==="restaurant"){const r=await pool.query("select id from restaurants where owner_user_id=$1 and active=true limit 1",[u.id]);if(!r.rowCount)return res.status(403).json({error:"restaurant_not_configured"});extra.restaurantId=r.rows[0].id;}
 const token=jwt.sign(extra,secret,{expiresIn:"7d"});
 res.json({user:{id:u.id,fullName:u.full_name,role:u.role,restaurantId:extra.restaurantId??null},token,tokenType:"Bearer"});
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
 console.log("ZADFOOD PostgreSQL schema is ready");
 httpServer.listen(port,"0.0.0.0",()=>console.log(`ZADFOOD API listening on ${port}`));
}
start().catch((error)=>{console.error("Startup failed",error);process.exit(1);});

