# ZADFOOD API (foundation)

Single API and PostgreSQL database shared by Customer, Biker and Restaurant apps.

## Runtime variables
- `DATABASE_URL` — Railway PostgreSQL private connection reference.
- `JWT_SECRET` — long random secret (Railway variable, never commit).
- `FIREBASE_SERVICE_ACCOUNT_JSON` — Firebase Admin service-account JSON as a Railway secret variable; never commit the file.
- `CORS_ORIGINS` — comma-separated trusted origins.
- `DATABASE_SSL` — optional `true` only if the selected connection requires TLS.

## Deploy
Use the repository root directory `backend` as the Railway service root and Dockerfile. Apply `db/schema.sql` once to the PostgreSQL database before accepting traffic.

## Implemented foundation
- Health endpoint, input validation, HTTP security headers and rate limiting.
- Device-token registration and Firebase Cloud Messaging multicast.
- Transactional order creation with server-side price calculation and stock availability checks.
- Restaurant-specific order decisions.
- Biker offers and row-locked single-winner claim to prevent two riders claiming one order.
- Delivery state transitions and location history.
- Socket.IO rooms for user, restaurant and order live updates.
- Cash on delivery as the initial payment method.

## Important remaining work before production
- OTP/SMS provider and complete registration/login endpoints.
- Admin provisioning, password hashing and refresh-token/session lifecycle.
- Complete restaurant/product/address CRUD and authorization middleware for each endpoint.
- Background job queue, retry policy and notification delivery receipts.
- Biker offer expiry, dispatch radius/rotation, GPS consent and retention controls.
- Map provider integration, geocoding and route estimates.
- Printer-specific Android Bluetooth/LAN integration and receipt templates.
- Automated tests, observability, privacy policy, terms, backups and load/security testing.

The current code is a foundation, not a production-ready marketplace. Do not expose public signup as an admin or assign restaurant ownership from client input.


## Manager and courier tracking branch
The branch `feature/manager-biker-tracking-shifts` adds:
- Admin-only restaurant manager account provisioning.
- Restaurant-scoped courier account creation and assignment.
- Shift scheduling using ISO-8601 instants; the app converts Baghdad wall-clock times with the `Asia/Baghdad` timezone database.
- Automatic due-shift notification (30-second polling), courier start action, and manager-approved early end requests.
- Latest GPS position, GPS-derived speed estimate and basic moving/stopped classification.
- Restaurant-only live-location and shift-request endpoints.

New endpoints:
- `POST /v1/admin/restaurants/:restaurantId/manager`
- `POST /v1/restaurant/bikers`, `GET /v1/restaurant/bikers`
- `POST /v1/restaurant/shifts`, `GET /v1/restaurant/shifts`
- `GET /v1/biker/shift`, `POST /v1/biker/shifts/:id/start`
- `POST /v1/biker/shifts/:id/end-request`
- `GET /v1/restaurant/shift-end-requests`, `POST /v1/restaurant/shift-end-requests/:id/decision`
- `POST /v1/biker/location`, `GET /v1/restaurant/live-locations`

The replacement Flutter client is currently a foreground-tracking foundation. Background GPS, Android foreground-service configuration, production notification validation, map traffic/road-closure provider, and end-to-end tests remain required before release. Do not delete the legacy app folders or deploy this branch until a real Android build and device test pass.
