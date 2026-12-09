# Notes

Field notes from reading CapCut Desktop (9.9.0.4252, SG region). Nothing here
is documented by anyone upstream. Treat every name as observed, not guaranteed.

## Where the data lives

```
%LOCALAPPDATA%\CapCut\Apps\<version>\        client binaries, CEF + Qt + node addons
%LOCALAPPDATA%\CapCut\User Data\
    Cache\effect\<id>\<hash>\                unpacked effect packs
    Cache\ressdk_db\<ns>\rp.db               every material API response ever fetched
    Cache\ressdk_db\<ns>\rp.db-wal           same, uncheckpointed, often larger
    Resources\                               LUTs, mix modes, fonts, face reshape, adjust bundles
```

The `effect` cache holds packs the client has already unpacked and used. The
`rp.db` holds the catalogue: names, ids, VIP flags and signed download URLs.

## API surface

Everything is `https://<service>.capcutapi.com`. Services seen:

```
heycan-api-sg          materials, search
editor-api-sg          effects, music, models, settings
feed-api-sg            templates, compliance
commerce-api-sg        benefits, entitlements
pc-mon-v2-boot         telemetry config
```

Operations that matter for materials:

| method | path | what |
| --- | --- | --- |
| POST | `/artist/v1/panel/get_panel_info` | category tree for a panel |
| POST | `/artist/v1/effect/get_resources_by_category_id` | paginated effects in a category |
| POST | `/artist/v1/effect/search` | search, paginated |
| POST | `/artist/v1/effect/mget_artist_item` | fetch by id list |
| POST | `/artist/v1/effect/mget_item` | fetch by id list |
| GET | `/effect/api/v3/effect/listByResourceId` | effects by resource id, carries `extra` |
| POST | `/commerce/v1/benefits/batch_get_user_benefit` | entitlement state |

Request headers carry `X-Gorgon`, `X-Khronos`, `X-Argus`, `X-Ladon`, `TDID`,
`X-SS-DP`. `X-Gorgon` is a signed blob produced by the client. It is not
reproduced here, which is why the harvester only reads what the client already
fetched.

Panel identifiers used in request bodies:

```
effects2             editing effects
transitions          transitions
filter               filters
face-prop            body and face effects
subtitle-templates   caption templates
default              general materials
```

## Effect record shape

A material record looks like this, trimmed:

```json
{
  "common_attr": {
    "id": "7530798138743983377",
    "resource_id": "...",
    "effect_id": "...",
    "title": "Curve",
    "extra": "{\"is_vip\": true, \"effect_duration\": 3000}",
    "item_urls": ["https://p16-heycan-file-sign-sg.ibyteimg.com/..."],
    "cover_url": { "small": "...", "static_img": "..." },
    "effect_type": 12,
    "download_info": { "url": "" }
  },
  "filter": { "...": "..." }
}
```

Two things trip people up:

`extra` is a JSON string, not an object. The VIP flag lives inside it.

`download_info.url` is usually empty. The real archive is `item_urls[0]`, a
signed URL on an `ibyteimg.com` host with `x-expires` and `x-signature` in the
query.

`effect_type` observed values:

```
1 text-effect   2 sticker      5 stock-video   7 effect
8 body-effect   9 image       10 font         12 filter
13 animation   18 text-animation 19 transition
26 audio-effect 35 animation  48 caption-template 97 mask
```

The record may also carry a typed branch (`filter`, `sticker`, `animation`,
`text_animation`, `subtitle_template`, `word_art`, `audio_effect`, `font`).
When present that is a better kind signal than `effect_type`.

## Catalogue, one run

```
effects2, transitions, filter, face-prop, subtitle-templates, default
                                                                -> 13,223
VIP 6,082   free 4,240   unset 2,901
```

That is one machine's cache. Someone who browses more panels will see more.

## rp.db schema

`http_cache` is the only table that matters:

```sql
CREATE TABLE http_cache (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  url TEXT UNIQUE NOT NULL,
  response_body TEXT,
  ...
);
```

CapCut stores the URL as a cache key with a digest appended, for example
`/artist/v1/panel/get_panel_info_DE2E83960DF11829CF2F62D94671C3EA__capcutpc_google`.

The structured tables in the same database (`effect`, `panel_info`,
`category_effect`, `loki_effect`, ...) exist in 9.9.0.4252 but are empty. All
the material data goes through `http_cache`.

## SQLite details worth knowing

The reader in `harvest/Read-RpDb.ps1` is a straight implementation of the file
format with three things that are easy to get wrong:

Page 1's B-tree header starts at byte 100 because the file header comes first.

Varints are big-endian 7-bit groups. Little-endian readers pass every small
value and fail on long ones.

For a table leaf cell, the inline payload size is not the payload size. If the
payload exceeds `usable - 35` bytes, compute

```
M = floor((usable - 12) * 32 / 255) - 23
K = M + ((P - M) % (usable - 4))
inline = K if K <= usable - 35 else M
```

and follow the 4 byte overflow pointer after the inline bytes.

## Packaging note

The signed pack zips from CapCut are already about as compressed as a second
pass can get. Repacking the **unpacked** copy is what saves space, because on
disk each pack was stored twice.

Recompressing 14.97 GB of sources produced 7.35 GB of archives. Ratio holds
around 2:1 overall, higher on text heavy packs (lua, shader, json), lower on
packs carrying png sequences.