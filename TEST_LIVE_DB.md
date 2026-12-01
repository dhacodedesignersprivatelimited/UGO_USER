# Test / Live database switch

The app selects an API URL at build time; the backend then selects its database. Do not put MySQL credentials in the app.

- Live (default): `https://ugo-api.icacorp.org` → Live DB.
- Test: `https://ugo-api.icacorp.org/test-api` → `ugo_taxi_test`.

From this project directory, build a Test APK with:

```sh
flutter build apk --dart-define=BASE_API_URL=https://ugo-api.icacorp.org/test-api
```

For a Live build, omit the define or set `BASE_API_URL=https://ugo-api.icacorp.org`. Existing Play Store installs keep the URL compiled into their build. The central setting is `lib/core/app_config.dart`.
