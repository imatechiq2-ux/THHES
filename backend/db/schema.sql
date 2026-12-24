CREATE EXTENSION IF NOT EXISTS pgcrypto;
DO $do$ BEGIN CREATE TYPE app_role AS ENUM ('customer','restaurant','biker','admin'); EXCEPTION WHEN duplicate_object THEN NULL; END $do$;
DO $do$ BEGIN CREATE TYPE order_status AS ENUM ('pending_restaurant','preparing','ready_for_pickup','finding_biker','biker_assigned','picked_up','delivering','delivered','rejected','cancelled'); EXCEPTION WHEN duplicate_object THEN NULL; END $do$;
CREATE TABLE IF NOT EXISTS users(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),phone_e164 varchar(20) UNIQUE,email text UNIQUE,password_hash text,full_name text NOT NULL,role app_role NOT NULL,active boolean NOT NULL DEFAULT true,created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS restaurants(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),owner_user_id uuid NOT NULL REFERENCES users(id),name text NOT NULL,description text,phone varchar(20),address_text text,latitude numeric(10,7),longitude numeric(10,7),active boolean NOT NULL DEFAULT true,accepting_orders boolean NOT NULL DEFAULT true,created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS restaurant_members(restaurant_id uuid REFERENCES restaurants(id) ON DELETE CASCADE,user_id uuid REFERENCES users(id) ON DELETE CASCADE,role text NOT NULL DEFAULT 'manager',PRIMARY KEY(restaurant_id,user_id));
CREATE TABLE IF NOT EXISTS categories(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),name_ar text NOT NULL,name_en text,sort_order int NOT NULL DEFAULT 0,active boolean NOT NULL DEFAULT true);
CREATE TABLE IF NOT EXISTS products(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),restaurant_id uuid NOT NULL REFERENCES restaurants(id) ON DELETE CASCADE,category_id uuid REFERENCES categories(id),name text NOT NULL,description text,price_iqd bigint NOT NULL CHECK(price_iqd>=0),image_url text,available boolean NOT NULL DEFAULT true,created_at timestamptz NOT NULL DEFAULT now());
CREATE INDEX IF NOT EXISTS products_restaurant_idx ON products(restaurant_id,available);
CREATE TABLE IF NOT EXISTS addresses(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,city text NOT NULL DEFAULT 'Baghdad',district text NOT NULL,neighborhood text,street text,landmark text,latitude numeric(10,7),longitude numeric(10,7),details text,is_default boolean NOT NULL DEFAULT false);
CREATE TABLE IF NOT EXISTS biker_profiles(user_id uuid PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,is_available boolean NOT NULL DEFAULT false,is_active boolean NOT NULL DEFAULT true,vehicle_type text DEFAULT 'motorcycle',plate_number text);
CREATE TABLE IF NOT EXISTS orders(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),customer_user_id uuid NOT NULL REFERENCES users(id),restaurant_id uuid NOT NULL REFERENCES restaurants(id),address_id uuid NOT NULL REFERENCES addresses(id),biker_user_id uuid REFERENCES users(id),status order_status NOT NULL DEFAULT 'pending_restaurant',total_iqd bigint NOT NULL CHECK(total_iqd>=0),delivery_fee_iqd bigint NOT NULL DEFAULT 0 CHECK(delivery_fee_iqd>=0),notes text,rejection_reason text,prep_minutes int,created_at timestamptz NOT NULL DEFAULT now(),updated_at timestamptz NOT NULL DEFAULT now());
CREATE INDEX IF NOT EXISTS orders_restaurant_status_idx ON orders(restaurant_id,status,created_at DESC);
CREATE INDEX IF NOT EXISTS orders_customer_idx ON orders(customer_user_id,created_at DESC);
CREATE INDEX IF NOT EXISTS orders_biker_idx ON orders(biker_user_id,status);
CREATE TABLE IF NOT EXISTS order_items(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),order_id uuid NOT NULL REFERENCES orders(id) ON DELETE CASCADE,product_id uuid REFERENCES products(id) ON DELETE SET NULL,product_name text NOT NULL,unit_price_iqd bigint NOT NULL,quantity int NOT NULL CHECK(quantity>0));
CREATE TABLE IF NOT EXISTS order_status_history(id bigserial PRIMARY KEY,order_id uuid NOT NULL REFERENCES orders(id) ON DELETE CASCADE,status order_status NOT NULL,changed_by uuid REFERENCES users(id),note text,created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS order_bikers(order_id uuid NOT NULL REFERENCES orders(id) ON DELETE CASCADE,biker_user_id uuid NOT NULL REFERENCES users(id),offered_at timestamptz NOT NULL DEFAULT now(),PRIMARY KEY(order_id,biker_user_id));
CREATE TABLE IF NOT EXISTS biker_locations(id bigserial PRIMARY KEY,order_id uuid NOT NULL REFERENCES orders(id) ON DELETE CASCADE,biker_user_id uuid NOT NULL REFERENCES users(id),latitude numeric(10,7) NOT NULL,longitude numeric(10,7) NOT NULL,recorded_at timestamptz NOT NULL DEFAULT now());
CREATE INDEX IF NOT EXISTS biker_locations_order_time_idx ON biker_locations(order_id,recorded_at DESC);
CREATE TABLE IF NOT EXISTS device_tokens(id bigserial PRIMARY KEY,user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,token text NOT NULL UNIQUE,platform text NOT NULL CHECK(platform IN ('android','ios')),enabled boolean NOT NULL DEFAULT true,created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS printer_settings(restaurant_id uuid PRIMARY KEY REFERENCES restaurants(id) ON DELETE CASCADE,connection_type text NOT NULL CHECK(connection_type IN ('bluetooth','network')),device_address text,auto_print_new_order boolean NOT NULL DEFAULT false);


-- Restaurant-owned courier tracking and shift management (additive schema).
CREATE TABLE IF NOT EXISTS restaurant_bikers (
  restaurant_id uuid NOT NULL REFERENCES restaurants(id) ON DELETE CASCADE,
  biker_user_id uuid NOT NULL UNIQUE REFERENCES users(id) ON DELETE CASCADE,
  active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (restaurant_id, biker_user_id)
);
CREATE INDEX IF NOT EXISTS restaurant_bikers_restaurant_idx ON restaurant_bikers(restaurant_id, active);

CREATE TABLE IF NOT EXISTS biker_shifts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id uuid NOT NULL REFERENCES restaurants(id) ON DELETE CASCADE,
  biker_user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  scheduled_start timestamptz NOT NULL,
  scheduled_end timestamptz NOT NULL,
  status text NOT NULL DEFAULT 'scheduled'
    CHECK (status IN ('scheduled','awaiting_start','active','end_requested','ended','cancelled')),
  actual_started_at timestamptz,
  actual_ended_at timestamptz,
  created_by uuid NOT NULL REFERENCES users(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (scheduled_end > scheduled_start)
);
CREATE INDEX IF NOT EXISTS biker_shifts_restaurant_time_idx ON biker_shifts(restaurant_id, scheduled_start DESC);
CREATE INDEX IF NOT EXISTS biker_shifts_biker_time_idx ON biker_shifts(biker_user_id, scheduled_start DESC);

CREATE TABLE IF NOT EXISTS shift_end_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shift_id uuid NOT NULL REFERENCES biker_shifts(id) ON DELETE CASCADE,
  restaurant_id uuid NOT NULL REFERENCES restaurants(id) ON DELETE CASCADE,
  biker_user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','approved','rejected')),
  biker_note text,
  manager_note text,
  requested_at timestamptz NOT NULL DEFAULT now(),
  decided_at timestamptz,
  decided_by uuid REFERENCES users(id)
);
CREATE INDEX IF NOT EXISTS shift_end_requests_restaurant_idx ON shift_end_requests(restaurant_id, status, requested_at DESC);

CREATE TABLE IF NOT EXISTS live_biker_locations (
  biker_user_id uuid PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
  restaurant_id uuid NOT NULL REFERENCES restaurants(id) ON DELETE CASCADE,
  shift_id uuid NOT NULL REFERENCES biker_shifts(id) ON DELETE CASCADE,
  latitude numeric(10,7) NOT NULL CHECK(latitude BETWEEN -90 AND 90),
  longitude numeric(10,7) NOT NULL CHECK(longitude BETWEEN -180 AND 180),
  speed_kmh numeric(6,2) CHECK(speed_kmh IS NULL OR speed_kmh BETWEEN 0 AND 300),
  heading numeric(6,2),
  accuracy_m numeric(7,2),
  movement_state text NOT NULL DEFAULT 'moving' CHECK(movement_state IN ('moving','stopped','unknown')),
  traffic_state text NOT NULL DEFAULT 'unknown' CHECK(traffic_state IN ('moving','stopped','slow','congested','unknown')),
  slow_since timestamptz,
  recorded_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS live_biker_locations_restaurant_idx ON live_biker_locations(restaurant_id, recorded_at DESC);


-- Append-only GPS history for restaurant-owned driver route reports.
CREATE TABLE IF NOT EXISTS biker_location_history (
 id bigserial PRIMARY KEY,
 restaurant_id uuid NOT NULL REFERENCES restaurants(id) ON DELETE CASCADE,
 biker_user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
 shift_id uuid NOT NULL REFERENCES biker_shifts(id) ON DELETE CASCADE,
 latitude numeric(10,7) NOT NULL CHECK(latitude BETWEEN -90 AND 90),
 longitude numeric(10,7) NOT NULL CHECK(longitude BETWEEN -180 AND 180),
 speed_kmh numeric(6,2),
 accuracy_m numeric(7,2),
 movement_state text NOT NULL DEFAULT 'unknown',
 recorded_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS biker_location_history_driver_time_idx
 ON biker_location_history(restaurant_id,biker_user_id,recorded_at DESC);
