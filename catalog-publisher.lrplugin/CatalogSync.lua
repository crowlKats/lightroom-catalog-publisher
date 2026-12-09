-- Mirrors the catalog's folder tree and collection tree into a Catalog Publisher
-- publish service, as two top-level published collection sets: 'Folders' and
-- 'Collections'. Each mirrored collection stores its on-disk relative path
-- ('folders/...' or 'collections/...') in its collection settings.

local LrApplication = import 'LrApplication'
local LrPathUtils = import 'LrPathUtils'
local LrTasks = import 'LrTasks'

require 'CPUtil'
require 'RemotePush'

CatalogSync = CatalogSync or {}

local FOLDERS_TITLE = 'Folders'
local COLLECTIONS_TITLE = 'Collections'

-- Self-heal bookkeeping: how often each published file has been re-marked
-- for republish this session. A file that is still missing after being
-- republished must not be re-marked every time (that republishes the whole
-- set over and over); after MAX_HEALS the plug-in leaves it alone and says so.
local healCounts = {}
local MAX_HEALS = 2
local lastMoveNotice = 0 -- when files waiting to move were last logged
local MOVE_NOTICE_EVERY = 1800

local function keyFor(names)
	return table.concat(names, '\0')
end

local function copyAppend(t, v)
	local r = {}
	for i, x in ipairs(t) do r[i] = x end
	if v ~= nil then r[#r + 1] = v end
	return r
end

-- Add one entry per non-empty catalog collection, keyed by its names
-- (rootNames followed by the collection-set path and collection name).
local function addCollectionEntries(catalog, desired, excludes, rootNames)
	local function walkContainer(container, parentNames, parentRel)
		local okSets, sets = LrTasks.pcall(function() return container:getChildCollectionSets() end)
		if okSets and sets then
			for _, set in ipairs(sets) do
				local name = CPUtil.sanitize(set:getName())
				local rel = parentRel .. '/' .. name
				-- the plug-in's own collections (Previous Import) are never published
				local own = container == catalog and set:getName() == CPUtil.COLLECTION_SET
				if not own and not CPUtil.isExcluded(rel, excludes) then
					walkContainer(set, copyAppend(parentNames, name), rel)
				end
			end
		end
		local okColls, colls = LrTasks.pcall(function() return container:getChildCollections() end)
		if okColls and colls then
			for _, coll in ipairs(colls) do
				CPUtil.breathe(5)
				local name = CPUtil.sanitize(coll:getName())
				local rel = parentRel .. '/' .. name
				if not CPUtil.isExcluded(rel, excludes) then
					local okP, photos = LrTasks.pcall(function() return coll:getPhotos() end)
					if okP and photos and #photos > 0 then
						local names = copyAppend(parentNames, name)
						desired[keyFor(names)] = {
							names = names,
							relPath = rel,
							photos = photos,
							id = coll.localIdentifier,
						}
					end
				end
			end
		end
	end
	walkContainer(catalog, rootNames, 'collections')
end

-- Filter out videos (unless the service publishes them), photos stored
-- outside the source roots and, with picksOnly, photos not flagged as
-- picks; then drop entries that became empty. videoPaths, when given,
-- collects the videos that stay: { [photoLocalId] = path }.
local function filterEntries(catalog, desired, includes, picksOnly, videos, videoPaths)
	local unique, uniqueList = {}, {}
	for _, entry in pairs(desired) do
		for _, p in ipairs(entry.photos) do
			local id = p.localIdentifier
			if id and not unique[id] then
				unique[id] = true
				uniqueList[#uniqueList + 1] = p
			end
		end
	end
	if #uniqueList > 0 then
		local meta = CPUtil.batchRawMetadata(catalog, uniqueList, { 'fileFormat', 'path', 'pickStatus' })
		if meta then
			for _, entry in pairs(desired) do
				local filtered = {}
				for _, p in ipairs(entry.photos) do
					local m = meta[p]
					if (videos or not (m and m.fileFormat == 'VIDEO'))
						and (#includes == 0 or (m and CPUtil.isIncluded(m.path, includes)))
						and (not picksOnly or (m and m.pickStatus == 1)) then
						filtered[#filtered + 1] = p
						if videoPaths and m.fileFormat == 'VIDEO' and type(m.path) == 'string' and p.localIdentifier then
							videoPaths[p.localIdentifier] = m.path
						end
					end
				end
				entry.photos = filtered
			end
		end
	end

	for key, entry in pairs(desired) do
		if #entry.photos == 0 then desired[key] = nil end
	end
end

-- Build the desired mirror: { [key] = { names, relPath, photos } }
-- names includes the top-level set title ('Folders'/'Collections').
-- Also returns the published videos as { [photoLocalId] = path }.
local function buildDesired(catalog, settings)
	local desired, videos = {}, {}
	local excludes = CPUtil.combinedExcludes(settings.cp_excludes)
	local includes = CPUtil.parseIncludes(settings.cp_includeRoots)
	local bases = CPUtil.parseIncludes(settings.cp_mirrorBases)

	if settings.cp_mirrorFolders ~= false then
		local function walkFolder(folder, parentNames, parentRel)
			CPUtil.breathe(5)
			local name = CPUtil.sanitize(folder:getName())
			local myNames = copyAppend(parentNames, name)
			local okPath, path = LrTasks.pcall(function() return folder:getPath() end)
			path = okPath and path or nil
			-- on disk: the path below a mirror base when one holds this
			-- folder, else below the catalog's root folder name
			local myRel = CPUtil.mirrorRelPath(path, bases) or (parentRel .. '/' .. name)
			if CPUtil.isExcluded(myRel, excludes) then return end
			-- outside the source roots: only walk down towards a root below it
			local inside = CPUtil.isIncluded(path, includes)
			if not inside and not CPUtil.containsIncluded(path, includes) then return end
			local photos
			if inside then
				local ok, p = LrTasks.pcall(function() return folder:getPhotos(false) end)
				photos = ok and p or nil
			end
			local ok2, children = LrTasks.pcall(function() return folder:getChildren() end)
			if not ok2 then children = nil end
			if photos and #photos > 0 then
				local collNames = myNames
				if children and #children > 0 then
					-- folder is both a set (for subfolders) and a collection (its own photos);
					-- the inner collection reuses the folder name, relPath stays the folder's path
					collNames = copyAppend(myNames, name)
				end
				desired[keyFor(collNames)] = { names = collNames, relPath = myRel, photos = photos }
			end
			if children then
				for _, child in ipairs(children) do
					walkFolder(child, myNames, myRel)
				end
			end
		end
		local ok, roots = LrTasks.pcall(function() return catalog:getFolders() end)
		if ok and roots then
			for _, root in ipairs(roots) do
				walkFolder(root, { FOLDERS_TITLE }, 'folders')
			end
		end
	end

	-- with Immich album sync, collections become albums instead of files
	local immichAlbums = settings.cp_immichAlbums and settings.cp_mirrorFolders ~= false
	if settings.cp_mirrorCollections ~= false and not immichAlbums then
		addCollectionEntries(catalog, desired, excludes, { COLLECTIONS_TITLE })
	end

	filterEntries(catalog, desired, includes, settings.cp_picksOnly, settings.cp_publishVideos ~= false, videos)
	return desired, videos
end

-- Desired Immich albums: the catalog's collections, filtered like the
-- collections/ mirror. Returns a list of { id, names, photos }, where id is
-- the collection's local identifier and names is the collection path
-- without the 'Collections' title.
function CatalogSync.albumEntries(settings)
	local catalog = LrApplication.activeCatalog()
	local desired = {}
	local excludes = CPUtil.combinedExcludes(settings.cp_excludes)
	addCollectionEntries(catalog, desired, excludes, {})
	filterEntries(catalog, desired, CPUtil.parseIncludes(settings.cp_includeRoots), settings.cp_picksOnly,
		settings.cp_publishVideos ~= false)
	local list = {}
	for _, entry in pairs(desired) do list[#list + 1] = entry end
	return list
end

-- Walk the publish service's existing tree: returns (collsByKey, setsByKey)
local function walkExisting(service)
	local colls, sets = {}, {}
	local function walkSet(set, parentNames)
		local names = copyAppend(parentNames, set:getName())
		sets[keyFor(names)] = { set = set, names = names }
		for _, c in ipairs(set:getChildCollections()) do
			local cNames = copyAppend(names, c:getName())
			colls[keyFor(cNames)] = { coll = c, names = cNames }
			CPUtil.breathe(50)
		end
		for _, s in ipairs(set:getChildCollectionSets()) do
			walkSet(s, names)
		end
	end
	for _, s in ipairs(service:getChildCollectionSets()) do
		walkSet(s, {})
	end
	for _, c in ipairs(service:getChildCollections()) do
		colls[keyFor({ c:getName() })] = { coll = c, names = { c:getName() } }
	end
	return colls, sets
end

local function idSet(photos)
	local s = {}
	for _, p in ipairs(photos) do
		if p.localIdentifier then s[p.localIdentifier] = p end
	end
	return s
end

-- Whether the photo behind a published entry is believed to be on disk.
local function photoAvailable(pp)
	local ok, available = LrTasks.pcall(function()
		local photo = pp:getPhoto()
		return photo and photo:checkPhotoAvailability()
	end)
	return not ok or available ~= false
end

-- Self-heal: a folder rename moves the folders/ files, leaving collections/
-- symlinks dangling; a photo moved between folders does the same to its
-- link. Mark any published photo whose on-disk file is gone as edited so it
-- republishes and re-links. Uses private write access, so this never creates
-- an Undo entry. Checking a file means a stat on the destination (slow on a
-- NAS, and there are as many as published photos), so scope says how much to
-- look at: 'full' checks every file; 'changed' only the collections/ links,
-- which are all a folder-side change can break.
-- Only when the destination is reachable: with an unmounted NAS every file
-- looks missing and the whole mirror would be re-marked.
local function selfHeal(catalog, rootDir, desired, existingColls, scope, remote)
	local t0 = CPUtil.now()
	local candidates, paths = {}, {}
	for key, ex in pairs(existingColls) do
		local entry = desired[key]
		if entry and (scope == 'full' or entry.relPath:sub(1, 12) == 'collections/') then
			LrTasks.pcall(function()
				for _, pp in ipairs(ex.coll:getPublishedPhotos() or {}) do
					local okId, rid = LrTasks.pcall(function() return pp:getRemoteId() end)
					if okId then rid = CPUtil.localPathFor(rid, rootDir) end
					if okId and type(rid) == 'string' and rid ~= ''
						and rid:sub(1, #rootDir) == rootDir
						and not pp:getEditedFlag() then
						candidates[#candidates + 1] = { pp = pp, path = rid }
						paths[#paths + 1] = rid
					end
					CPUtil.breathe()
				end
			end)
		end
	end
	if #paths == 0 then return 0 end
	-- a full check against a remote destination starts from a fresh listing
	if remote and scope == 'full' then RemotePush.index(remote, true) end
	local missing, complete = CPUtil.missingFiles(paths, remote)
	if not complete then
		CPUtil.log(string.format('self-heal: checking %d file(s) took more than %ds; skipped this time',
			#paths, CPUtil.TIMEOUTS.CHECK_WAIT))
		return 0
	end
	local toMark, sample, offline, capped = {}, {}, 0, 0
	for _, c in ipairs(candidates) do
		local why = missing[c.path]
		if why then
			if (healCounts[c.path] or 0) >= MAX_HEALS then
				capped = capped + 1
			elseif why == 'dangling' and not photoAvailable(c.pp) then
				-- a passthrough link to an original on a volume that is not
				-- mounted right now: nothing to repair
				offline = offline + 1
			else
				healCounts[c.path] = (healCounts[c.path] or 0) + 1
				toMark[#toMark + 1] = c.pp
				if #sample < 3 then sample[#sample + 1] = c.path end
			end
		end
	end
	if #toMark > 0 then
		CPUtil.log(string.format('self-heal: re-marking %d photo(s) with missing files, e.g. %s',
			#toMark, table.concat(sample, ', ')))
		LrTasks.pcall(function()
			catalog:withPrivateWriteAccessDo(function()
				for _, pp in ipairs(toMark) do
					LrTasks.pcall(function() pp:setEditedFlag(true) end)
				end
			end, { timeout = 10 })
		end)
	end
	if offline > 0 or capped > 0 then
		CPUtil.log(string.format('self-heal: left alone %d dangling link(s) to offline originals'
			.. ' and %d file(s) already re-marked %d times this session', offline, capped, MAX_HEALS))
	end
	local dt = CPUtil.now() - t0
	if dt >= 5 then
		CPUtil.log(string.format('self-heal: checked %d file(s) in %.1fs', #paths, dt))
	end
	return #toMark
end

-- Edited videos (CPUtil.videoEditSuffix): the published file of a video
-- is the edit beside the original when there is one, else the original.
-- Re-mark a published video whose edit is newer than its published file
-- (a re-export, or an edit that appeared since) or whose edit went away
-- (the published copy is then not the original's size). Costs a few stats
-- per video on the destination and beside the originals, so the caller
-- throttles it. Returns how many were re-marked.
local function checkVideoEdits(catalog, rootDir, desired, existingColls, videos, suffix)
	local t0 = CPUtil.now()
	local candidates = {}
	for key, ex in pairs(existingColls) do
		if desired[key] then
			LrTasks.pcall(function()
				for _, pp in ipairs(ex.coll:getPublishedPhotos() or {}) do
					local okP, photo = LrTasks.pcall(function() return pp:getPhoto() end)
					local orig = okP and photo and videos[photo.localIdentifier]
					if orig and not pp:getEditedFlag() then
						local okId, rid = LrTasks.pcall(function() return pp:getRemoteId() end)
						if okId then rid = CPUtil.localPathFor(rid, rootDir) end
						if okId and type(rid) == 'string' and rid ~= '' and rid:sub(1, #rootDir) == rootDir then
							candidates[#candidates + 1] = { pp = pp, pub = rid, orig = orig,
								edits = CPUtil.videoEditCandidates(orig, suffix) }
						end
					end
					CPUtil.breathe()
				end
			end)
		end
	end
	if #candidates == 0 then return 0 end
	local verdicts, complete = CPUtil.videoEditVerdicts(candidates)
	if not complete then
		CPUtil.log(string.format('edited videos: checking %d video(s) took more than %ds; skipped this time',
			#candidates, CPUtil.TIMEOUTS.CHECK_WAIT))
		return 0
	end
	local toMark, sample = {}, {}
	for i, c in ipairs(candidates) do
		if verdicts[i] == 'republish' then
			toMark[#toMark + 1] = c.pp
			if #sample < 3 then sample[#sample + 1] = c.pub end
		end
	end
	if #toMark > 0 then
		CPUtil.log(string.format('edited videos: re-marking %d video(s) whose edit changed, e.g. %s',
			#toMark, table.concat(sample, ', ')))
		LrTasks.pcall(function()
			catalog:withPrivateWriteAccessDo(function()
				for _, pp in ipairs(toMark) do
					LrTasks.pcall(function() pp:setEditedFlag(true) end)
				end
			end, { timeout = 10 })
		end)
	end
	local dt = CPUtil.now() - t0
	if dt >= 5 then
		CPUtil.log(string.format('edited videos: checked %d video(s) in %.1fs', #candidates, dt))
	end
	return #toMark
end

local lastEditCheck = {} -- serviceId -> when edited videos were last checked
local EDIT_CHECK_SECONDS = 600

-- A folder whose mirror path changed (the "relative to" bases were set or
-- edited) keeps its published files: they are moved on the destination and
-- the published photos re-pointed, instead of being rendered and copied
-- again. The collection's stored path only follows once every file of it
-- has moved (or was not there to move); until then the old path stays and
-- the next sync tries again. A file whose new name is already taken stays
-- where it is and moves, under a suffixed name, when that photo republishes.
-- Returns how many files moved.
local function moveMirrorFiles(catalog, plans, rootDir, remote)
	local moves, byPlan = {}, {}
	local reachable = remote ~= nil or CPUtil.destinationAvailable(rootDir)
	for _, plan in ipairs(plans) do
		if plan.move then
			local list = {}
			if reachable then
				local fromDir = CPUtil.toAbsolute(rootDir, plan.move.from)
				local toDir = CPUtil.toAbsolute(rootDir, plan.move.to)
				LrTasks.pcall(function()
					for _, pp in ipairs(plan.existing:getPublishedPhotos() or {}) do
						local okId, rid = LrTasks.pcall(function() return pp:getRemoteId() end)
						if okId then rid = CPUtil.localPathFor(rid, rootDir) end
						if type(rid) == 'string' and rid:sub(1, #fromDir + 1) == fromDir .. '/' then
							local leaf = rid:sub(#fromDir + 2)
							if not leaf:find('/') then
								local mv = { pp = pp, from = rid, to = LrPathUtils.child(toDir, leaf) }
								list[#list + 1] = mv
								moves[#moves + 1] = mv
							end
						end
						CPUtil.breathe()
					end
				end)
			else
				plan.needSettings = false -- nothing can move: keep the old path for now
			end
			byPlan[plan] = list
		end
	end
	if #moves == 0 then return 0 end
	local result
	if remote then
		result = RemotePush.moveFiles(remote, moves)
	else
		result = CPUtil.movePublishedFiles(moves, rootDir)
	end
	local moved, failed = {}, 0
	for _, mv in ipairs(moves) do
		local r = result[mv.from]
		if r == 'moved' then
			moved[#moved + 1] = mv
		elseif r ~= 'missing' and r ~= 'exists' then
			failed = failed + 1
		end
	end
	if #moved > 0 then
		local ok, err = LrTasks.pcall(function()
			catalog:withPrivateWriteAccessDo(function()
				for _, mv in ipairs(moved) do
					LrTasks.pcall(function() mv.pp:setRemoteId(mv.to) end)
				end
			end, { timeout = 10 })
		end)
		if not ok then CPUtil.log('sync: files moved, but re-pointing their published photos failed:', err) end
	end
	for plan, list in pairs(byPlan) do
		for _, mv in ipairs(list) do
			local r = result[mv.from]
			if not (r == 'moved' or r == 'missing' or r == 'exists') then
				plan.needSettings = false
				break
			end
		end
	end
	if #moved > 0 or (failed > 0 and CPUtil.now() - lastMoveNotice >= MOVE_NOTICE_EVERY) then
		CPUtil.log(string.format('sync: moved %d published file(s) to their new mirror path%s', #moved,
			failed > 0 and string.format(', %d still to move (retrying each sync)', failed) or ''))
		if failed > 0 then lastMoveNotice = CPUtil.now() end
	end
	return #moved
end

-- Synchronize one publish service with the catalog. Must be called from an
-- async task. opts.heal picks the self-heal scope: 'full', 'changed' (the
-- default: only what this sync's folder-side changes can have broken) or
-- 'none'. Returns a human-readable summary string.
function CatalogSync.sync(service, settings, opts)
	opts = opts or {}
	local catalog = LrApplication.activeCatalog()
	settings = settings or CPUtil.serviceSettings(service)
	local rootDir = settings.cp_rootDir
	local remote = RemotePush.remoteFor(settings)

	local desired, videos = buildDesired(catalog, settings)
	local existingColls, existingSets = walkExisting(service)

	-- set chains needed by desired entries
	local neededSets = {}
	for _, entry in pairs(desired) do
		local chain = {}
		for i = 1, #entry.names - 1 do
			chain[#chain + 1] = entry.names[i]
			neededSets[keyFor(chain)] = copyAppend(chain)
		end
	end

	-- plan membership changes (read-only pass)
	local plans = {} -- { entry=, existing=coll or nil, toAdd={}, toRemove={}, needSettings=bool }
	local counts = { newColls = 0, addPhotos = 0, removePhotos = 0, delColls = 0, delSets = 0 }
	local folderSideChanged = false -- files on the folders/ side went away

	for key, entry in pairs(desired) do
		CPUtil.breathe(5)
		local ex = existingColls[key]
		local plan = { entry = entry, existing = ex and ex.coll or nil, toAdd = {}, toRemove = {}, needSettings = false }
		if ex then
			local okCur, current = LrTasks.pcall(function() return ex.coll:getPhotos() end)
			current = okCur and current or {}
			local wantIds = idSet(entry.photos)
			local haveIds = idSet(current)
			for id, p in pairs(wantIds) do
				if not haveIds[id] then plan.toAdd[#plan.toAdd + 1] = p end
			end
			for id, p in pairs(haveIds) do
				if not wantIds[id] then plan.toRemove[#plan.toRemove + 1] = p end
			end
			local okInfo, info = LrTasks.pcall(function() return ex.coll:getCollectionInfoSummary() end)
			local cs = okInfo and info and info.collectionSettings or nil
			if not (cs and cs.relPath == entry.relPath) then
				plan.needSettings = true
				-- a folder moving within the mirror takes its files along
				if cs and type(cs.relPath) == 'string' and cs.relPath:sub(1, 7) == 'folders'
					and entry.relPath:sub(1, 7) == 'folders' then
					plan.move = { from = cs.relPath, to = entry.relPath }
				end
			end
		else
			plan.toAdd = entry.photos
			plan.needSettings = true
			counts.newColls = counts.newColls + 1
		end
		counts.addPhotos = counts.addPhotos + #plan.toAdd
		counts.removePhotos = counts.removePhotos + #plan.toRemove
		if #plan.toRemove > 0 and entry.relPath:sub(1, 8) == 'folders/' then
			folderSideChanged = true
		end
		if #plan.toAdd > 0 or #plan.toRemove > 0 or plan.needSettings or not ex then
			plans[#plans + 1] = plan
		end
	end

	-- folders whose mirror path changed: move their files first, and only
	-- store the new path for those that moved completely
	local anyMove = false
	for _, plan in ipairs(plans) do
		if plan.move then anyMove = true end
	end
	if anyMove then
		if moveMirrorFiles(catalog, plans, rootDir, remote) > 0 then
			folderSideChanged = true -- collections/ links into the old paths dangle now
		end
		local kept = {}
		for _, plan in ipairs(plans) do
			if #plan.toAdd > 0 or #plan.toRemove > 0 or plan.needSettings or not plan.existing then
				kept[#kept + 1] = plan
			end
		end
		plans = kept
	end

	-- stale collections: exist in service but no longer in the catalog mirror
	local staleColls, staleFilePaths = {}, {}
	for key, ex in pairs(existingColls) do
		if not desired[key] then
			staleColls[#staleColls + 1] = ex.coll
			if ex.names[1] == FOLDERS_TITLE then folderSideChanged = true end
			local okPP, pubPhotos = LrTasks.pcall(function() return ex.coll:getPublishedPhotos() end)
			if okPP and pubPhotos then
				for _, pp in ipairs(pubPhotos) do
					local okId, remoteId = LrTasks.pcall(function() return pp:getRemoteId() end)
					if okId and type(remoteId) == 'string' then
						staleFilePaths[#staleFilePaths + 1] = remoteId
					end
					CPUtil.breathe()
				end
			end
		end
	end
	counts.delColls = #staleColls

	-- stale sets: not needed by any desired entry; delete deepest-first
	local staleSets = {}
	for key, ex in pairs(existingSets) do
		if not neededSets[key] then
			staleSets[#staleSets + 1] = ex
		end
	end
	table.sort(staleSets, function(a, b) return #a.names > #b.names end)
	counts.delSets = #staleSets

	local anyChanges = #plans > 0 or #staleColls > 0 or #staleSets > 0
	if anyChanges then
		local sortedSetKeys = {}
		for key in pairs(neededSets) do sortedSetKeys[#sortedSetKeys + 1] = key end
		table.sort(sortedSetKeys, function(a, b)
			return #neededSets[a] < #neededSets[b]
		end)

		local ok, err = LrTasks.pcall(function()
			catalog:withWriteAccessDo('Catalog Publisher Sync', function()
				-- ensure set chains
				local setByKey = {}
				for k, ex in pairs(existingSets) do setByKey[k] = ex.set end
				for _, key in ipairs(sortedSetKeys) do
					if not setByKey[key] then
						local names = neededSets[key]
						local parent = nil
						if #names > 1 then
							parent = setByKey[keyFor(copyAppend({ unpack(names, 1, #names - 1) }))]
						end
						setByKey[key] = service:createPublishedCollectionSet(names[#names], parent, true)
					end
				end

				-- create/update collections
				for _, plan in ipairs(plans) do
					local coll = plan.existing
					if not coll then
						local names = plan.entry.names
						local parent = nil
						if #names > 1 then
							parent = setByKey[keyFor(copyAppend({ unpack(names, 1, #names - 1) }))]
						end
						coll = service:createPublishedCollection(names[#names], parent, true)
					end
					if coll then
						if plan.needSettings then
							coll:setCollectionSettings { relPath = plan.entry.relPath }
						end
						if #plan.toAdd > 0 then coll:addPhotos(plan.toAdd) end
						if #plan.toRemove > 0 then coll:removePhotos(plan.toRemove) end
					end
				end

				-- delete stale collections, then stale sets (deepest first)
				for _, coll in ipairs(staleColls) do
					LrTasks.pcall(function() coll:delete() end)
				end
				for _, ex in ipairs(staleSets) do
					LrTasks.pcall(function() ex.set:delete() end)
				end
			end, { timeout = 10 })
		end)
		if not ok then
			CPUtil.log('sync: write access failed:', err)
			return 'Sync failed: ' .. tostring(err)
		end

		-- remove files of deleted collections from disk (outside the write gate)
		if #staleFilePaths > 0 and (remote or CPUtil.destinationAvailable(rootDir)) then
			LrTasks.pcall(function() CPUtil.deletePublishedFiles(staleFilePaths, rootDir, remote) end)
		end
	end

	local heal = opts.heal or 'changed'
	if heal == 'changed' and not folderSideChanged then heal = 'none' end
	if heal ~= 'none'
		and (settings.cp_symlinkCollections or settings.cp_soocPassthrough)
		and (remote or CPUtil.destinationAvailable(rootDir)) then
		selfHeal(catalog, rootDir, desired, existingColls, heal, remote)
	end

	-- edited videos: with every full check, otherwise every few minutes;
	-- only against a mounted destination (the stats need the files)
	local suffix = CPUtil.videoEditSuffix(settings)
	if suffix and next(videos) and heal ~= 'none' and CPUtil.destinationAvailable(rootDir) then
		local sid = tostring(service.localIdentifier)
		local now = CPUtil.now()
		if heal == 'full' or not lastEditCheck[sid] or now - lastEditCheck[sid] >= EDIT_CHECK_SECONDS then
			lastEditCheck[sid] = now
			checkVideoEdits(catalog, rootDir, desired, existingColls, videos, suffix)
		end
	end

	local summary = string.format(
		'%d new collections, +%d/-%d photos, removed %d collections and %d sets',
		counts.newColls, counts.addPhotos, counts.removePhotos, counts.delColls, counts.delSets)
	if anyChanges then
		CPUtil.log('sync [' .. service:getName() .. ']:', summary)
	end
	return summary
end

return CatalogSync
