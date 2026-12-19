# Lampstand: `GET /api/v1/live/next-service`

Proposed endpoint for Lampstand so Lantern can fetch the next service in one call. Lantern already calls it, and until it exists Lantern falls back to `GET /api/v1/sermons/sunday/{date}` for the coming Sunday with a 10 am start. That means nothing breaks in the meantime, but the pre-service countdown is only right if the service really starts at 10.

## Route

Add it to the existing v1 group in `routes/api.php`, under the same `api.token:sermons` middleware and throttle, so keys that DeChaff or Lantern already hold keep working:

```php
Route::get('live/next-service', NextServiceController::class)
    ->can('create', Sermon::class)
    ->name('live.next-service');
```

Lantern connects using the existing PKCE flow (`/connect?app=Lantern&device=…`, then `POST /api/v1/connect/token`) and sends `Authorization: Bearer lamp_…`. It doesn't ask for a scope, so it gets the default `sermons` ability.

## Request

```
GET /api/v1/live/next-service?location=city
```

| Param | Required | Meaning |
| --- | --- | --- |
| `location` | no, default `city` | Which congregation's service. |

"Next" means the first service at that location whose start time is no more than **3 hours in the past**, so during and just after the service it still returns that same service rather than next week's.

## Response `200`

```json
{
  "id": "svc_2026_12_20_city_am",
  "location": "city",
  "starts_at": "2026-12-20T10:00:00+13:00",
  "title": "Advent: The Light Has Come",
  "series": "Advent 2026",
  "passage": "John 1:1–14",
  "preacher": { "name": "…", "role": "Pastor" },
  "service_leader": { "name": "…" },
  "team": "Red",
  "youtube": { "title": null, "description": null, "privacy": null }
}
```

| Field | Type | Notes |
| --- | --- | --- |
| `id` | string | Stable for the service. Lantern uses it in the cache and the session report. |
| `location` | string | Echo of the query. |
| `starts_at` | ISO 8601 with offset | Fractional seconds are fine. Drives the countdown and the broadcast's scheduled start. |
| `title` | string | Required. Sermon title, or the service name if there's no sermon. |
| `series`, `passage`, `team` | string or null | |
| `preacher`, `service_leader` | `{name, role?}` or null | |
| `youtube.title`, `youtube.description` | string or null | When set, these replace Lantern's title and description templates for this week. |
| `youtube.privacy` | `public` / `unlisted` / `private` or null | Per-week override of the Lantern setting. |

Unknown fields are ignored and missing optional ones are fine, so the shape can grow.

## Errors

| Status | Lantern does |
| --- | --- |
| `401` | Clears its key and asks to reconnect (Settings › Lampstand). |
| `404` (route missing, or no upcoming service) | Falls back to `sermons/sunday/{date}`; if that fails too, keeps the cached or hand-entered details. |
| anything else / offline | Uses the cached copy (`service-cache.json`) and shows the light as amber. Never blocks going live. |

## Suggested implementation

The sermon plan already holds most of this (`SermonController@sunday`). The controller can:

1. Find the next planned Sunday at or after `now() - 3h` for the location.
2. Build `starts_at` from the date plus the location's service time (a new setting, `services.city.start_time = 10:00`, keeps it out of code).
3. Map title, series, passage and preacher from the sermon plan, and service leader and team from the roster if that's in Lampstand.
4. Return `youtube` overrides from optional columns on the plan (they can be added later; nulls are fine for now).

A feature test covering "during the service returns today's service", "after 3 hours returns next week's" and "no plan returns 404 with a message" would pin down the boundary behaviour.
