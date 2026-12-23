# Firebase setup — ZadFood Manager & Biker

Firebase project: `zadfood-f3334`

The unified Android app reuses the existing Firebase Android registration:
- Application ID: `com.zadfood.biker`
- Config file used by CI: `apps/manager_biker/firebase/google-services.json`

The GitHub Actions workflow copies this configuration into the generated Android project and enables the Google Services Gradle plugin.

## Push notifications
The client initializes Firebase Messaging and registers its FCM device token with the API. For the backend to send push notifications, add the Firebase Admin SDK service-account JSON as the Railway API service variable:

`FIREBASE_SERVICE_ACCOUNT_JSON`

Do not commit the service-account JSON or private key to GitHub. The existing `google-services.json` is a client configuration file; it is not the Firebase Admin service account.

The old separate customer, biker and restaurant app scaffolds have been replaced by the single manager/biker app. The old Firebase app registrations are left untouched in Firebase Console.
