# Changelog

## Unreleased

### Security

- The response body of a transfer's last step (up to 256 KiB) was saved in clear text in the transfer
  registry: `UserDefaults` on iOS, which iCloud and computer backups include, and `SharedPreferences` on
  Android. It is now encrypted with the same key as specs and checkpoints, in the transfer's working
  directory outside backups, and deleted by `forget()` and `prune()`. Records saved by 0.5.0 and older are
  rewritten without the body the first time the plugin starts, and bodies are read only when a transfer
  is asked for (push-in/pam-team#1240).
- A redirect to another origin (scheme, host or port) no longer carries the step's credentials:
  `Authorization`, `Proxy-Authorization`, `Cookie` and every header set from a `Secret` (vault or
  value) are dropped on the hop that leaves the step's origin. Android used to drop only
  `Authorization` (the OkHttp default) and iOS dropped none, so a key sent with
  `header('X-Api-Key', Secret::vault(...))` reached whatever host the server redirected to. A
  same-origin redirect keeps every header. On iOS this applies to the in-app fallback session;
  when the step cannot be read back, a cross-origin redirect is not followed.
- iOS background session: URLSession follows redirects there without asking the app, so the
  headers cannot be stripped. A step with credentials that ends on another origin now fails with
  `Redirected to https://host:port with the step's credentials…` and is not retried, instead of
  passing silently. The redirected request has already gone out by then; the README says how to
  keep credentials off redirecting endpoints (signed-URL pattern).
- Android no longer follows a redirect from HTTPS to plain HTTP; the step fails with the 3xx status,
  as on iOS (push-in/pam-team#1228).
- iOS background session: a download step with credentials that a redirect took to another origin
  no longer writes that origin's body to `saveTo`. The step fails as above, and the file already at
  `saveTo` stays as it was; before, it was replaced by whatever the other origin sent
  (push-in/pam-team#1250).

### Fixed

- `pam-native.plugin.json` declares PAM Native 1.53.1 as the minimum, like `composer.json`
  (`^1.53.1`, needed by the Android 7.0/7.1 support). It said 1.53.0, so `pam` could accept a
  core that Composer then refused; the README's requirements table says 1.53.1 too
  (push-in/pam-team#1316).

### Documentation

- README: the PAM Native row of the requirements table says 1.53.0 to < 2.0.0, the range of
  `pam-native.plugin.json`. It said 1.0.35 to < 2.0.0, so a project on an older core read that the
  plugin was compatible and Composer and `pam` refused it (push-in/pam-team#147).

## 0.5.0 - 2026-11-18

- Fixed: failure notifications never show the internal error; TransferNotification::failed() takes an optional localized text.
- Added: BackgroundTransfer::forget() deletes a transfer and its working directory; prune() also removes orphaned directories.
- Fixed: a step whose URL or headers come from an earlier step re-runs that step once on HTTP 400/401/403 (expired signed URL), also on retry().
- Fixed: notification channels are renamed in place; channel() takes a separate results label.
- Added: HttpStep::json() / PendingTransfer::json() accept literalPaths sent verbatim.

## 0.4.3 - 2026-11-17

- Android 7.0/7.1 support: the plugin declares minSdk 24 and every newer Android API it uses has a version check and fallback. Requires PAM Native 1.53.1 or later.

## 0.4.2 - 2026-10-28

### Fixed

- iOS: a transfer no longer hangs forever when the background transfer
  service refuses or invalidates the background `URLSession` (for example an
  app built without code signing, where `nsurlsessiond` rejects the session).
  The engine now falls back to a foreground session for the rest of the
  process, without spending a retry, when:
  - the background session is invalidated (`didBecomeInvalidWithError`);
  - a step fails with `backgroundSessionWasDisconnected`,
    `backgroundSessionInUseByAnotherProcess`,
    `backgroundSessionRequiresSharedContainer`, or a cancellation the app did
    not request;
  - a step makes no progress at all for 30 s while the app is active and the
    network is up (the daemon never started it);
  - the background session does not answer `getAllTasks` on launch.
- iOS: watchers receive the fallback as a record update (`state` retrying,
  `message` "Background transfer service unavailable; continuing in the
  foreground"); if the foreground attempt also fails the transfer ends
  `failed` with the error message as before.
- iOS: response buffers are keyed per session, so foreground and background
  task identifiers never collide.
- XCTest coverage for the stall rule, the service-failure classification,
  per-session task keys and the fallback event.

## 0.4.1 - 2026-10-05

### Fixed

- iOS: call the `PamMediaTranscoding` class method through the Objective-C
  class object and pass the cancel/progress blocks as objects, matching the
  pushinbr/pam-native-media 0.5 contract.

## 0.4.0 - 2026-10-05

### Added

- iOS runs 0.3 pipelines natively on a background `URLSession`: multipart,
  raw file, JSON, form and bodiless steps, `before()`/`then()` chains with
  `{{response.*}}`/`{{steps.*}}`/`{{transfer.*}}` templates and `headersFrom()`,
  per-step encrypted checkpoints, `saveTo` downloads, retries with linear or
  exponential backoff (`earliestBeginDate`), `retryable(false)`, `unique()`,
  tags, `watch()`, `all()`, `find()`, `retry()`, `cancel()` and `prune()`.
- iOS seals specs/checkpoints with AES-256-GCM (Keychain device-only key) and
  stores `Secret::vault()` values in the Keychain.
- iOS `transcode()` delegates to `pushinbr/pam-native-media` 0.5+
  (`PamMediaTranscoding`), honouring `fallbackToOriginal`.
- XCTest mirror of the Android suites (`ios/Tests`).

### Removed

- The iOS `pipelinesUnsupportedOnIOS` rejection and the 0.2 single-request iOS
  path.

### Known limitations

- iOS code is uncompiled on the release machine (no Xcode) and needs device
  validation; see the README for iOS-specific behaviour.

## 0.3.3 - 2026-10-05

### Added

- `Multipart::field($name, $value, template: false)` (and `fields(..., template: false)`)
  sends user-provided text verbatim. Previously every multipart field was
  template-resolved, so a caption containing `{{...}}` failed the transfer or
  could expand data from an earlier step response.

## 0.3.2 - 2026-10-05

### Changed

- A transfer accepts up to 64 steps (was 16), enough for signed-URL pipelines
  of large carousels (one sign and one upload step per file plus the final
  request).

### Added

- `transcode(..., fallbackToOriginal: true)` uploads the original file when the
  device cannot re-encode a video, instead of failing the transfer; the
  decision is checkpointed so resumes never re-attempt it.

## 0.3.1 - 2026-10-05

### Added

- `HttpStep::retryable(false)` marks a non-idempotent step (for example a
  `POST` that consumes a one-time upload key) as never retried automatically:
  its network and 408/425/429/5xx failures fail the transfer instead of
  repeating the request. Manual `BackgroundTransfer::retry()` still resumes
  from that step.

## 0.3.0 - 2026-10-05

### Breaking

- `BackgroundTransfer` is now a static, fluent facade. Replace
  `(new BackgroundTransfer())->upload($url, $path, $done)` with
  `BackgroundTransfer::upload($url)->put()->file($path)->dispatch($then)` and
  `->download($url, $path, $done)` with
  `BackgroundTransfer::download($url)->to($path)->dispatch($then)`.
- Paths now resolve inside the PAM file sandbox (`filesDir/pam-files`, the same
  space as `FileReference::$path`) instead of the raw application files root.
- Requires PAM Native `>=1.0.35 <2.0.0`.

### Added

- Multipart (`multipart(fn (Multipart $m) => ...)`), raw file, JSON and form
  bodies streamed natively with OkHttp and byte-accurate progress.
- Request chains executed inside the Android worker, even while PHP is
  suspended or the process was restarted: `before()` / `then()` steps with
  `{{response.*}}`, `{{steps.<name>.*}}` and `{{transfer.*}}` templates,
  `headersFrom()` for signed-URL headers, and per-step checkpoints so retries
  never repeat a completed step.
- `Secret::vault()` / `Secret::value()` credentials, `Secret::put()` /
  `Secret::forget()`; specs, checkpoints and the vault are sealed with
  AES-256-GCM using a non-exportable Android Keystore key and never appear in
  snapshots.
- `TransferNotification` makes the work expedited and runs it as a `dataSync`
  foreground service with a throttled progress bar and optional
  completion/failure notifications.
- `retry($times, Backoff, $delaySeconds)` (408/425/429/5xx and network errors
  only), `network()`, `tag()`, `unique()` de-duplication, `request()` for
  durable bodiless or JSON requests.
- `watch()` live snapshots (conflated long-poll), `all(tag:)`, `find()`,
  `retry()`, `cancel()`, `prune(olderThanDays:)`, `TransferHandle`,
  `TransferStage`, `TransferResponse` and richer `TransferSnapshot`.
- Optional `->transcode(VideoPreset::...)` pre-step delegated to
  `pushinbr/pam-native-media` 0.4+ through its stable `MediaTranscoding` entry
  point, so upload-only apps do not ship Media3.
- Android JVM unit tests and instrumented tests (MockWebServer, WorkManager,
  cross-plugin transcode).

### Known limitations

- iOS keeps the 0.2 single-request behaviour internally; 0.3 pipelines are
  rejected on iOS with `pipelinesUnsupportedOnIOS` until the URLSession port lands.

## 0.1.0 - 2026-08-01

- Initial public release of the documented PAM Native package contract.
- Add bounded input validation, sequential integer protocol enums, automated
  package tests, and PHP 8.4/8.5 continuous integration.

