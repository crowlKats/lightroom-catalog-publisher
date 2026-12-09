-- Background engine: periodically syncs the mirror and publishes pending
-- changes, debounced so publishing only happens after a full interval with no
-- further edits.

local LrApplication = import 'LrApplication'
local LrTasks = import 'LrTasks'
local LrPathUtils = import 'LrPathUtils'
local LrFileUtils = import 'LrFileUtils'
local LrDate = import 'LrDate'
local LrProgressScope = import 'LrProgressScope'
local LrDialogs = import 'LrDialogs'

require 'CPUtil'
require 'CatalogSync'
require 'Immich'
require 'RemotePush'

AutoPublish = AutoPublish or {}

local state = AutoPublish._state or {
	running = false,   -- background loop started
	busy = false,      -- a cycle (or manual action) is in progress
	lastSig = {},      -- serviceId -> pending signature from previous poll
	unstable = {},     -- serviceId -> consecutive polls with a changing signature
	cycleId = 0,       -- counts cycles; the publish provider caches per cycle
	lastActivity = 0,  -- when a publish last made progress (set by the provider)
	abortPublish = false, -- the loop gave up on the running publish; the provider fails its rest fast
	stalled = nil,     -- a publish that did not end after being aborted; nothing new until it does
	pushes = {},       -- remote key -> { running, started, result }
	lastFullHeal = {}, -- serviceId -> when every published file was last checked
}
AutoPublish._state = state

local MIN_INTERVAL = 15
local DEFAULT_INTERVAL = 60
local MAX_UNSTABLE_POLLS = 10 -- publish anyway after this many changing polls
local POLL_SECONDS = 0.25     -- how often to look for a finished publish
local IDLE_TIMEOUT = 900      -- give up on a publish that made no progress for this long
local ABORT_WAIT = 90         -- seconds an aborted publish gets to wind down
local FULL_HEAL_SECONDS = 3600 -- check every published file this often

