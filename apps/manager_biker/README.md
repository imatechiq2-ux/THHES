# ZadFood Manager + Biker

This is the planned single Android client for restaurant managers and their assigned couriers. Sign-in routes users by their server-issued role.

## Current implementation in this branch
- Restaurant manager login and live Baghdad-centered map.
- Courier login, scheduled shift display, shift start and end-request actions.
- Manager approval/rejection of shift-end requests.
- REST endpoints for admin manager provisioning, manager-created courier accounts, shift scheduling, live GPS updates and restaurant-scoped live locations.
- PostgreSQL tables for restaurant-courier ownership, shifts, end requests and latest GPS positions.

## API additions
- `POST /v1/admin/restaurants/:restaurantId/manager` — admin provisions a manager.
- `POST /v1/restaurant/bikers`, `GET /v1/restaurant/bikers` — manager manages assigned courier accounts.
- `POST /v1/restaurant/shifts`, `GET /v1/restaurant/shifts` — schedule shifts.
- `GET /v1/biker/shift`, `POST /v1/biker/shifts/:id/start` — courier shift start.
- `POST /v1/biker/shifts/:id/end-request` — request early end.
- `GET /v1/restaurant/shift-end-requests`, `POST /v1/restaurant/shift-end-requests/:id/decision` — manager approval/rejection.
- `POST /v1/biker/location`, `GET /v1/restaurant/live-locations` — GPS reporting and manager-only live map data.

All shift timestamps are stored as PostgreSQL `timestamptz`; clients must use the `Asia/Baghdad` timezone for display and scheduling. The API accepts ISO-8601 timestamps with an explicit UTC offset.

## Important limitations before release
- The current Flutter GPS stream is foreground-only. Android background tracking still requires native Android permission declarations, a foreground service/notification, battery-policy testing and a privacy/consent flow.
- The map currently uses OpenStreetMap tiles. Traffic, road closures and incident detection are not implemented; these require a separate traffic-data provider.
- Speed is a GPS-derived estimate, not a certified speedometer. Stop/moving status is a simple threshold estimate.
- This branch has not yet been built as an Android APK or deployed. Do not use it in production until Flutter/TypeScript tests, Android permissions, security review and live-device tests pass.
- The three existing app folders are intentionally retained until the replacement app builds and is validated; deleting them now would remove the only existing project scaffolds.
