# Lightroom Catalog Publisher

A Lightroom Classic plug-in that keeps a rendered copy of your catalog on
disk, mirroring your folder and collection structure:

```
<destination>/folders/<your folder hierarchy>/photo.jpg
<destination>/collections/<your collection hierarchy>/photo.jpg
```

It runs as a publish service. Edits are re-published automatically once you
stop editing, and photos removed from a folder or collection are removed from
the mirror. That makes the destination a good source for a photo server
such as Immich, a NAS share, or anything else that reads plain JPEGs.

Highlights:

- Automatic, debounced publishing of edits, new photos, moves and renames
- Choose which source folders to publish, exclude folders or
  collections by pattern, or publish only picks
- Optional symlinks so `collections/` doesn't duplicate `folders/` (macOS)
- Optional camera-JPEG passthrough for unedited RAW+JPEG photos; videos
  go along as their original files
- Optional Immich album sync: collections become Immich albums of the
  published photos, with no duplicate files
- Copes with an unmounted NAS: it pauses and resumes on its own
- Extras: stack bursts already in the catalog, and a card import that
  stacks bursts at import time (Sony maker notes via ExifTool)

## Install

1. Download `catalog-publisher-<version>.lrplugin.zip` from the
   [latest release](../../releases/latest) and unzip it.
2. Lightroom Classic → **File → Plug-in Manager → Add** → select the
   `catalog-publisher.lrplugin` folder.
3. In the **Publish Services** panel (left side of the Library module), click
   **Set Up…** next to *Catalog Publisher*.