local function ourServices()
	local catalog = LrApplication.activeCatalog()
	local ok, services = LrTasks.pcall(function()
		return catalog:getPublishServices(_PLUGIN.id)
	end)
	if ok and services and #services > 0 then return services end
	if not ok then
		CPUtil.log('getPublishServices(pluginId) failed:', tostring(services))
	end
	-- fallback: the filtered query can come up empty (e.g. right after a
	-- plug-in reload); enumerate all services and match by plugin id
	local result = {}
	local ok2, all = LrTasks.pcall(function() return catalog:getPublishServices() end)
	if ok2 and all then
		for _, s in ipairs(all) do
			local okId, pid = LrTasks.pcall(function() return s:getPluginId() end)
			if okId and pid == _PLUGIN.id then result[#result + 1] = s end
		end
		if #result == 0 and not state.diagLogged then
			state.diagLogged = true
			local descr = {}
			for _, s in ipairs(all) do
				LrTasks.pcall(function()
					descr[#descr + 1] = s:getName() .. ' (' .. tostring(s:getPluginId()) .. ')'
				end)
			end
			CPUtil.log('no services match plugin id', tostring(_PLUGIN and _PLUGIN.id),
				'; services in catalog:', #all == 0 and 'none' or table.concat(descr, ', '))
		end
	end
	return result
end

-- Collect collections with pending work and a signature of that pending state.
-- The signature includes each pending photo's lastEditTime so that ongoing
-- editing keeps changing the signature (which defers publishing).
-- With skipOffline (publishing to a staging folder while the destination
-- is not mounted), photos whose originals are on an unmounted volume do
-- not count as pending: Lightroom cannot render them, and a publish that
-- includes one brings up its "originals missing" dialog. Returns the
-- collections, the signature and how many photos were left out that way.
-- The Catalog Publisher publish services in the active catalog.
function AutoPublish.services()
	return ourServices()
end

local function collectPending(service, skipOffline)
	local entries = {}   -- { coll, tokens = { { tag, photo or nil } } }
	local timed = {}     -- photos whose lastEditTime goes into the signature

	local function visitCollection(coll)
		CPUtil.breathe(5)
		LrTasks.pcall(function()
			local pubPhotos = coll:getPublishedPhotos() or {}
			local photos = coll:getPhotos() or {}
			local inColl = {}
			for _, p in ipairs(photos) do
				if p.localIdentifier then inColl[p.localIdentifier] = p end
			end
			local seen = {}
			local tokens = {}
			for _, pp in ipairs(pubPhotos) do
				CPUtil.breathe()
				local okP, photo = LrTasks.pcall(function() return pp:getPhoto() end)
				local id = okP and photo and photo.localIdentifier or nil
				if id then
					seen[id] = true
					if not inColl[id] then
						tokens[#tokens + 1] = { 'd' .. id }
					elseif pp:getEditedFlag() then
						tokens[#tokens + 1] = { 'e' .. id, photo }
						timed[#timed + 1] = photo
					end
				else
					-- photo gone from catalog but published entry remains
					tokens[#tokens + 1] = { 'x' .. tostring(pp:getRemoteId()) }
				end
			end
			for id, photo in pairs(inColl) do
				if not seen[id] then
					tokens[#tokens + 1] = { 'n' .. id, photo }
					timed[#timed + 1] = photo
				end
			end
			if #tokens > 0 then
				entries[#entries + 1] = { coll = coll, tokens = tokens }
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

	-- one metadata batch for all pending photos instead of a call per photo
	local editTimes = {}
	if #timed > 0 then
		editTimes = CPUtil.batchRawMetadata(LrApplication.activeCatalog(), timed,
			skipOffline and { 'lastEditTime', 'path' } or { 'lastEditTime' }) or {}
	end
	local offline, nOffline = {}, 0
	if skipOffline and #timed > 0 then
		local paths = {}
		for _, photo in ipairs(timed) do
			local m = editTimes[photo]
			if m and type(m.path) == 'string' and m.path ~= '' then paths[#paths + 1] = m.path end
		end
		local missing = CPUtil.missingFiles(paths)
		for _, photo in ipairs(timed) do
			local m = editTimes[photo]
			if m and m.path and missing[m.path] then offline[photo] = true end
		end
	end

	local pendingCollections, sigParts = {}, {}
	for _, entry in ipairs(entries) do
		local strs = {}
		for _, tok in ipairs(entry.tokens) do
			if tok[2] and offline[tok[2]] then
				nOffline = nOffline + 1
			else
				local s = tok[1]
				if tok[2] then
					local m = editTimes[tok[2]]
					s = s .. '@' .. tostring(m and m.lastEditTime or 0)
				end
				strs[#strs + 1] = s
			end
		end
		if #strs > 0 then
			table.sort(strs)
			pendingCollections[#pendingCollections + 1] = entry.coll
			sigParts[#sigParts + 1] = tostring(entry.coll.localIdentifier) .. '=' .. table.concat(strs, ',')
		end
	end

	table.sort(sigParts)
	return pendingCollections, table.concat(sigParts, ';'), nOffline
end

local function publishCollections(collections)
	-- folders/ collections first: in symlink mode the collections/ side
	-- links to the folders/ copies, so those files must be written first
	local keyed = {}
	for _, coll in ipairs(collections) do
		local ok, rp = LrTasks.pcall(function() return CPUtil.relPathFor(coll) end)
		rp = ok and type(rp) == 'string' and rp or ''
		keyed[#keyed + 1] = { coll = coll, rp = rp, foldersSide = rp:sub(1, 8) == 'folders/' }
	end
	table.sort(keyed, function(a, b)
		if a.foldersSide ~= b.foldersSide then return a.foldersSide end
		return a.rp < b.rp
	end)
	collections = {}
	for i, k in ipairs(keyed) do collections[i] = k.coll end

	-- overall progress across collections; each publish also shows its own
	-- per-photo progress bar
	local scope = LrProgressScope {
		title = string.format('Catalog Publisher: publishing %d collection(s)', #collections),
	}
	scope:setCancelable(true)
	local published = 0
	for i, coll in ipairs(collections) do
		if scope:isCanceled() then break end
		scope:setPortionComplete(i - 1, #collections)
		scope:setCaption(keyed[i].rp ~= '' and keyed[i].rp or coll:getName())
		local token = { done = false }
		state.abortPublish = false
		local ok = LrTasks.pcall(function()
			coll:publishNow(function() token.done = true end)
		end)
		if ok then
			-- wait for the publish to finish; a big first publish can take
			-- hours, so only a stall (no file written and no rendition
			-- handled for a long time) ends the wait. Lightroom runs
			-- publishes one after another, so a stalled one is told to
			-- abort (the provider fails its remaining photos without
			-- waiting) and has to end before the next starts; starting more
			-- would only queue them behind it
			local started = CPUtil.now()
			state.lastActivity = started
			while not token.done do
				LrTasks.sleep(POLL_SECONDS)
				if CPUtil.now() - math.max(started, state.lastActivity) > IDLE_TIMEOUT then
					CPUtil.log('publish of', keyed[i].rp, 'made no progress for', IDLE_TIMEOUT, 's; aborting it')
					state.abortPublish = true
					local t = CPUtil.now()
					while not token.done and CPUtil.now() - t < ABORT_WAIT do
						LrTasks.sleep(POLL_SECONDS)
					end
					if not token.done then
						CPUtil.log('publish of', keyed[i].rp, 'has not ended; no more publishing until it does')
						state.stalled = token
					end
					break
				end
			end
			published = published + 1
			if state.stalled then break end
		end
	end
	state.abortPublish = state.stalled ~= nil
	scope:done()
	return published
end

-- What the user sees about a remote destination that cannot be pushed to:
-- a bezel the first time a reason appears (and whenever it changes), and
-- a progress-area line "N file(s) waiting for <host>: <reason>" that stays
-- until the push gets through or nothing is waiting. The X on that line
-- hides it until the reason changes. A push the user started by hand
-- reports its outcome in a dialog instead.
local function showWaiting(p, remote, waiting, reason, target)
	local text = string.format('%d file(s) waiting for %s: %s', waiting, target or remote.host, reason)
	if p.issue ~= reason then
		p.issue = reason
		p.dismissed = nil
		LrTasks.pcall(function() LrDialogs.showBezel('Catalog Publisher: ' .. text) end)
	end
	if p.scope then
		LrTasks.pcall(function()
			if p.scope:isCanceled() then
				p.dismissed = reason
				p.scope:done()
				p.scope = nil
			end
		end)
	end
	if p.dismissed == reason then return end
	if p.scope then
		LrTasks.pcall(function() p.scope:setCaption(text) end)
	else
		LrTasks.pcall(function()
			p.scope = LrProgressScope { title = 'Catalog Publisher: ' .. text }
			p.scope:setCancelable(true)
		end)
	end
end

local function clearWaiting(p)
	p.issue = nil
	if p.scope then
		LrTasks.pcall(function() p.scope:done() end)
		p.scope = nil
	end
end

-- Start pushing a service's staging folder to its remote in a task of its
-- own, unless a push is already running: a transfer can take hours and
-- must not hold up syncing and publishing (which keep filling the staging
-- folder meanwhile). opts.manual marks a push the user asked for. Returns
-- a line for the cycle summary; the push itself logs its result.
function AutoPublish.startPush(remote, opts)
	opts = opts or {}
	state.pushes = state.pushes or {}
	local p = state.pushes[remote.key]
	if not p then
		p = {}
		state.pushes[remote.key] = p
	end
	if p.running then return 'remote: pushing' end
	local n = RemotePush.pendingCount(remote)
	if n == 0 then
		clearWaiting(p)
		return 'remote: up to date'
	end
	p.running, p.started = true, CPUtil.now()
	LrTasks.startAsyncTask(function()
		local ok, result, info = LrTasks.pcall(function() return RemotePush.push(remote) end)
		p.running = false
		if not ok then
			result, info = 'push error: ' .. tostring(result), { failed = tostring(result), waiting = n }
			CPUtil.log('push error:', tostring(result))
		end
		info = info or {}
		if (info.pushed or 0) > 0 then Immich.recheck() end
		local reason = info.blocked or info.failed
		local target = info.target or remote.host -- the host, or 'the share' when it is mounted
		if reason and (info.waiting or 0) > 0 then
			showWaiting(p, remote, info.waiting, reason, target)
		elseif not info.running and (info.waiting or 0) == 0 then
			clearWaiting(p)
		end
		if result ~= state.lastPushNote then
			state.lastPushNote = result
			if info.blocked or info.running then CPUtil.log('push:', result) end
		end
		if opts.manual then
			LrTasks.pcall(function()
				if reason then
					LrDialogs.message('Catalog Publisher: push to ' .. target .. ' did not get through',
						string.format('%d file(s) are still waiting.\n\n%s', info.waiting or 0, reason), 'warning')
				elseif info.canceled then
					LrDialogs.showBezel(string.format('Catalog Publisher: push canceled, %d file(s) waiting', info.waiting or 0))
				else
					LrDialogs.showBezel(string.format('Catalog Publisher: %d file(s) %s', info.pushed or 0,
						info.target == 'the share' and 'moved onto the share' or ('pushed to ' .. target)))
				end
			end)
		end
	end)
	if p.issue then return string.format('remote: %d file(s) waiting: %s', n, p.issue) end
	return 'remote: pushing'
end

-- One pass over all services. force=true skips the debounce.
-- Returns a summary string.
function AutoPublish.cycle(force)
	if state.busy then return 'A publish/sync cycle is already running; try again shortly.' end
	state.busy = true
	state.cycleId = (state.cycleId or 0) + 1
	local t0 = CPUtil.now()
	local timing = { sync = 0, pending = 0, publish = 0, push = 0, immich = 0, collections = 0 }
	local summary = {}
	local ok, err = LrTasks.pcall(function()
		for _, service in ipairs(ourServices()) do
			local settings = CPUtil.serviceSettings(service)
			local rootDir = settings.cp_rootDir
			local sid = tostring(service.localIdentifier)
			if type(rootDir) == 'string' and rootDir ~= '' then
				if not force and settings.cp_autoPublish == false then
					summary[#summary + 1] = service:getName() .. ': auto-publish off'
				elseif not CPUtil.destinationAvailable(rootDir) and not RemotePush.remoteFor(settings) then
					-- NAS / external drive not mounted and no host to push to:
					-- touch nothing (no sync, no publish, no self-heal) until
					-- it comes back
					state.lastSig[sid] = nil
					state.unstable[sid] = 0
					summary[#summary + 1] = service:getName()
						.. ': destination not available (not mounted?), skipping: ' .. rootDir
				else
					-- checking every published file costs a stat per file on
					-- the destination; do that hourly (and not on the first
					-- cycle of a session), otherwise only where a folder
					-- change can have broken something
					local now = CPUtil.now()
					if not state.lastFullHeal[sid] then state.lastFullHeal[sid] = now end
					local heal = (now - state.lastFullHeal[sid] >= FULL_HEAL_SECONDS) and 'full' or 'changed'
					local t = CPUtil.now()
					LrTasks.pcall(function() CatalogSync.sync(service, settings, { heal = heal }) end)
					if heal == 'full' then state.lastFullHeal[sid] = CPUtil.now() end
					timing.sync = timing.sync + (CPUtil.now() - t)

					t = CPUtil.now()
					local remote = RemotePush.remoteFor(settings)
					local staged = remote and not CPUtil.destinationAvailable(rootDir)
					local pending, sig, nOffline = collectPending(service, staged)
					timing.pending = timing.pending + (CPUtil.now() - t)
					local offlineNote = nOffline > 0
						and string.format(' (%d photo(s) with offline originals wait for the volume)', nOffline) or ''
					if #pending == 0 then
						state.lastSig[sid] = ''
						state.unstable[sid] = 0
						summary[#summary + 1] = service:getName() .. ': up to date' .. offlineNote
					else
						local stable = (sig == state.lastSig[sid])
						if not stable then
							state.unstable[sid] = (state.unstable[sid] or 0) + 1
						end
						if state.stalled and state.stalled.done then
							CPUtil.log('the stalled publish has ended')
							state.stalled = nil
							state.abortPublish = false
						end
						if state.stalled then
							summary[#summary + 1] = service:getName() .. ': waiting for a stalled publish to end'
						elseif force or stable or (state.unstable[sid] or 0) >= MAX_UNSTABLE_POLLS then
							t = CPUtil.now()
							local n = publishCollections(pending)
							timing.publish = timing.publish + (CPUtil.now() - t)
							timing.collections = timing.collections + n
							state.lastSig[sid] = nil
							state.unstable[sid] = 0
							summary[#summary + 1] = string.format(
								'%s: published %d collection(s)%s', service:getName(), n, offlineNote)
						else
							state.lastSig[sid] = sig
							summary[#summary + 1] = service:getName() .. ': changes detected, waiting for edits to settle'
						end
					end
					-- a remote destination: push what the publish staged
					if remote then
						t = CPUtil.now()
						local okR, line = LrTasks.pcall(function() return AutoPublish.startPush(remote) end)
						timing.push = timing.push + (CPUtil.now() - t)
						summary[#summary + 1] = service:getName() .. ': '
							.. (okR and tostring(line) or ('push error: ' .. tostring(line)))
					end
					-- after publishing (and pushing), so new folders/ files are in place
					t = CPUtil.now()
					local okI, immich = LrTasks.pcall(function() return Immich.sync(service, settings, force) end)
					timing.immich = timing.immich + (CPUtil.now() - t)
					if okI and immich then
						summary[#summary + 1] = service:getName() .. ': ' .. immich
					elseif not okI then
						CPUtil.log('Immich sync error:', tostring(immich))
					end
				end
			else
				-- log the settings keys once so a settings-nesting problem is visible
				state.warnedNoRoot = state.warnedNoRoot or {}
				if not state.warnedNoRoot[sid] then
					state.warnedNoRoot[sid] = true
					local keys = {}
					for k in pairs(settings) do keys[#keys + 1] = tostring(k) end
					table.sort(keys)
					CPUtil.log('service', service:getName(),
						'has no cp_rootDir; settings keys:', table.concat(keys, ', '))
				end
				summary[#summary + 1] = service:getName() .. ': no destination folder configured'
			end
		end
	end)
	state.busy = false
	local total = CPUtil.now() - t0
	if total >= 10 or timing.collections > 0 then
		CPUtil.log(string.format(
			'cycle took %.1fs: sync %.1fs, pending scan %.1fs, publish %.1fs (%d collection(s)), push %.1fs, immich %.1fs',
			total, timing.sync, timing.pending, timing.publish, timing.collections, timing.push, timing.immich))
	end
	if not ok then
		CPUtil.log('cycle error:', err)
		return 'Error: ' .. tostring(err)
	end
	if #summary == 0 then
		return 'No Catalog Publisher publish service found. Create one in the Publish Services panel.'
	end
	return table.concat(summary, '\n')
end

-- Start a push for every service with a remote destination; returns summary.
-- The outcome arrives in a dialog or bezel when the push ends.
function AutoPublish.pushAllNow()
	local lines = {}
	local ok, err = LrTasks.pcall(function()
		for _, service in ipairs(ourServices()) do
			local remote = RemotePush.remoteFor(CPUtil.serviceSettings(service))
			if remote then
				lines[#lines + 1] = service:getName() .. ': ' .. AutoPublish.startPush(remote, { manual = true })
			end
		end
		if #lines == 0 then lines[1] = 'No service has a remote host configured.' end
	end)
	if not ok then return 'Push failed: ' .. tostring(err) end
	return table.concat(lines, '\n')
end

-- Sync structure only (no publishing) for all services, checking every
-- published file; returns summary.
function AutoPublish.syncAllNow()
	if state.busy then return 'A publish/sync cycle is already running; try again shortly.' end
	state.busy = true
	local lines = {}
	local ok, err = LrTasks.pcall(function()
		local services = ourServices()
		if #services == 0 then
			lines[#lines + 1] = 'No Catalog Publisher publish service found. Create one in the Publish Services panel.'
		end
		for _, service in ipairs(services) do
			local rootDir = CPUtil.serviceSettings(service).cp_rootDir
			if type(rootDir) == 'string' and rootDir ~= ''
				and not CPUtil.destinationAvailable(rootDir)
				and not RemotePush.remoteFor(CPUtil.serviceSettings(service)) then
				lines[#lines + 1] = service:getName()
					.. ': destination not available (not mounted?): ' .. rootDir
			else
				local settings = CPUtil.serviceSettings(service)
				local s = CatalogSync.sync(service, settings, { heal = 'full' })
				state.lastFullHeal[tostring(service.localIdentifier)] = CPUtil.now()
				lines[#lines + 1] = service:getName() .. ': ' .. s
				local remote = RemotePush.remoteFor(settings)
				if remote then
					local okR, line = LrTasks.pcall(function() return AutoPublish.startPush(remote) end)
					lines[#lines + 1] = service:getName() .. ': '
						.. (okR and tostring(line) or ('push error: ' .. tostring(line)))
				end
				local okI, immich = LrTasks.pcall(function() return Immich.sync(service, settings, true) end)
				if okI and immich then
					lines[#lines + 1] = service:getName() .. ': ' .. immich
				elseif not okI then
					lines[#lines + 1] = service:getName() .. ': Immich sync error: ' .. tostring(immich)
				end
			end
		end
	end)
	state.busy = false
	if not ok then return 'Sync failed: ' .. tostring(err) end
	return table.concat(lines, '\n')
end

local function currentInterval()
	local interval = nil
	for _, service in ipairs(ourServices()) do
		local settings = CPUtil.serviceSettings(service)
		local v = tonumber(settings.cp_interval)
		if v then
			interval = interval and math.min(interval, v) or v
		end
	end
	interval = interval or DEFAULT_INTERVAL
	if interval < MIN_INTERVAL then interval = MIN_INTERVAL end
	return interval
end

-- Each start() claims the loop by writing a fresh token to a temp file; a
-- loop from before a plug-in reload sees the token change and exits, so
-- reloads never stack multiple loops.
local tokenPath = LrPathUtils.child(
	LrPathUtils.getStandardFilePath('temp'), 'catalogpublisher-loop-token.txt')

local function readToken()
	local ok, data = LrTasks.pcall(function() return LrFileUtils.readFile(tokenPath) end)
	return ok and data or nil
end

function AutoPublish.start()
	if state.running then return end
	state.running = true
	local myToken = tostring(LrDate.currentTime()) .. '-' .. tostring(math.random(1000000000))
	LrTasks.pcall(function()
		local f = io.open(tokenPath, 'w')
		if f then f:write(myToken) f:close() end
	end)
	LrTasks.startAsyncTask(function()
		LrTasks.sleep(20) -- let Lightroom finish opening the catalog
		CPUtil.log('auto-publish loop started')
		LrTasks.pcall(CPUtil.cleanupJobFiles)
		local lastLogged = nil
		while true do
			local current = readToken()
			if current ~= nil and current ~= myToken then
				CPUtil.log('auto-publish loop superseded (plug-in reloaded); exiting')
				return
			end
			local ok, result = LrTasks.pcall(function() return AutoPublish.cycle(false) end)
			local line = ok and tostring(result) or ('cycle failed: ' .. tostring(result))
			if line ~= lastLogged then -- log state changes, not every quiet poll
				CPUtil.log('cycle:', (line:gsub('\n', ' | ')))
				lastLogged = line
			end
			LrTasks.sleep(currentInterval())
		end
	end)
end

return AutoPublish
