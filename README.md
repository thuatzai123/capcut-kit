# CapCut effect and tool library

Every editing effect, filter, transition, text animation, caption template and tool bundle that CapCut Desktop ships, pulled out of the client's own cache and repacked into one archive per item.

13,427 archives. 7.34 GB. Names are searchable, VIP flags are kept, and the full catalogue is in this repo as plain text so you can look things up without downloading anything.

![harvesting the catalogue](assets/harvest.gif)

![packing the archives](assets/package.gif)

## What is inside

| kind | packs | size | what it is |
| --- | ---: | ---: | --- |
| font | 6,105 | 2.13 GB | the font library, including the Pro-only faces |
| subtitle-template | 1,962 | 0.67 GB | caption and subtitle templates |
| text-animation | 1,451 | 1.54 GB | text in/out/loop animations |
| material | 1,137 | 1.68 GB | stickers, overlays, general material |
| filter | 1,490 | 0.26 GB | colour filters and body reshape filters |
| animation | 1,075 | 0.88 GB | video and element animations |
| cache | 203 | 0.16 GB | bundles already unpacked in the local effect cache |
| tools | 4 | 0.03 GB | LUT, mix mode, font, face reshape and adjust bundles |
| **total** | **13,427** | **7.35 GB** | |

Of these, 6,082 are flagged VIP in CapCut's own catalogue. The flag is preserved in the index so you can tell them apart.

## Download

Every archive is in this repo, one file per effect, under `packed/<kind>/`. Take a single one without cloning:

```bash
curl -O https://raw.githubusercontent.com/thuatzai123/capcut-kit/main/packed/filter/3d-extrude.zip
curl -O https://raw.githubusercontent.com/thuatzai123/capcut-kit/main/packed/animation/3d-panel-flip.zip
curl -O https://raw.githubusercontent.com/thuatzai123/capcut-kit/main/packed/material/abby-in-a-bedroom.zip
```

The pattern is `packed/<kind>/<slug>.zip`, and every slug is listed in the catalogue.

A full clone means 13,427 files and about 7.3 GB. If you only want a handful, use the raw URL, or a sparse checkout:

```bash
git clone --filter=blob:none --sparse https://github.com/thuatzai123/capcut-kit
cd capcut-kit && git sparse-checkout set packed/filter index
```

### Whole kinds at once

[Releases v1.0](https://github.com/thuatzai123/capcut-kit/releases/tag/v1.0) carries the same content as single tars, for when you want everything of one kind in one download:

| asset | contents | size |
| --- | --- | ---: |
| `font-part1.tar` | first half of the font library | 1.07 GB |
| `font-part2.tar` | second half | 1.07 GB |
| `material.tar` | materials and stickers | 1.68 GB |
| `text-animation.tar` | text animations | 1.54 GB |
| `animation.tar` | element animations | 0.88 GB |
| `subtitle-template.tar` | caption templates | 0.67 GB |
| `filter.tar` | filters | 0.26 GB |
| `cache.tar` | local cache bundles | 0.16 GB |
| `tools.tar` | tool bundles | 0.03 GB |

```bash
tar -xf filter.tar
```

Each tar extracts to the same flat `.zip` files:

```
filter/3d-extrude.zip
filter/90s-vogue.zip
animation/3d-panel-flip.zip
text-animation/2-plus-1.zip
```

## The catalogue

You do not need to download anything to search it.

```
index/catalog.json        every record: slug, name, kind, panel, category, vip, id, file, bytes
index/CATALOG.md          same thing as a markdown list, one line per effect
index/<kind>.tsv          one tab separated file per kind
```

Columns in the TSV files:

```
slug    name    panel    category    vip    id    file    bytes
```

So finding something is a grep:

```bash
grep -i "glow" index/filter.tsv
grep -i "3d" index/animation.tsv
```

or, from an agent:

```
read index/catalog.json, filter kind == "filter" and name contains "vintage"
```

## Using a pack

An effect archive is the resource bundle exactly as CapCut stores it. Unzip it and you get:

```
config.json                  effect parameters and the panel entry
AmazingFeature/
    main.scene               the composition
    lua/                     behaviour scripts
    xshader/                 GLSL / Metal shaders
    material/, mesh/, rt/    render assets
    image/                   textures
```

For filters and body effects it is instead a shader and LUT bundle:

```
algorithmConfig.json
config.json
AmazingFeature/xshader/*.frag
AmazingFeature/material/*.material
```

CapCut keys its cache by resource id:

```
%LOCALAPPDATA%\CapCut\User Data\Cache\effect\<category_id>\<hash>\
```

The `id` column in the catalogue is that resource id. Either drop a bundle back into the matching cache path, or feed the id to a draft builder that references effects by resource id.

## How it was built

```
harvest/CapCut-Harvest.ps1    reads CapCut's SQLite cache and downloads every pack
harvest/CapCut-Package.ps1    prunes the archives, slugs the names, builds the index
harvest/Read-RpDb.ps1         a dependency free SQLite reader, read only
```

The sourcing details, the API surface, the record shape and the four SQLite gotchas are written up in [docs/NOTES.md](docs/NOTES.md). Short version: the client caches every material API response in a plain SQLite file next to a 59 MB WAL, and reading both gives you the whole catalogue with names, VIP flags and signed download URLs.

Nothing here patches the client. The packs come from the client's own cache and from the signed URLs it had already generated.

## What is not here

The client unlock (the proxy that flips the entitlement flags) is not part of this repo. The library is the deliverable; the unlock is a separate thing that touches how the client behaves and is not needed to use any of these files.

## Caveats

This repo is heavy on purpose. 13,427 files, 7.3 GB. Clone it only when you want all of it, otherwise use the raw URLs above.

Names are CapCut's, not mine. Some are generic (`Curve`, `Head`, `Neck`), some are asset ids in camel case.

Effect packs are ByteDance assets. This repo distributes a copy of what your own installation downloaded. Check your own situation before mirroring it somewhere public.

Some packs reference fonts or models that live outside the pack. Those are in `tools.tar` or in the font library.

MIT covers the scripts in `harvest/` and `docs/`. It does not cover the effect packs.