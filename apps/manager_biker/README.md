# Track Biker + Track Manager

This branch contains one Flutter Android application with role-based screens:
- Platform admin: selects an existing restaurant and creates its manager login.
- Restaurant manager: adds couriers, schedules shifts, views only assigned couriers on the live map, and approves/rejects early shift-end requests.
- Courier: sees assigned shifts, starts a shift, shares GPS, and requests early shift end.

## Backend additions
- `GET /v1/admin/restaurants`
- `POST /v1/admin/restaurants/:restaurantId/manager`
- `POST /v1/restaurant/bikers`, `GET /v1/restaurant/bikers`
- `POST /v1/restaurant/shifts`, `GET /v1/restaurant/shifts`
- `GET /v1/biker/shift`, `POST /v1/biker/shifts/:id/start`
- `POST /v1/biker/shifts/:id/end-request`
- `GET /v1/restaurant/shift-end-requests`, `POST /v1/restaurant/shift-end-requests/:id/decision`
- `POST /v1/biker/location`, `GET /v1/restaurant/live-locations`

PostgreSQL schema creation is idempotent because the API reapplies `backend/db/schema.sql` during startup. Shift timestamps are absolute instants and the app formats/schedules them using `Asia/Baghdad`.

## Android and Firebase
- Android project files are generated in CI from the Flutter source.
- The unified app reuses the registered Firebase Android application ID `com.zadfood.biker` and the provided `google-services.json`.
- Courier tracking uses Geolocator's Android foreground-location notification. The courier must grant precise location and enable **Allow all the time** in Android app settings for background updates; battery restrictions can still affect delivery on some devices.
- The app registers FCM device tokens. **Server push notifications require the Firebase Admin service-account JSON in Railway variable `FIREBASE_SERVICE_ACCOUNT_JSON`; that secret is not present in the current Railway API service.** Until it is configured, in-app Socket.IO events work while the app is connected, but push notifications while closed/backgrounded are not guaranteed.

## Traffic and road closures
The map currently uses OpenStreetMap base tiles. Live traffic congestion, road closures and incident overlays are **not enabled**. They require a separate traffic provider/API key and, depending on provider, billing. GPS alone cannot determine a road closure or incident.

## Build
GitHub Actions workflow `.github/workflows/manager-biker-apk.yml` runs the backend TypeScript build and creates a release-mode test APK artifact. It is not Play Store-signed. Download the artifact from the successful workflow run.

Do not remove the legacy `apps/customer`, `apps/biker`, or `apps/restaurant` directories until the unified APK has been installed and tested on real Android devices and the owner approves their removal.
