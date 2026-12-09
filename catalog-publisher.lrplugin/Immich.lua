-- Immich album sync: every catalog collection becomes an Immich album holding
-- the photos' folders/ copies, which Immich reads as an external library.
-- Immich identifies those assets by path, so a re-publish (same path) keeps
-- the asset and everything attached to it.
--
-- Each collection is linked to its album by id: the links are stored in the
-- catalog (per service), so a renamed collection renames its album instead
-- of getting a new one, keeping the album's shares, settings and activity.
-- A collection without a link (or whose album is gone) adopts an existing
-- album with its name, else gets a new one.
--
-- Albums the plug-in creates carry MARKER as their description. Only those
-- are ever deleted, and only once no assets from outside the mirror remain.
-- An adopted album is never deleted.
-- Assets from outside the mirror are never removed from any album.

local LrHttp = import 'LrHttp'
local LrTasks = import 'LrTasks'
local LrDate = import 'LrDate'
local LrApplication = import 'LrApplication'

require 'CPUtil'
require 'CPJson'
require 'CatalogSync'

Immich = Immich or {}

local MARKER = 'Synced from Lightroom by Catalog Publisher'
local ALBUM_SEPARATOR = ' / '
local MAP_KEY = 'immichAlbums.'  -- + service id: catalog property, JSON { collectionId = albumId }
local PAGE_SIZE = 1000
local CHUNK = 500
local RETRY_SECONDS = 120     -- re-check unresolved photos this often ...
local MAX_RETRIES = 5         -- ... this many times, then every RETRY_LONG
local RETRY_LONG = 1800
local SCAN_SECONDS = 300      -- trigger a library scan at most this often
local THUMB_GRACE = 1800      -- an asset without a thumbnail for this long gets one requested

local state = Immich._state or {
	lastSig = {},      -- serviceId -> signature of the last fully synced state
	albumSigs = {},    -- serviceId -> { collectionId = signature }
	pending = {},      -- serviceId -> { sig, summary, retryAt, attempts }
	lastScan = {},     -- serviceId -> time of the last library scan request
	scanDenied = false,
	thumbSeen = {},    -- assetId -> when it was first seen without a thumbnail
	thumbAsked = {},   -- assetId -> true once a thumbnail was requested
	jobsDenied = false,
	lastError = nil,
}
Immich._state = state

local function trimSlash(p)
	return (tostring(p or ''):gsub('/+$', ''))
end

-- Connection settings for a service, or nil (and a reason) when off/incomplete.
function Immich.config(settings)
	if not CPUtil.setting(settings, 'cp_immichAlbums') then return nil, 'off' end
	if CPUtil.setting(settings, 'cp_mirrorFolders') == false then return nil, 'nofolders' end
	local url = trimSlash(CPUtil.setting(settings, 'cp_immichUrl')):gsub('/api$', '')
	local key = tostring(CPUtil.setting(settings, 'cp_immichApiKey') or ''):match('^%s*(.-)%s*$')
	local rootDir = trimSlash(CPUtil.setting(settings, 'cp_rootDir'))
	local immichRoot = trimSlash(CPUtil.setting(settings, 'cp_immichRoot'))
	if immichRoot == '' then immichRoot = rootDir end
	if url == '' or key == '' or rootDir == '' then return nil, 'incomplete' end
	return {
		url = url,
		key = key,
		rootDir = rootDir,
		immichRoot = immichRoot,
		foldersPrefix = immichRoot .. '/folders/',
	}
end

-- One API call. Returns (status, decodedBody); status is nil when the
-- server could not be reached, with an error message as second value.
local function request(cfg, method, path, body)
	local url = cfg.url .. '/api' .. path
	local headers = {
		{ field = 'x-api-key', value = cfg.key },
		{ field = 'Accept', value = 'application/json' },
		{ field = 'Content-Type', value = body and 'application/json' or 'skip' },
	}
	local resBody, resHeaders
	if method == 'GET' then
		resBody, resHeaders = LrHttp.get(url, headers, 30)
	else
		resBody, resHeaders = LrHttp.post(url, body and CPJson.encode(body) or '', headers, method, 30)
	end
	local status = resHeaders and tonumber(resHeaders.status)
	if not status then
		local err = resHeaders and resHeaders.error
		local msg = type(err) == 'table' and (err.name or err.nativeCode) or err
		return nil, 'cannot reach ' .. cfg.url .. (msg and (' (' .. tostring(msg) .. ')') or '')
	end
	local decoded = nil
	if type(resBody) == 'string' and resBody ~= '' then
		local ok, v = pcall(CPJson.decode, resBody)
		if ok then decoded = v end
	end
	return status, decoded