4. In the *Catalog Publisher* section: choose the **Destination** folder,
   leave **Auto-publish** enabled, and pick the check interval (default 60 s).
   Pick your file format/quality/sizing in the standard sections below.
   Optionally enable **Symlink collections/** (macOS only): the
   `collections/` tree then contains relative symlinks into `folders/`
   instead of duplicate rendered files — a photo in many collections costs
   disk space only once, and an edit only renders once. A repair pass marks
   photos whose file/symlink went missing (e.g. after a folder rename) for
   automatic republish; it runs after folder changes and about once an hour
   (or on **Sync Structure Now**), since it has to look at every published
   file.
5. Click **Save**.

Within about one interval, the plugin creates two published sets — *Folders*
and *Collections* — mirroring your library, and starts publishing.

## SOOC passthrough (optional)

Enable **"Use camera JPEG for unedited photos"** in the service settings if
you shoot RAW+JPEG (imported as pairs, JPEG as sidecar). Photos with no
develop adjustments then publish the camera JPEG — as a symlink to the
sidecar when the destination shares a volume with the originals (zero extra
space), otherwise as a copy. As soon as a photo has develop adjustments (or
a crop), it publishes the Lightroom render instead; resetting it switches
back on the next republish. JPEG-only photos link to the original file
itself. Notes:

- The camera JPEG is used as-is: publish file settings (format, quality,
  sizing) don't apply to passthrough photos, and output renaming still does.
- SOOC symlinks point outside the mirror (into the originals). If a
  consumer of the mirror can't see the originals (e.g. an Immich/Docker
  container that only mounts the mirror), either mount the common parent
  and keep the import path on the mirror, or enable **"as copies, not
  symlinks"** for a self-contained mirror at the cost of duplicating the
  camera JPEGs.
- Passthrough photos are not rendered at all, so a large import of
  unedited RAW+JPEG pairs publishes in seconds rather than minutes.
- Sidecar JPEGs become load-bearing: don't delete them, or passthrough
  photos fall back to Lightroom renders on their next republish.

## Edited videos (optional)

Lightroom keeps the camera original of a video; the version you cut in
DaVinci Resolve (or anything else) lives next to it. Export the edit into
the original's folder, named like the original plus the **Edited video
suffix** from the service settings (`_edit` by default): `C0012_edit.mov`
beside `C0012.MP4`, any video extension. The plugin then publishes the
edit in the original's place, under the original's name with the edit's
extension, and the original stays what Lightroom shows. Nothing to
import, stack or re-collect.

- The published copy gets the original's QuickTime dates, GPS and camera
  written in with ExifTool (the path from the Stack Bursts settings), so
  Immich files it on the day it was shot instead of the day it was
  exported. Without ExifTool the edit still publishes, with its own
  dates.
- A re-export is noticed: every few minutes (and on every hourly full
  check or **Sync Structure Now**) the plugin compares each edit with its
  published file and republishes those whose edit is newer. Deleting the
  edit republishes the original.
- Edits are always copied, never symlinked, so the mirror stays
  self-contained. The check needs the destination mounted; with a remote
  destination only, re-exports are picked up once it is mounted again.
- Renaming the original in Lightroom breaks the pairing until the edit is
  renamed too, as with sidecar JPEGs.
- Clear the suffix to turn this off; videos already published as their
  edit stay that way until they republish.

## Publishing only some source folders

**Only photos under** in the service settings takes absolute source paths
(one per line, or use **Add…**), e.g. `/Volumes/footage`. When set, only
photos whose original file is stored inside one of them are published:
the `folders/` side mirrors just those folders (keeping their usual path
under the catalog's root folder), and `collections/` only contains their
photos — a collection holding nothing but local photos isn't published.
Leave it empty to publish the whole catalog. Matching is case-insensitive.

Setting or narrowing it removes everything that falls outside from the
destination on the next sync.

## Where folders land in the mirror

By default a folder mirrors below the name of its catalog root folder,
which is whatever folder was chosen as the import destination: a root
`2026` at `/Volumes/footage/originals/2026` gives
`folders/2026/2026-09-07`, while photos imported into
`~/Pictures/2026/2026-10-14` with `Pictures` as the root give
`folders/Pictures/2026/2026-10-14`. When your roots sit at different
depths like this, set **Mirror folders relative to** to the folders the
mirror paths should start below (one per line, or **Add…**), e.g.
`/Volumes/footage/originals` and `~/Pictures`. A folder inside one of
them mirrors as its path below that base, so both examples land in
`folders/2026/…` and a new year needs no attention on either side.
Folders outside every base keep the default. Matching is
case-insensitive, and **Exclude** patterns match the resulting paths.

Changing this moves the files already published on the destination (in
the staging folder, on the share, or on the remote host) and re-points
the published photos; nothing is rendered or copied again. A folder's
stored path only switches once all of its files have moved, so an
unmounted or unreachable destination just delays the move to a later
sync. A file whose new name is already taken stays where it is until
that photo republishes. Immich sees moved files as new assets on its
next library scan, and album sync adds them back.

## Publishing only picks

Enable **Only publish photos flagged as picks** in the service settings
to publish just the photos flagged as Pick (`P`). Unflagged and rejected
photos are left out of `folders/`, `collections/` and Immich albums
alike, and a folder or collection without picks isn't published. Flag
changes take effect on the next sync: unflagging a published photo
removes it from the destination.

## Immich albums (optional)

With [Immich](https://immich.app), folders are storage and collections are
albums. Enable **Sync collections to Immich albums** in the service
settings' *Immich Albums* section and the plug-in turns every Lightroom
collection into an Immich album instead of writing `collections/` files:

1. In Immich, add an external library whose import path is the
   destination's `folders/` directory as Immich sees it, e.g.
   `/mnt/processed/folders`. Owner: the user the API key belongs to.
2. Create an API key in Immich (**Account Settings → API Keys**) with at
   least `album.read`, `album.create`, `album.update`, `album.delete`,
   `albumAsset.create`, `albumAsset.delete` and `asset.read`. Add
   `job.create` and the plug-in
   can also ask Immich to build thumbnails for assets that never got one
   (the ones Immich shows as "error loading image").
3. In the service settings, enter the server URL, the API key, and the
   **Destination in Immich**: the destination folder's path inside the
   Immich container (leave empty when it's the same path). **Test
   Connection** checks all three.

Each album holds the photos' `folders/` copies, so a photo exists once in
Immich no matter how many collections it's in. Album names follow the
collection hierarchy, e.g. `Trips / Japan`, since Immich has no nested
albums. Re-publishing an edit overwrites the file at the same path, so
Immich keeps the asset with its faces, favorites and comments.

Each collection is linked to its album by id, and the links are stored in
the catalog (per publish service), so renaming or moving a collection
renames its album rather than replacing it: the album keeps its shares,
shared links, settings and activity. A collection without a link, or whose
album is gone from Immich, adopts an album with its name if there is one
and otherwise gets a new one. **Catalog Publisher: Link Immich Albums…**
shows the links and lets you set them by hand, e.g. after restoring a
catalog from before the links existed or re-creating a collection: pick
the album for each collection and the next sync renames it to the
collection's name and fills it. One album per collection.

The sync runs after each publish cycle and only talks to Immich when
collection membership changed; **Sync Structure Now** forces a full
check (e.g. to recreate an album you deleted in Immich). Photos Immich
hasn't imported yet are retried every two minutes, after a few tries every
half hour, and right after a remote push. With an admin API key the
plug-in also asks Immich to rescan the library; otherwise they show up
after Immich's own scheduled scan. Photos that are still waiting to be
published are not counted as missing.

What the plug-in touches:

- Albums it creates are marked with the description *Synced from
  Lightroom by Catalog Publisher*. When their collection goes away they
  are deleted, unless you added photos from outside the mirror; then only
  the mirror's photos are removed. A marked album that no collection is
  linked to but that still carries a collection's name is left alone.
- An existing album with the same name as a collection is adopted, and
  never deleted.
- Photos from outside the mirror (e.g. phone uploads) are never removed
  from any album, so you can mix them into synced albums.

Turning this on removes the `collections/` tree from the destination on the
next sync. It needs the Folders mirror; the Exclude and *Only photos
under* settings apply to albums too. The API key is stored in the
publish service settings in the catalog, like the other settings.

## Excluding collections and folders

The **Exclude** field in the service settings takes comma-separated
patterns, matched case-insensitively against each collection's or folder's
mirror path (with or without the `collections/`/`folders/` prefix); `*` is a
wildcard. A pattern matching a set/folder excludes its whole subtree.
Examples:

- `Clients` — skip the top-level "Clients" set/folder
- `collections/Clients` — same, but only on the collections side
- `*/Rejects` — skip anything named "Rejects" one level deep; use
  `*/Rejects, Rejects` to catch it at any top level too
- `*private*` — skip any path containing "private"

Excluding something already published removes its mirrored collection and
deletes its files from the destination on the next sync.

Instead of typing patterns, you can select folders/collections in the
Library sidebar (or mirrored collections in the Publish Services panel) and
run **Library → Plug-in Extras → Catalog Publisher: Exclude Selected**; with
no source selected it excludes the active photo's folder. These exclusions
are stored in the plug-in preferences (the SDK can't write service
settings) and merge with the Exclude field. Review or remove them via
**Catalog Publisher: Manage Exclusions…** — removing one re-publishes that
folder/collection on the next sync. Note they apply to all Catalog
Publisher services, unlike the per-service Exclude field. The plug-in's
own **Catalog Publisher** collection set (its Previous Import, see below)
is never mirrored.

## How auto-publish works

- A background task wakes every *interval* seconds, re-syncs the mirror
  (new/removed/moved photos, new collections), and looks for pending changes.
- Pending changes are only published once they have been **stable for one full
  interval** (no further edits), so rapid editing doesn't thrash your machine.
  If you keep editing continuously, publishing happens anyway after ~10
  intervals as a backstop.
- Develop edits always trigger re-publish. Metadata re-publish triggers:
  rating, label, title, caption, keywords, GPS, capture date.
- Files are written in batches: a collection's photos are checked, linked,
  copied and moved by a handful of shell jobs rather than several commands
  per photo. The jobs run in the background and the plug-in waits by
  yielding, so Lightroom stays usable while a batch is written, and it keeps
  rendering meanwhile. The catalog walks yield regularly for the same
  reason. The log
  records each published collection with its counts and duration, and any
  cycle slower than 10 s with a breakdown (sync, pending scan, publish,
  Immich), so a slow setup shows where the time goes.
- Each file in a batch is recorded as soon as it is written. If a batch goes
  10 minutes without finishing a file (a network volume that stopped
  responding), the job is killed, what it wrote stays published, and the
  rest of the collection stays pending for the next cycle; a retry never
  redoes files that made it. A publish that makes no progress for 15
  minutes is aborted the same way, and nothing new is started until
  Lightroom has ended it, so stalled publishes cannot pile up behind each
  other. The hourly file check is skipped (and logged) when it takes more
  than 3 minutes.
- The symlink/SOOC repair pass checks every published file about once an
  hour and only the `collections/` links right after a folder-side change.
  A file that is still missing after two republishes is left alone (and
  logged) instead of being republished every cycle; a passthrough link whose
  original sits on an unmounted volume is left alone too.

## Remote destination (rsync over SSH)

A destination on a NAS is fine as a mounted share at home, but over the
internet a mount is the wrong tool: every file becomes a chain of small
requests that each wait for the other end, and a bad night can take hours
per collection. For that case, set **Push to host** and **path** in the
publish service settings: the share's host (a name from `~/.ssh/config` or
`user@host`) and the destination's path on that host. The destination
itself stays the mounted share, and the plug-in picks the way in by itself:

- **Share mounted**: everything works as before, written straight to the
  share. Nothing is staged.
- **Share not mounted**: photos are published into the **staging folder**
  on the Mac (by default `Catalog Publisher Staging` in Pictures, or any
  folder you choose), laid out like the destination, and after each cycle
  the folder is pushed to `<host>:<path>` with `rsync` over SSH. rsync
  streams the files at the link's real speed. A transfer that is cut off
  leaves nothing behind under the file's final name (so nothing reading the
  share picks up a half file) and starts that file over next time. A file
  leaves the staging folder once it has arrived, so
  the folder only ever holds what is waiting to go out. Publishing works
  with no connection at all; the files wait until the host is reachable.
- **Share mounted again** (back home): whatever is still waiting in the
  staging folder is moved onto the share directly, folder to folder, and
  queued deletions are applied there, in the same small runs with the same
  progress bar. The host does not have to answer for this, so a jump host
  or VPN that is down at home never holds back the files staged on the road.
- Files are written world-readable (mode 644) whichever way they go, so
  another account on the host (an Immich container, say) can read them.
- Published photos always record their path on the share, so switching
  between the two does not republish anything. Deletions and renames made
  while unmounted are queued in `.cp-remote-deletes` inside the staging
  folder and applied on the host before the next push; a file deleted
  while a copy of it is still waiting in staging is dropped from staging
  too. Empty directories are pruned on both sides.
- While unmounted, the "does this file already exist" questions are
  answered from the staging folder and a listing of the remote tree (`find`
  over SSH, saved in `.cp-remote-index`); the hourly repair pass uses a
  fresh listing. Empty files and files dated 1970 (the remains of a copy
  that died half way) are left out of the listing, so the repair pass
  publishes them again; empty files and temp files older than a day are
  removed from the host. When the host is unreachable the saved listing is
  used and the pass is skipped if it cannot be answered.
- Photos whose originals sit on a volume that is not mounted (originals kept
  on the NAS, say) cannot be rendered while away. The pending scan leaves
  them out, so a collection made only of them is not handed to Lightroom at
  all and no "originals missing" dialog appears; the cycle summary counts
  them. A collection that mixes offline and reachable originals still
  publishes, and Lightroom then asks about the offline ones once; tick
  "Don't show again" there and it proceeds on its own. Either way the
  offline photos stay pending and publish on the next cycle at home.
- Immich's **Destination in Immich** does not change: the files land in the
  same place either way.
- A push runs in a task of its own with its own progress bar, so a transfer
  that takes hours does not hold up syncing and publishing; new files simply
  join the next push. The files go in small runs of rsync (a few photos, or
  a single video), each one a step of the bar, and a run's files leave the
  staging folder once rsync has
  confirmed them, so cancelling or losing the link costs at most one run.
  Only one push runs at a time per staging folder, also across plug-in
  reloads. A dead link ends a run through rsync's own I/O timeout and the
  next cycle picks up where it stopped.
- The progress bar shows the file being sent, the rate and the time left.
  When a push cannot get through, the plug-in says why in words (login
  refused because the key is not available, host name does not resolve, no
  connection, host key not trusted, ...): a bezel when the reason first
  appears or changes, and a line in the progress area, "N file(s) waiting
  for <host>: <reason>", that stays until the push gets through. Its X
  hides it until the reason changes. Nothing is lost meanwhile; the files
  wait in the staging folder.
- **Catalog Publisher: Push to Remote Now** starts a push without waiting for
  the next cycle and reports the outcome in a dialog (a bezel when all went
  through); the cycle summary reports pushes and the log records each one.

Requirements: `rsync` on the host, and SSH access that works without a
prompt (the push runs with `BatchMode=yes`; the plug-in uses the SSH agent
it finds, since Lightroom has none in its environment). The **Test** button
next to the host field checks both. When the host is not reachable, files
wait in the staging folder and the cycle summary says so. Symlink mode works
on the remote side (links are sent as links); SOOC passthrough always stores
copies when a host is configured, since a link to an original on the Mac
would dangle on the host.

## Menu commands (Library → Plug-in Extras area of the Library menu)

- **Catalog Publisher: Sync Structure Now** — immediately mirror
  folders/collections into the publish service.
- **Catalog Publisher: Publish Pending Now** — publish everything pending
  right now, skipping the debounce.

## Stacking bursts already in the catalog

**Library > Plug-in Extras > Catalog Publisher: Stack Bursts…** turns
continuous-drive bursts among photos that are already in the catalog into
regular Lightroom stacks, collapsed to one thumbnail each, so every burst
can be reviewed on its own (select the stack, press N for Survey, P the
keeper, X the rest, then Delete Rejected Photos). Use it for imports done
through Lightroom's own Import dialog; Import from Card (below) stacks at
import time and doesn't need this. It works on the Previous Import by
default (Lightroom's own, or, when that is empty, the plug-in's **Catalog
Publisher › Previous Import** collection), or on the current selection,
and only looks at raw files so RAW+JPEG pairs are counted once. Single
shots are left alone.

Burst membership comes from the Sony maker notes (`Sony:ReleaseMode`,
`Sony:SequenceImageNumber`, `SubSecTimeOriginal`), which the Lightroom SDK
cannot read, so [ExifTool](https://exiftool.org) is required (Homebrew:
`brew install exiftool`). It runs once per command over all files with an
argfile and `-fast`, so reads stay small even over a NAS. Verified on an
A6700: the sequence counter runs 1, 2, 3… within a burst and restarts at 1
on the next burst; a frame whose ReleaseMode is not Continuous is a single
shot. When the counter is missing (other cameras), frames closer together
than the configured time gap are grouped instead. Already-culled sets
group less reliably: once frames are deleted the counter alone can't
separate two adjacent bursts, so a pause longer than twice the time-gap
setting also starts a new burst.

The SDK cannot create stacks for existing photos, so the plugin selects
each burst's frames in its folder and invokes Lightroom's own **Photo >
Stacking > Group into Stack** via System Events (macOS only), then
**Collapse All Stacks**. The first run triggers macOS prompts to let
Lightroom control System Events; if nothing happens, add Adobe Lightroom
Classic under System Settings > Privacy & Security > Accessibility (and
Automation). Lightroom must not have a modal dialog open, and the Library
grid must not filter out burst frames, or those bursts are reported as
skipped. Bursts that are already stacked are left alone on re-runs.
**Photo > Stacking > Auto-Stack by Capture Time** remains a manual
alternative that needs no permissions. The SDK also offers no
import-completed hook, which is why this is a menu command.

## Importing from a card with bursts stacked

**Library > Plug-in Extras > Catalog Publisher: Import from Card…** is a
plug-in driven import that replaces the Import dialog for the "copy, apply
presets, stack bursts" case. Stacks can only be created by the SDK at the
moment a photo is added (`catalog:addPhoto` with a stack anchor), so this
is the one way to get real stacks without UI scripting.

What it does, all configurable in its dialog and remembered between runs:

- **Catalog Publisher: Push to Remote Now** — push the staging folder to the
  remote destination right away (see above).
- **Source**: memory cards (volumes with a `DCIM` folder) are detected and
  offered. On a card the import scans `DCIM` and `PRIVATE/M4ROOT/CLIP`
  (where Sony cameras keep their video clips) and nothing else, so the
  card's own thumbnails and database files stay out; any other folder is
  scanned whole.
- **Destination** root, picked from the catalog's top-level folders (the
  same list as the Folders panel, mounted ones first) or any folder via
  Choose…, plus a **folder pattern** built from the capture date
  (strftime, default `%Y/%Y-%m-%d`). Both are remembered between runs.
- **Develop preset** and **metadata preset** applied on add, picked from
  your preset folders (Lightroom 12.5+). **With flash** picks a different
  develop preset for photos whose EXIF Flash tag says the flash fired
  (read with ExifTool); leave it at *Same as without flash* to use one
  preset for everything.
- **Bursts**: raws are grouped exactly as in Stack Bursts (same ExifTool
  path and time-gap settings) and frames 2..n are added stacked under
  frame 1 in capture order. Optionally collapse the new stacks afterwards
  (that part goes through System Events like Stack Bursts).
- **Files**: raws, JPEG, HEIF (.hif) and MP4/MOV are copied, plus .xmp
  sidecars. Videos are dated by their CreateDate converted to the time
  zone of the stills on the card (they carry no DateTimeOriginal) and get
  the metadata preset but no develop preset; a clip's own XML sidecar is
  left on the card. Cameras store a video's QuickTime dates in UTC and
  Lightroom takes them as they are and cannot edit them, which puts a clip
  hours away from the stills shot around it, so the import writes the
  wall-clock time in that zone into the copy's QuickTime dates with
  ExifTool before adding it, plus the zone itself in the CreationDate tag
  so Immich files the clip on the same day (the card keeps the untouched
  original). The zone comes from the stills' OffsetTimeOriginal, not from
  the Mac, so a card imported after flying home still lands on the days
  it was shot; with no stills on the card the Mac's zone is used. A JPEG next to a raw of the
  same name is copied as a sidecar
  and not added separately unless you tick that option. When the raw gets
  a develop preset the JPEG is left on the card instead: the camera
  rendition only serves unedited photos (see the passthrough option
  above), and a preset makes every photo edited. Files already
  present at the destination with the same size are skipped, and files
  already in the catalog are not added twice, so re-running is safe.

Compared to Lightroom's Import dialog this does not build previews up
front, rename files, make a second copy, or run duplicate detection across
other folders. Photos are added in place ("Add without moving") after the
copy, so the destination must be reachable (a NAS has to be mounted).
Whether Lightroom treats the copied JPEG as a sidecar follows its own
preference "Treat JPEG files next to raw files as separate photos".

Photos added this way never appear in Lightroom's own **Previous Import**
(only Lightroom's importer fills that special collection), so the plug-in
keeps its own: after each import the regular collection **Catalog
Publisher › Previous Import** holds exactly what that import added, and
Stack Bursts falls back to it. The collection set is never mirrored into
the publish service. The same list, with the source, destination,
counts and the files copied, is written to `last-import.json` in a
`<catalog name> Catalog Publisher` folder next to the catalog file.

**Catalog Publisher: Undo Last Import…** reads that record, shows the
Previous Import collection with those photos selected (select-all there,
so collapsed stacks hide nothing), asks, and removes them from the
catalog with the SDK's own remove command (Lightroom 14.3+; older
versions get **Photo > Remove Photos from Catalog** driven via System
Events like stacking). Lightroom may ask once more. When the photos are
gone it offers to move the files the import copied for them (raws plus
their JPEG/XMP sidecars, matched by name against the record's file list)
to the Trash; files of photos that were already in the catalog are never
touched, and folders are left in place. Photos removed by hand before are
skipped, and if a Library filter keeps some from being selected the
command stops instead of removing a part.

Like Lightroom's importer, this re-imports photos you culled after an
earlier import from the same card: once they are deleted nothing in the
catalog marks their files as seen. Format the card after culling (or use
Undo Last Import, then re-import once the card is cleaned up).

## Notes & limitations

- The published collections are managed by the plugin: don't rename or
  reorganize them in the Publish Services panel — the next sync will put
  everything back to match your library. Change your library structure
  instead.
- Renaming a library collection/folder is treated as delete + create: files
  re-render under the new path and the old ones are removed.
- Smart collections are mirrored by their current contents.
- Videos are published as their original files (or their edit, see
  *Edited videos*), never transcoded: copied, or symlinked when SOOC
  passthrough is on and set to symlinks (a link to an original outside
  the mirror is never pushed to a remote). Untick **Include videos** in
  the service settings to leave them out. Immich albums get them like any
  other file in the mirror.
- If the destination is not reachable (NAS or external drive not mounted),
  the plugin skips that service entirely — no sync, no publishing, no
  errors — and resumes on the next poll after it is mounted again. A manual
  publish from the panel leaves the photos pending and shows a brief
  "destination not mounted" bezel instead of an error dialog.
- Symlink mode: links are relative, so the whole destination folder can be
  moved or synced as-is (as long as the target preserves symlinks — some
  cloud-sync tools upload the linked file content instead). Network volumes
  mounted via SMB usually refuse symlink creation from macOS; the plugin
  then logs a warning once and stores real files instead. For a NAS
  destination, publish to a local folder and rsync (over SSH) to the NAS to
  keep the links. If a
  collections/ entry publishes before its folders/ copy exists (first
  publish ordering, manual publish from the panel), it falls back to a real
  file and becomes a symlink the next time that photo republishes. Turning
  symlink mode on later converts files to links as photos get edited, not
  all at once — use "Mark to Republish" on a collection to force it.
- If two photos would produce the same filename in the same directory (e.g.
  same-named files from different folders in one collection, or virtual
  copies), the later one gets a stable `-lrid<id>` suffix so nothing is
  overwritten. If the conflict goes away, the suffixed file migrates back to
  the plain name on its next re-publish.
- Sync changes appear in Lightroom's Undo history as "Catalog Publisher
  Sync"; be aware of this when hitting Cmd-Z right after a sync ran.
- Logs: `~/Library/Logs/Adobe/Lightroom/LrClassicLogs/CatalogPublisher.log`.
- Large catalogs: each cycle queries folder/collection membership. If cycles
  feel heavy, check the `cycle took` lines in the log for the slow phase and
  raise the interval in the publish service settings.

## Development

The plug-in is plain Lua, loaded directly from `catalog-publisher.lrplugin`;
there is no build step. Add the folder from your checkout through the
Plug-in Manager and use **Reload Plug-in** after changes. Logs go to
`~/Library/Logs/Adobe/Lightroom/LrClassicLogs/CatalogPublisher.log`.

The API reference and SDK guide come from Adobe's
[Lightroom Classic SDK](https://developer.adobe.com/lightroom-classic/).
It isn't redistributable, so it isn't part of this repository: download
it and unpack it into the repo root if you want it nearby (`LrC_*_SDK/`
is git-ignored).

CI syntax-checks every Lua file with Lua 5.1, the version Lightroom uses.

## Releasing

Create a release in GitHub's UI (**Releases → Draft a new release**) with a
new tag of the form `vX.Y.Z` and publish it. CI then writes the version
into `Info.lua`, zips the plug-in together with this README, and attaches
the zip to the release.
