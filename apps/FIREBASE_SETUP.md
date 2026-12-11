# Firebase Android registration

Firebase project: `zadfood-f3334`

Three independent Android applications are registered:

| App | Android applicationId |
|---|---|
| Customer | `com.zadfood.customer` |
| Biker | `com.zadfood.biker` |
| Restaurant | `com.zadfood.restaurant` |

Place each downloaded Firebase configuration file at:

- Customer: `apps/customer/android/app/google-services.json`
- Biker: `apps/biker/android/app/google-services.json`
- Restaurant: `apps/restaurant/android/app/google-services.json`

Do not place one app's configuration in another app's Android directory. Generate the native Android folders with Flutter before copying the files.

Firebase registrations are complete. Flutter project scaffolds are present, but native Android projects and runtime Firebase initialization still need to be generated/configured and tested. Never commit private service-account credentials or signing keys.