end

-- Like request(), but raises on anything other than a 2xx response.
local function call(cfg, method, path, body)
	local status, res = request(cfg, method, path, body)
	if not status then error(res, 0) end
	if status < 200 or status >= 300 then
		local msg = type(res) == 'table' and res.message or nil
		if type(msg) == 'table' then msg = table.concat(msg, '; ') end
		error(string.format('%s %s: HTTP %d%s', method, path, status,
			msg and (' ' .. tostring(msg)) or ''), 0)
	end
	return res
end

-- All assets matching a metadata search, following pagination. Sends the
-- pre-3.2 'page' field, then switches to 'cursor' if the server returns one.
local function searchAll(cfg, query)
	local items = {}
	query.size = PAGE_SIZE
	query.page = 1
	for _ = 1, 10000 do
		local res = call(cfg, 'POST', '/search/metadata', query)
		local assets = type(res) == 'table' and res.assets or nil
		if type(assets) ~= 'table' then break end
		for _, a in ipairs(assets.items or {}) do items[#items + 1] = a end
		if type(assets.nextCursor) == 'string' and assets.nextCursor ~= '' then
			query.page = nil
			query.cursor = assets.nextCursor
		elseif assets.nextPage ~= nil and tonumber(assets.nextPage) then
			query.page = tonumber(assets.nextPage)
		else
			break
		end
	end
	return items
end

-- Immich asset id by originalPath, for every asset under the folders/ mirror.
-- The path filter is a case-insensitive substring match on the server, so
-- results are narrowed to exact prefix matches here.
-- Also returns the mirror's assets that have no thumbnail yet.
local function mirrorIndex(cfg)
	local index, noThumb = {}, {}
	for _, a in ipairs(searchAll(cfg, { originalPath = cfg.foldersPrefix })) do
		local p = a.originalPath
		if type(p) == 'string' and type(a.id) == 'string'
			and p:sub(1, #cfg.foldersPrefix) == cfg.foldersPrefix then
			index[p] = a.id
			if not a.thumbhash then noThumb[#noThumb + 1] = a end
		end
	end
	return index, noThumb
end

-- Immich shows "error loading image" for an asset whose thumbnail was never
-- made (a scan that caught a file half written, a failed job). Ask it to
-- build the thumbnail for assets that have gone without one for a while,
-- once per asset. Needs the job.create permission on the API key.
local function healThumbnails(cfg, assets, now)
	if state.jobsDenied then return end
	local ids = {}
	for _, a in ipairs(assets) do
		local first = state.thumbSeen[a.id]
		if not first then
			state.thumbSeen[a.id] = now
		elseif now - first >= THUMB_GRACE and not state.thumbAsked[a.id] then
			ids[#ids + 1] = a.id
		end
	end
	if #ids == 0 then return end
	local status = request(cfg, 'POST', '/assets/jobs', { assetIds = ids, name = 'regenerate-thumbnail' })
	if status and status >= 200 and status < 300 then
		for _, id in ipairs(ids) do state.thumbAsked[id] = true end
		CPUtil.log(string.format('Immich: asked for thumbnails of %d asset(s) that had none', #ids))
	elseif status == 403 then
		state.jobsDenied = true
		CPUtil.log(string.format('Immich: %d asset(s) have no thumbnail and the API key cannot queue jobs'
			.. ' (add the job.create permission, or run "Regenerate thumbnails" in Immich)', #ids))
	end
end

local function albumAssets(cfg, albumId)
	return searchAll(cfg, { albumIds = { albumId } })
end

local function inChunks(ids, fn)
	for i = 1, #ids, CHUNK do
		local chunk = {}
		for j = i, math.min(i + CHUNK - 1, #ids) do chunk[#chunk + 1] = ids[j] end
		fn(chunk)
	end
end

-- photo localIdentifier -> path of its folders/ copy, from this service's
-- published folder collections; second value: the photos among them that
-- are marked for re-publishing (their copy may not be there yet)
local function folderCopies(service)
	local map, edited = {}, {}
	local function visitCollection(coll)
		CPUtil.breathe(5)
		LrTasks.pcall(function()
			local rp = CPUtil.relPathFor(coll)
			if type(rp) ~= 'string' or rp:sub(1, 8) ~= 'folders/' then return end
			for _, pp in ipairs(coll:getPublishedPhotos() or {}) do
				LrTasks.pcall(function()
					local rid = pp:getRemoteId()
					local photo = pp:getPhoto()
					if type(rid) == 'string' and rid ~= '' and photo and photo.localIdentifier then
						map[photo.localIdentifier] = rid
						if pp:getEditedFlag() then edited[photo.localIdentifier] = true end
					end
				end)
				CPUtil.breathe()
			end
		end)
	end
	local function visitSet(set)
		for _, c in ipairs(set:getChildCollections()) do visitCollection(c) end
		for _, s in ipairs(set:getChildCollectionSets()) do visitSet(s) end
	end
	LrTasks.pcall(function()
		for _, c in ipairs(service:getChildCollections()) do visitCollection(c) end
		for _, s in ipairs(service:getChildCollectionSets()) do visitSet(s) end
	end)
	return map, edited
end

-- Ask Immich to rescan the external library holding the mirror. Needs an
-- admin API key; without one, Immich's own scheduled scan picks files up.
local function requestScan(cfg, sid)
	if state.scanDenied then return end
	local now = LrDate.currentTime()
	if state.lastScan[sid] and now - state.lastScan[sid] < SCAN_SECONDS then return end
	state.lastScan[sid] = now
	local status, libs = request(cfg, 'GET', '/libraries')
	if status == 401 or status == 403 then
		state.scanDenied = true
		CPUtil.log('Immich: API key cannot list libraries (admin only);'
			.. ' new photos appear after Immich\'s own library scan')
		return
	end
	if status ~= 200 or type(libs) ~= 'table' then return end
	for _, lib in ipairs(libs) do
		for _, importPath in ipairs(lib.importPaths or {}) do
			local ip = trimSlash(importPath) .. '/'
			if cfg.foldersPrefix:sub(1, #ip) == ip then
				local s = request(cfg, 'POST', '/libraries/' .. lib.id .. '/scan')
				CPUtil.log('Immich: requested scan of library', tostring(lib.name), '->', tostring(s))
				break
			end
		end
	end
end

-- The collection -> album links of a service, from the catalog:
-- { [collectionLocalId as string] = albumId }. Empty when none are stored.
function Immich.albumMap(service)
	local catalog = LrApplication.activeCatalog()
	local key = MAP_KEY .. tostring(service.localIdentifier)
	local ok, raw = LrTasks.pcall(function() return catalog:getPropertyForPlugin(_PLUGIN, key) end)
	if not ok or type(raw) ~= 'string' or raw == '' then return {} end
	local okD, decoded = pcall(CPJson.decode, raw)
	if not okD or type(decoded) ~= 'table' then
		CPUtil.log('Immich: ignoring unreadable album links in the catalog:', tostring(decoded))
		return {}
	end
	local map = {}
	for k, v in pairs(decoded) do
		if type(v) == 'string' and v ~= '' then map[tostring(k)] = v end
	end
	return map
end

-- Store the links in the catalog (a write-access gate is needed for that).
-- Returns true when they were written, false (and why) when not.
function Immich.saveAlbumMap(service, map)
	local catalog = LrApplication.activeCatalog()
	local key = MAP_KEY .. tostring(service.localIdentifier)
	local encoded = CPJson.encode(map)
	if next(map) == nil then encoded = '' end
	local ok, err = LrTasks.pcall(function()
		catalog:withPrivateWriteAccessDo(function()
			catalog:setPropertyForPlugin(_PLUGIN, key, encoded ~= '' and encoded or nil)
		end, { timeout = 15 })
	end)
	if not ok then
		CPUtil.log('Immich: could not store album links in the catalog:', tostring(err))
		return false, tostring(err)
	end
	return true
end

-- Every album the API key can see, as Immich returns them. Raises on error.
function Immich.listAlbums(cfg)
	local albums = call(cfg, 'GET', '/albums') or {}
	local list = {}
	for _, a in ipairs(albums) do
		if type(a.id) == 'string' and type(a.albumName) == 'string' then list[#list + 1] = a end
	end
	return list
end

-- The name of a collection's album.
function Immich.albumName(entry)
	return table.concat(entry.names, ALBUM_SEPARATOR)
end

-- Desired albums: { [collectionId] = { name, paths } } with paths the
-- sorted list of Immich paths. Second value: the paths whose photo is
-- waiting to be (re-)published, as a set; Immich may not have those yet
-- and that is no reason to keep retrying.
local function desiredAlbums(service, settings, cfg)
	local copies, edited = folderCopies(service)
	local albums, optional = {}, {}
	for _, entry in ipairs(CatalogSync.albumEntries(settings)) do
		local seen, paths = {}, {}
		for _, photo in ipairs(entry.photos) do
			local rid = CPUtil.localPathFor(copies[photo.localIdentifier], cfg.rootDir)
			if rid and rid:sub(1, #cfg.rootDir + 1) == cfg.rootDir .. '/' then
				local p = cfg.immichRoot .. rid:sub(#cfg.rootDir + 1)
				if not seen[p] then
					seen[p] = true
					paths[#paths + 1] = p
				end
				if edited[photo.localIdentifier] then optional[p] = true end
			end
		end
		if #paths > 0 and entry.id then
			table.sort(paths)
			albums[tostring(entry.id)] = { name = Immich.albumName(entry), paths = paths }
		end
	end
	return albums, optional
end

-- One album's signature; a path waiting for publishing is marked so the
-- album is looked at again once the photo is out.
local function albumSignature(album, optional)
	local parts = { album.name }
	for _, p in ipairs(album.paths) do parts[#parts + 1] = optional[p] and (p .. '?') or p end
	return table.concat(parts, '\n')
end

local function sortedKeys(t)
	local keys = {}
	for k in pairs(t) do keys[#keys + 1] = k end
	table.sort(keys)
	return keys
end

local function signatureOf(albums, optional)
	local parts = {}
	for _, id in ipairs(sortedKeys(albums)) do
		parts[#parts + 1] = id .. '\n' .. albumSignature(albums[id], optional)
	end
	return table.concat(parts, '\n\n')
end

-- Re-check unresolved photos at the next cycle (called after a remote push).
function Immich.recheck()
	for _, p in pairs(state.pending) do p.retryAt = 0 end
end

-- Bring the Immich albums in line with the catalog's collections. Must run in
-- an async task with the destination mounted. force=true ignores the cached
-- state and checks every album. Returns a summary line, or nil when off.
function Immich.sync(service, settings, force)
	local cfg, why = Immich.config(settings)
	if not cfg then
		if why == 'incomplete' then return 'Immich: URL or API key missing' end
		if why == 'nofolders' then return 'Immich: album sync needs the Folders mirror' end
		return nil
	end
	local sid = tostring(service.localIdentifier)
	local now = LrDate.currentTime()

	local albums, optional = desiredAlbums(service, settings, cfg)
	local sig = signatureOf(albums, optional)
	local pending = state.pending[sid]
	if pending and pending.sig ~= sig then pending = nil end
	if force then
		state.albumSigs[sid] = {}
		pending = nil
	elseif sig == state.lastSig[sid] then
		return 'Immich: albums up to date'
	elseif pending and now < pending.retryAt then
		return pending.summary
	end
	local function retryLater(summary, after)
		state.lastSig[sid] = nil
		state.pending[sid] = {
			sig = sig,
			summary = summary,
			retryAt = now + (after or RETRY_SECONDS),
			attempts = (pending and pending.attempts or 0) + 1,
		}
		return summary
	end
	local albumSigs = state.albumSigs[sid] or {}
	state.albumSigs[sid] = albumSigs
	local map = Immich.albumMap(service)
	local newMap = {}

	local counts = { created = 0, renamed = 0, linked = 0, added = 0, removed = 0, deleted = 0,
		unresolved = 0, waiting = 0 }
	local unresolvedPaths = {}
	local ok, err = LrTasks.pcall(function()
		local existing = Immich.listAlbums(cfg)
		local byId, byName = {}, {}
		for _, a in ipairs(existing) do
			byId[a.id] = a
			local prev = byName[a.albumName]
			-- prefer an album the plug-in created over a same-named one
			if not prev or (a.description == MARKER and prev.description ~= MARKER) then
				byName[a.albumName] = a
			end
		end

		local index, noThumb = mirrorIndex(cfg)
		local function isMirror(asset)
			return type(asset.originalPath) == 'string'
				and asset.originalPath:sub(1, #cfg.foldersPrefix) == cfg.foldersPrefix
		end

		local claimed = {} -- albumId -> true once a collection owns it this round
		local desiredNames = {}
		for _, d in pairs(albums) do desiredNames[d.name] = true end
		for _, collId in ipairs(sortedKeys(albums)) do
			local desired = albums[collId]
			local name = desired.name
			-- the linked album first, then one with the collection's name
			local album = map[collId] and byId[map[collId]] or nil
			if album and claimed[album.id] then album = nil end
			if not album then
				local candidate = byName[name]
				if candidate and not claimed[candidate.id] then
					album = candidate
					counts.linked = counts.linked + 1
					CPUtil.log(string.format('Immich: linked collection "%s" to existing album "%s"',
						name, album.albumName))
				end
			end
			if album then claimed[album.id] = true end

			local albumSig = albumSignature(desired, optional)
			if not (album and albumSigs[collId] == albumSig) then
				local want, wantSet, missing = {}, {}, 0
				for _, p in ipairs(desired.paths) do
					local id = index[p]
					if id then
						if not wantSet[id] then
							wantSet[id] = true
							want[#want + 1] = id
						end
					elseif optional[p] then
						counts.waiting = counts.waiting + 1
					else
						missing = missing + 1
						if #unresolvedPaths < 5 then unresolvedPaths[#unresolvedPaths + 1] = p end
					end
				end
				counts.unresolved = counts.unresolved + missing

				if not album then
					if #want > 0 then
						local created = call(cfg, 'POST', '/albums', {
							albumName = name,
							description = MARKER,
							assetIds = want,
						})
						counts.created = counts.created + 1
						counts.added = counts.added + #want
						if type(created) == 'table' and type(created.id) == 'string' then
							created.albumName = name
							album = created
							byId[album.id] = album
							claimed[album.id] = true
						end
					end
				else
					if album.albumName ~= name then
						call(cfg, 'PATCH', '/albums/' .. album.id, { albumName = name })
						CPUtil.log(string.format('Immich: renamed album "%s" to "%s"', album.albumName, name))
						album.albumName = name
						counts.renamed = counts.renamed + 1
					end
					local have, toRemove = {}, {}
					for _, a in ipairs(albumAssets(cfg, album.id)) do
						have[a.id] = true
						if isMirror(a) and not wantSet[a.id] then toRemove[#toRemove + 1] = a.id end
					end
					local toAdd = {}
					for _, id in ipairs(want) do
						if not have[id] then toAdd[#toAdd + 1] = id end
					end
					inChunks(toAdd, function(ids)
						call(cfg, 'PUT', '/albums/' .. album.id .. '/assets', { ids = ids })
					end)
					inChunks(toRemove, function(ids)
						call(cfg, 'DELETE', '/albums/' .. album.id .. '/assets', { ids = ids })
					end)
					counts.added = counts.added + #toAdd
					counts.removed = counts.removed + #toRemove
				end
				if missing == 0 and album then
					albumSigs[collId] = albumSig
				else
					albumSigs[collId] = nil
				end
			end
			if album then newMap[collId] = album.id end
		end

		-- albums the plug-in created that no collection owns any more (a spare
		-- one still carrying a collection's name is left alone, never deleted)
		for _, a in ipairs(existing) do
			if a.description == MARKER and not claimed[a.id] and not desiredNames[a.albumName] then
				local toRemove, others = {}, 0
				for _, asset in ipairs(albumAssets(cfg, a.id)) do
					if isMirror(asset) then
						toRemove[#toRemove + 1] = asset.id
					else
						others = others + 1
					end
				end
				if others == 0 then
					call(cfg, 'DELETE', '/albums/' .. a.id)
					counts.deleted = counts.deleted + 1
				else
					inChunks(toRemove, function(ids)
						call(cfg, 'DELETE', '/albums/' .. a.id .. '/assets', { ids = ids })
					end)
					counts.removed = counts.removed + #toRemove
				end
			end
		end

		healThumbnails(cfg, noThumb, now)
	end)

	if not ok then
		local msg = tostring(err)
		if msg ~= state.lastError then
			CPUtil.log('Immich sync failed:', msg)
			state.lastError = msg
		end
		return retryLater('Immich: ' .. msg)
	end
	state.lastError = nil

	-- remember the links; a link to an album that is gone is dropped with it
	if CPJson.encode(newMap) ~= CPJson.encode(map) then
		Immich.saveAlbumMap(service, newMap)
	end

	local changes = string.format('%d album(s) created, +%d/-%d photos, %d album(s) deleted',
		counts.created, counts.added, counts.removed, counts.deleted)
	if counts.renamed > 0 then changes = changes .. string.format(', %d renamed', counts.renamed) end
	if counts.linked > 0 then changes = changes .. string.format(', %d linked', counts.linked) end
	if counts.created + counts.added + counts.removed + counts.deleted + counts.renamed + counts.linked > 0 then
		CPUtil.log('Immich [' .. service:getName() .. ']:', changes)
	end

	local waiting = counts.waiting > 0
		and string.format(' (%d photo(s) not published yet)', counts.waiting) or ''
	if counts.unresolved > 0 then
		-- published but not imported by Immich yet (or trashed/locked there):
		-- quick retries first, then a slow cadence until they turn up
		local attempts = pending and pending.attempts or 0
		local summary = string.format('Immich: %d photo(s) not imported by Immich yet, retrying%s',
			counts.unresolved, waiting)
		if attempts < MAX_RETRIES then
			LrTasks.pcall(function() requestScan(cfg, sid) end)
			return retryLater(summary)
		end
		if attempts == MAX_RETRIES then
			CPUtil.log(string.format('Immich: %d photo(s) still missing in Immich after %d checks;'
				.. ' checking every %d min from now on and after each push, e.g. %s',
				counts.unresolved, MAX_RETRIES, RETRY_LONG / 60, table.concat(unresolvedPaths, ', ')))
		end
		return retryLater(summary, RETRY_LONG)
	end
	state.lastSig[sid] = sig
	state.pending[sid] = nil
	return 'Immich: ' .. changes .. waiting
end

-- Check URL and API key; returns (ok, message). Must run in an async task.
function Immich.testConnection(settings)
	local cfg, why = Immich.config(settings)
	if not cfg then
		if why == 'off' then return false, 'Immich album sync is turned off.' end
		if why == 'nofolders' then return false, 'Immich album sync needs the Folders mirror turned on.' end
		return false, 'Fill in the Immich URL and API key.'
	end
	local status, res = request(cfg, 'GET', '/users/me')
	if not status then return false, res end
	if status == 401 then return false, 'Immich rejected the API key (HTTP 401).' end
	if status ~= 200 or type(res) ~= 'table' then
		return false, 'Unexpected response from Immich (HTTP ' .. tostring(status) .. ').'
	end
	local ok, found = LrTasks.pcall(function()
		local items = call(cfg, 'POST', '/search/metadata',
			{ originalPath = cfg.foldersPrefix, size = 1, page = 1 })
		return items and items.assets and items.assets.items and #items.assets.items > 0
	end)
	local lines = { 'Connected as ' .. tostring(res.name or res.email) .. '.' }
	if not ok then
		lines[#lines + 1] = 'Searching assets failed: ' .. tostring(found)
	elseif found then
		lines[#lines + 1] = 'Immich has photos under ' .. cfg.foldersPrefix .. '.'
	else
		lines[#lines + 1] = 'No photos found under ' .. cfg.foldersPrefix .. ' yet. Check the'
			.. ' path Immich sees and that the external library includes it'
			.. ' (fine if nothing has been published or scanned yet).'
	end
	return ok, table.concat(lines, '\n')
end

return Immich
