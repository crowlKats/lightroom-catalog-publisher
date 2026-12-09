-- Publish service provider: renders photos to <destination>/<relPath>/,
-- where relPath ('folders/...' or 'collections/...') is stored on each
-- mirrored published collection by CatalogSync.

local LrPathUtils = import 'LrPathUtils'
local LrDialogs = import 'LrDialogs'
local LrView = import 'LrView'
local LrTasks = import 'LrTasks'
local LrApplication = import 'LrApplication'
local LrDate = import 'LrDate'
local LrBinding = import 'LrBinding'

require 'CPUtil'
require 'Immich'
require 'AutoPublish'
require 'RemotePush'

local bind = LrView.bind

local provider = {}

provider.supportsIncrementalPublish = 'only'
-- Videos publish as their original file (linked or copied, never
-- transcoded); the video section stays hidden and its settings below keep
-- Lightroom's own fallback at "original" too.
provider.canExportVideo = true
provider.small_icon = nil

provider.hideSections = { 'exportLocation', 'video', 'watermarking' }

provider.exportPresetFields = {
	{ key = 'cp_rootDir', default = '' },
	{ key = 'cp_remoteHost', default = '' },
	{ key = 'cp_remotePath', default = '' },
	{ key = 'cp_stagingDir', default = '' },
	{ key = 'cp_autoPublish', default = true },
	{ key = 'cp_interval', default = 60 },
	{ key = 'cp_mirrorFolders', default = true },
	{ key = 'cp_mirrorCollections', default = true },
	{ key = 'cp_symlinkCollections', default = false },
	{ key = 'cp_soocPassthrough', default = false },
	{ key = 'cp_soocCopy', default = false },
	{ key = 'cp_excludes', default = '' },
	{ key = 'cp_includeRoots', default = '' },
	{ key = 'cp_mirrorBases', default = '' },
	{ key = 'cp_picksOnly', default = false },
	{ key = 'cp_publishVideos', default = true },
	{ key = 'cp_videoEditSuffix', default = '_edit' },
	{ key = 'LR_export_videoFileHandling', default = 'include' },
	{ key = 'LR_export_videoFormat', default = '4e49434b-4832-3634-fbfb-fbfbfbfbfbfb' },
	{ key = 'LR_export_videoPreset', default = 'original' },
	{ key = 'cp_immichAlbums', default = false },
	{ key = 'cp_immichUrl', default = '' },
	{ key = 'cp_immichApiKey', default = '' },
	{ key = 'cp_immichRoot', default = '' },
}

-- The mirror is managed by the plug-in; don't let renames drift from the catalog.
provider.disableRenamePublishedCollection = true
provider.disableRenamePublishedCollectionSet = true
provider.supportsCustomSortOrder = false

provider.titleForPublishedCollection = 'Mirrored Collection'
provider.titleForPublishedCollectionSet = 'Mirrored Set'

function provider.getCollectionBehaviorInfo(publishSettings)
	return {
		defaultCollectionName = 'Default',
		defaultCollectionCanBeDeleted = true,
		canAddCollection = true,
	}
end

function provider.metadataThatTriggersRepublish(publishSettings)
	return {
		default = false,
		rating = true,
		label = true,
		title = true,
		caption = true,
		keywords = true,
		gps = true,
		dateCreated = true,
	}
end

function provider.shouldDeletePhotosFromServiceOnDeleteFromCatalog(publishSettings, nPhotos)
	return 'delete'
end

function provider.sectionsForTopOfDialog(f, propertyTable)
	return {
		{
			title = 'Catalog Publisher',
			synopsis = bind 'cp_rootDir',

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = 'Destination:',
					alignment = 'right',
					width = LrView.share 'cp_label_width',
				},
				f:static_text {
					title = bind 'cp_rootDir',
					truncation = 'head',
					fill_horizontal = 1,
					width_in_chars = 30,
				},
				f:push_button {
					title = 'Choose…',
					action = function()
						local result = LrDialogs.runOpenPanel {
							title = 'Choose destination folder',
							canChooseFiles = false,
							canChooseDirectories = true,
							canCreateDirectories = true,
							allowsMultipleSelection = false,
						}
						if result and result[1] then
							propertyTable.cp_rootDir = result[1]
						end
					end,
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = 'Push to host:',
					alignment = 'right',
					width = LrView.share 'cp_label_width',
				},
				f:edit_field {
					value = bind 'cp_remoteHost',
					width_in_chars = 14,
					immediate = true,
				},
				f:static_text { title = 'path:' },
				f:edit_field {
					value = bind 'cp_remotePath',
					fill_horizontal = 1,
					width_in_chars = 22,
					immediate = true,
				},
				f:push_button {
					title = 'Test',
					action = function()
						LrTasks.startAsyncTask(function()
							local msg = RemotePush.test {
								cp_rootDir = propertyTable.cp_rootDir,
								cp_remoteHost = propertyTable.cp_remoteHost,
								cp_remotePath = propertyTable.cp_remotePath,
								cp_stagingDir = propertyTable.cp_stagingDir,
							}
							LrDialogs.message('Catalog Publisher: remote', msg, 'info')
						end)
					end,
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = '',
					width = LrView.share 'cp_label_width',
				},
				f:static_text {
					title = 'Optional, for a destination on a mounted share: the share\'s host (a name from ~/.ssh/config or\n'
						.. 'user@host) and the destination\'s path on it. While the share is not mounted, photos are published\n'
						.. 'into the staging folder and pushed to the host with rsync over SSH after each cycle; once there,\n'
						.. 'they leave the staging folder. Needs rsync on the host and SSH access without prompts.',
					font = '<system/small>',
					fill_horizontal = 1,
					height_in_lines = 4,
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = 'Staging folder:',
					alignment = 'right',
					width = LrView.share 'cp_label_width',
				},
				f:static_text {
					title = bind {
						key = 'cp_stagingDir',
						transform = function(v)
							if type(v) == 'string' and v ~= '' then return v end
							return RemotePush.stagingDir {} .. ' (default)'
						end,
					},
					truncation = 'head',
					fill_horizontal = 1,
					width_in_chars = 30,
				},
				f:push_button {
					title = 'Choose…',
					action = function()
						local result = LrDialogs.runOpenPanel {
							title = 'Choose staging folder',
							canChooseFiles = false,
							canChooseDirectories = true,
							canCreateDirectories = true,
							allowsMultipleSelection = false,
						}
						if result and result[1] then
							propertyTable.cp_stagingDir = result[1]
						end
					end,
				},
				f:push_button {
					title = 'Default',
					action = function() propertyTable.cp_stagingDir = '' end,
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = 'Mirror:',
					alignment = 'right',
					width = LrView.share 'cp_label_width',
				},
				f:checkbox { title = 'Folders', value = bind 'cp_mirrorFolders' },
				f:checkbox {
					title = 'Collections',
					value = bind 'cp_mirrorCollections',
					enabled = LrBinding.negativeOfKey('cp_immichAlbums'),
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = '',
					width = LrView.share 'cp_label_width',
				},
				f:checkbox {
					title = 'Symlink collections/ into folders/ (saves disk, macOS only)',
					value = bind 'cp_symlinkCollections',
					enabled = bind 'cp_mirrorFolders',
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = '',
					width = LrView.share 'cp_label_width',
				},
				f:checkbox {
					title = 'Use camera JPEG for unedited photos (SOOC passthrough)',
					value = bind 'cp_soocPassthrough',
				},
				f:checkbox {
					title = 'as copies, not symlinks (self-contained mirror)',
					value = bind 'cp_soocCopy',
					enabled = bind 'cp_soocPassthrough',
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = 'Only photos under:',
					alignment = 'right',
					width = LrView.share 'cp_label_width',
				},
				f:edit_field {
					value = bind 'cp_includeRoots',
					fill_horizontal = 1,
					width_in_chars = 30,
					height_in_lines = 3,
					immediate = true,
				},
				f:push_button {
					title = 'Add…',
					action = function()
						local result = LrDialogs.runOpenPanel {
							title = 'Choose source folder(s) to publish',
							canChooseFiles = false,
							canChooseDirectories = true,
							canCreateDirectories = false,
							allowsMultipleSelection = true,
						}
						if result and #result > 0 then
							local text = tostring(propertyTable.cp_includeRoots or ''):gsub('%s+$', '')
							for _, path in ipairs(result) do
								text = (text == '' and '' or text .. '\n') .. path
							end
							propertyTable.cp_includeRoots = text
						end
					end,
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = '',
					width = LrView.share 'cp_label_width',
				},
				f:static_text {
					title = 'Source folders (one per line). Only photos stored inside them are published,\nin folders/ and collections/ alike. Leave empty to publish the whole catalog.',
					font = '<system/small>',
					fill_horizontal = 1,
					height_in_lines = 2,
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = 'Mirror folders relative to:',
					alignment = 'right',
					width = LrView.share 'cp_label_width',
				},
				f:edit_field {
					value = bind 'cp_mirrorBases',
					fill_horizontal = 1,
					width_in_chars = 30,
					height_in_lines = 3,
					immediate = true,
				},
				f:push_button {
					title = 'Add…',
					action = function()
						local result = LrDialogs.runOpenPanel {
							title = 'Choose the folder(s) mirror paths start below',
							canChooseFiles = false,
							canChooseDirectories = true,
							canCreateDirectories = false,
							allowsMultipleSelection = true,
						}
						if result and #result > 0 then
							local text = tostring(propertyTable.cp_mirrorBases or ''):gsub('%s+$', '')
							for _, path in ipairs(result) do
								text = (text == '' and '' or text .. '\n') .. path
							end
							propertyTable.cp_mirrorBases = text
						end
					end,
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = '',
					width = LrView.share 'cp_label_width',
				},
				f:static_text {
					title = 'Folders inside one of these mirror as their path below it (e.g. 2026/2026-10-14),\ninstead of below the catalog root folder\'s name. Published files move along.',
					font = '<system/small>',
					fill_horizontal = 1,
					height_in_lines = 2,
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = '',
					width = LrView.share 'cp_label_width',
				},
				f:checkbox {
					title = 'Only publish photos flagged as picks',
					value = bind 'cp_picksOnly',
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = '',
					width = LrView.share 'cp_label_width',
				},
				f:checkbox {
					title = 'Include videos (original files, copied or symlinked like SOOC photos)',
					value = bind 'cp_publishVideos',
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = 'Edited video suffix:',
					alignment = 'right',
					width = LrView.share 'cp_label_width',
				},
				f:edit_field {
					value = bind 'cp_videoEditSuffix',
					width_in_chars = 10,
					immediate = true,
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = '',
					width = LrView.share 'cp_label_width',
				},
				f:static_text {
					title = 'A video next to the original, named like it plus this suffix (C0012_edit.mov for C0012.MP4),\npublishes in its place with the original\'s dates and GPS (needs ExifTool, see Stack Bursts).\nLightroom keeps the original; a re-export republishes. Empty to turn off.',
					font = '<system/small>',
					fill_horizontal = 1,
					height_in_lines = 3,
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = 'Exclude:',
					alignment = 'right',
					width = LrView.share 'cp_label_width',
				},
				f:edit_field {
					value = bind 'cp_excludes',
					fill_horizontal = 1,
					width_in_chars = 30,
					immediate = true,
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = '',
					width = LrView.share 'cp_label_width',
				},
				f:static_text {
					title = 'Comma-separated collection/folder paths to skip, * as wildcard.\nExcluding a set skips everything inside it, e.g.: Clients, */Rejects, *private*',
					font = '<system/small>',
					fill_horizontal = 1,
					height_in_lines = 2,
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = 'Auto-publish:',
					alignment = 'right',
					width = LrView.share 'cp_label_width',
				},
				f:checkbox { title = 'Enabled', value = bind 'cp_autoPublish' },
				f:static_text { title = 'Check every' },
				f:edit_field {
					value = bind 'cp_interval',
					width_in_digits = 5,
					min = 15,
					max = 3600,
					precision = 0,
				},
				f:static_text { title = 'seconds' },
			},

			f:row {
				f:static_text {
					title = 'Edits are published once no further changes have happened for a full interval,\nso publishing never runs while you are actively editing.',
					font = '<system/small>',
					fill_horizontal = 1,
					height_in_lines = 2,
				},
			},
		},
		{
			title = 'Immich Albums',
			synopsis = bind 'cp_immichUrl',

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = '',
					width = LrView.share 'cp_immich_label_width',
				},
				f:checkbox {
					title = 'Sync collections to Immich albums (instead of writing collections/)',
					value = bind 'cp_immichAlbums',
					enabled = bind 'cp_mirrorFolders',
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = 'Server URL:',
					alignment = 'right',
					width = LrView.share 'cp_immich_label_width',
				},
				f:edit_field {
					value = bind 'cp_immichUrl',
					enabled = bind 'cp_immichAlbums',
					fill_horizontal = 1,
					width_in_chars = 30,
					immediate = true,
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = 'API key:',
					alignment = 'right',
					width = LrView.share 'cp_immich_label_width',
				},
				f:password_field {
					value = bind 'cp_immichApiKey',
					enabled = bind 'cp_immichAlbums',
					fill_horizontal = 1,
					width_in_chars = 30,
					immediate = true,
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = 'Destination in Immich:',
					alignment = 'right',
					width = LrView.share 'cp_immich_label_width',
				},
				f:edit_field {
					value = bind 'cp_immichRoot',
					enabled = bind 'cp_immichAlbums',
					fill_horizontal = 1,
					width_in_chars = 30,
					immediate = true,
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = '',
					width = LrView.share 'cp_immich_label_width',
				},
				f:static_text {
					title = 'The destination folder\'s path as Immich sees it (e.g. inside its container).\nLeave empty if it is the same path. Immich must import <that path>/folders/ as an external library.',
					font = '<system/small>',
					fill_horizontal = 1,
					height_in_lines = 2,
				},
			},

			f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = '',
					width = LrView.share 'cp_immich_label_width',
				},
				f:push_button {
					title = 'Test Connection',
					enabled = bind 'cp_immichAlbums',
					action = function()
						LrTasks.startAsyncTask(function()
							local settings = {
								cp_immichAlbums = propertyTable.cp_immichAlbums,
								cp_immichUrl = propertyTable.cp_immichUrl,
								cp_immichApiKey = propertyTable.cp_immichApiKey,
								cp_immichRoot = propertyTable.cp_immichRoot,
								cp_rootDir = propertyTable.cp_rootDir,
							}
							local ok, msg = Immich.testConnection(settings)
							LrDialogs.message('Immich connection', msg, ok and 'info' or 'warning')
						end)
					end,
				},
			},
		},
	}
end

-- SOOC passthrough: photos without develop adjustments publish the camera
-- JPEG (the file itself, or the RAW's sidecar JPEG) instead of a Lightroom
-- render. The set of adjusted photos comes from one findPhotos query, cached
-- for the current auto-publish cycle (refreshed every few minutes during a
-- long one) or briefly for a manual publish, so a multi-collection batch
-- reuses it.
local adjustedCache = { time = 0, cycle = nil, set = nil }

local function currentCycle()
	local st = AutoPublish and AutoPublish._state
	if st and st.busy then return st.cycleId end
	return nil
end

local function adjustedSet()
	local now = CPUtil.now()
	local cycle = currentCycle()
	local maxAge = (cycle and adjustedCache.cycle == cycle) and 300 or 60
	if adjustedCache.set and (now - adjustedCache.time) < maxAge then
		return adjustedCache.set
	end
	local set = {}
	local ok = LrTasks.pcall(function()
		local photos = LrApplication.activeCatalog():findPhotos {
			searchDesc = { criteria = 'hasAdjustments', operation = 'isTrue', value = true },
		}
		for _, p in ipairs(photos or {}) do
			set[p.localIdentifier] = true
		end
	end)
	if not ok then
		CPUtil.log('SOOC: hasAdjustments query failed; falling back to rendering everything')
		return nil
	end
	adjustedCache.time = now
	adjustedCache.cycle = cycle
	adjustedCache.set = set
	return set
end

local SIDECAR_EXTS = { 'JPG', 'jpg', 'JPEG', 'jpeg' }

-- Candidate camera-JPEG paths for an unedited photo, in order of preference
-- (the caller checks which exist, in one batch), or nil when it must render.
local function soocCandidates(photo, m, adjusted)
	if adjusted == nil or type(m) ~= 'table' then return nil end
	local id = photo.localIdentifier
	if not id or adjusted[id] then return nil end
	-- crops don't count as 'hasAdjustments', but must render
	if m.isCropped or type(m.path) ~= 'string' then return nil end
	if m.fileFormat == 'JPG' then return { m.path } end
	if m.fileFormat == 'RAW' or m.fileFormat == 'DNG' then
		local base = LrPathUtils.removeExtension(m.path)
		local list = {}
		for i, ext in ipairs(SIDECAR_EXTS) do list[i] = base .. '.' .. ext end
		return list
	end
	return nil
end

-- Whether the destination volume accepts symlinks (SMB shares often
-- don't), probed once per destination. A photo whose render was skipped can't
-- fall back to rendering, so symlinks are only planned when this holds.
local symlinkSupport = {}

local function symlinksSupported(rootDir)
	if not MAC_ENV then return false end
	if symlinkSupport[rootDir] == nil then
		local probe = LrPathUtils.child(rootDir, '.catalogpublisher-symlink-test')
		symlinkSupport[rootDir] = CPUtil.makeSymlink(probe, LrPathUtils.child(rootDir, 'folders')) and true or false
		CPUtil.removeFileOrLink(probe)
		if not symlinkSupport[rootDir] then
			CPUtil.log('symlinks not supported at', rootDir, '- storing real files instead')
		end
	end
	return symlinkSupport[rootDir]
end

-- Same-named files: when the plain name is taken by a file that is not this
-- photo's own previous export, the photo gets a name suffixed with its stable
-- local identifier. The suffix is deterministic, so republishing keeps
-- overwriting the same file, and if the conflicting photo goes away the next
-- republish migrates back to the plain name (cleaning up the suffixed file).
local function suffixedName(filename, photoId)
	local base = LrPathUtils.removeExtension(filename)
	local ext = LrPathUtils.extension(filename)
	local name = base .. '-lrid' .. tostring(photoId)
	if ext and ext ~= '' then name = name .. '.' .. ext end
	return name
end

-- Lets the auto-publish loop tell a slow publish from a stuck one.
local function touchActivity()
	if AutoPublish and AutoPublish._state then
		AutoPublish._state.lastActivity = CPUtil.now()
	end
end

-- How many queued writes go into one shell process. Symlinks are nearly
-- free; copies and moves can each take a second over a network, and the
-- progress bar only advances between batches.
local BATCH_WEIGHT = 100
local WEIGHT_LINK, WEIGHT_COPY = 1, 10

function provider.processRenderedPhotos(functionContext, exportContext)
	local t0 = CPUtil.now()
	local settings = exportContext.propertyTable
	local rootDir = CPUtil.setting(settings, 'cp_rootDir')
	local pubCollection = exportContext.publishedCollection
	local exportSession = exportContext.exportSession

	if type(rootDir) ~= 'string' or rootDir == '' then
		error('Catalog Publisher: no destination folder configured. Edit the publish service settings.')
	end
	local remote = RemotePush.remoteFor(settings)
	local mounted = CPUtil.destinationAvailable(rootDir)
	-- not mounted but pushable: write to the staging folder instead; the
	-- recorded paths stay destination paths
	local staged = (remote and not mounted) and true or false
	if not mounted and not remote then
		-- Destination not mounted: skip every rendition without rendering and
		-- return. Nothing gets recorded, so the photos simply stay pending
		-- and publish once the volume is back. Never error() here: that
		-- surfaces as a modal popup on every automatic publish.
		CPUtil.log('publish skipped: destination not available:', rootDir)
		local skipped = 0
		for _, rendition in exportSession:renditions() do
			LrTasks.pcall(function() rendition:skipRender() end)
			skipped = skipped + 1
		end
		-- A manual publish from the panel gets a transient bezel (no dialog);
		-- the background loop never reaches this point once reloaded.
		if not (AutoPublish and AutoPublish._state and AutoPublish._state.busy) then
			LrTasks.pcall(function()
				LrDialogs.showBezel(string.format(
					'Catalog Publisher: destination not mounted, %d photo(s) left pending', skipped))
			end)
		end
		return
	end

	local relPath = CPUtil.relPathFor(pubCollection)
	local targetDir = CPUtil.toAbsolute(rootDir, relPath)
	local writeRoot = staged and remote.staging or rootDir
	local function writePath(p) return staged and remote.stagePath(p) or p end

	-- Symlink mode: collections/ entries link to the photo's folders/ copy
	-- instead of storing a second rendered file.
	local useSymlinks = MAC_ENV
		and CPUtil.setting(settings, 'cp_symlinkCollections')
		and CPUtil.setting(settings, 'cp_mirrorFolders') ~= false
		and relPath:sub(1, 12) == 'collections/'

	local soocEnabled = CPUtil.setting(settings, 'cp_soocPassthrough')
	local soocCopy = CPUtil.setting(settings, 'cp_soocCopy')
	local adjusted = soocEnabled and adjustedSet() or nil
	local canLink = (useSymlinks or (soocEnabled and not soocCopy))
		and symlinksSupported(writeRoot)
	-- Videos are never rendered: the original is linked (the SOOC link
	-- rule: passthrough on, as symlinks, destination mounted) or copied.
	local linkVideos = canLink and soocEnabled and not soocCopy and not remote

	local serviceId = exportContext.publishService
		and exportContext.publishService.localIdentifier or nil
	local folderCopyCache = {} -- folder-collection localId -> { photoLocalId = remoteId }

	-- Find the on-disk path of this photo's folders/ copy in this service.
	local function folderCopyFor(photo)
		local okC, colls = LrTasks.pcall(function() return photo:getContainedPublishedCollections() end)
		if not okC or type(colls) ~= 'table' then return nil end
		for _, coll in ipairs(colls) do
			local sameService = true
			LrTasks.pcall(function()
				local svc = coll:getService()
				if serviceId and svc then
					sameService = (svc.localIdentifier == serviceId)
				end
			end)
			if sameService then
				local okR, rp = LrTasks.pcall(function() return CPUtil.relPathFor(coll) end)
				if okR and type(rp) == 'string' and rp:sub(1, 8) == 'folders/' then
					local cid = tostring(coll.localIdentifier)
					local map = folderCopyCache[cid]
					if not map then
						map = {}
						LrTasks.pcall(function()
							for _, pp in ipairs(coll:getPublishedPhotos() or {}) do
								local okP, p = LrTasks.pcall(function() return pp:getPhoto() end)
								if okP and p and p.localIdentifier then
									map[p.localIdentifier] = CPUtil.localPathFor(pp:getRemoteId(), rootDir)
								end
								CPUtil.breathe()
							end
						end)
						folderCopyCache[cid] = map
					end
					local rid = map[photo.localIdentifier]
					if type(rid) == 'string' and rid ~= '' then return rid end
				end
			end
		end
		return nil
	end

	-- 1. Gather the renditions before rendering starts. Everything that
	-- needs a disk or catalog lookup is collected here and resolved in bulk:
	-- one metadata batch and one existence check for the whole collection,
	-- instead of several calls (each a process spawn on macOS) per photo.
	local items, photos, byId = {}, {}, {}
	local function newItem(rendition)
		local photo = rendition.photo
		local oldPath = rendition.publishedPhotoId
		if type(oldPath) ~= 'string' or oldPath == '' then oldPath = nil end
		if oldPath then oldPath = CPUtil.localPathFor(oldPath, rootDir) end
		local it = { rendition = rendition, photo = photo, id = photo.localIdentifier, oldPath = oldPath }
		if it.id then byId[it.id] = it end
		return it
	end
	for _, rendition in exportSession:renditions() do
		local it = newItem(rendition)
		local okD, destPath = LrTasks.pcall(function() return rendition.destinationPath end)
		if okD and type(destPath) == 'string' and destPath ~= '' then
			it.leaf = LrPathUtils.leafName(destPath)
		end
		items[#items + 1] = it
		photos[#photos + 1] = it.photo
		CPUtil.breathe()
	end
	local nPhotos = #items

	local meta = {}
	if nPhotos > 0 then
		meta = CPUtil.batchRawMetadata(LrApplication.activeCatalog(), photos, { 'isCropped', 'fileFormat', 'path', 'fileSize' }) or {}
	end
	for _, it in ipairs(items) do
		local m = meta[it.photo]
		if m and m.fileFormat == 'VIDEO' and type(m.path) == 'string' and m.path ~= '' then
			it.video = m.path
			it.bytes = tonumber(m.fileSize) or 0
			-- the file keeps its own name (destinationPath would apply the
			-- export's extension case)
			it.leaf = LrPathUtils.leafName(m.path)
		end
	end

	-- Edited videos: a sibling of the original named <base><suffix>.<ext> (a
	-- DaVinci Resolve render, say) publishes in the original's place, under
	-- the original's name with the edit's extension. Lightroom keeps showing
	-- the original; the copy gets the original's dates and GPS (see
	-- CPUtil.exiftoolCopyCommand) so Immich files it with the clip it came
	-- from. Found in a batch of their own: the name decides the target path,
	-- which the main batch below asks about.
	local editSuffix = CPUtil.videoEditSuffix(settings)
	local editFix = nil -- { exiftool = path } once an edit is found
	if editSuffix then
		local editGroups, editOwners = {}, {}
		for _, it in ipairs(items) do
			if it.video then
				editGroups[#editGroups + 1] = CPUtil.videoEditCandidates(it.video, editSuffix)
				editOwners[#editGroups] = it
			end
		end
		if #editGroups > 0 then
			local found = CPUtil.firstExisting(editGroups)
			for i, it in ipairs(editOwners) do
				local edit = found[i]
				if edit then
					it.videoEdit = edit
					-- the edit's extension, unless it is the original's in
					-- another case (the same file on a case-insensitive volume)
					local ext = LrPathUtils.extension(edit)
					if ext:lower() ~= LrPathUtils.extension(it.leaf):lower() then
						it.leaf = LrPathUtils.removeExtension(it.leaf) .. '.' .. ext
					end
					local size = CPUtil.fileSize(edit)
					if size > 0 then it.bytes = size end
					if not editFix then
						local exiftool = CPUtil.exiftoolPath()
						if CPUtil.exists(exiftool) then
							editFix = { exiftool = exiftool }
						else
							editFix = {}
							CPUtil.log('edited videos publish without the original\'s dates: no ExifTool at', exiftool)
						end
					end
				end
			end
		end
	end

	-- Originals on a volume that is not mounted right now (a NAS while
	-- away) cannot be rendered. Those photos are skipped and stay pending
	-- for a later publish, instead of failing one by one and bringing up
	-- Lightroom's "file could not be found" dialog.
	local originalPaths, byPath = {}, {}
	for _, it in ipairs(items) do
		local m = meta[it.photo]
		if m and type(m.path) == 'string' and m.path ~= '' then
			originalPaths[#originalPaths + 1] = m.path
			byPath[m.path] = it
		end
	end
	local offline = 0
	if #originalPaths > 0 then
		local missing = CPUtil.missingFiles(originalPaths)
		for path, it in pairs(byPath) do
			if missing[path] then
				it.offline = true
				offline = offline + 1
			end
		end
	end

	-- every path question for the collection, answered by one shell job:
	-- which camera JPEG exists (first hit wins), whether the plain target
	-- name is taken, whether the folders/ copy is there
	local groups = {}
	local function ask(candidates)
		groups[#groups + 1] = candidates
		return #groups
	end
	for _, it in ipairs(items) do
		if it.offline then
			LrTasks.pcall(function() it.rendition:skipRender() end)
		elseif it.leaf then
			it.plain = LrPathUtils.child(targetDir, it.leaf)
			if it.plain ~= it.oldPath then it.plainQ = ask { it.plain } end
			if adjusted then
				it.sooc = soocCandidates(it.photo, meta[it.photo], adjusted)
				if it.sooc then it.soocQ = ask(it.sooc) end
			end
			if useSymlinks and canLink then
				it.folderCopy = folderCopyFor(it.photo)
				if it.folderCopy then it.folderCopyQ = ask { it.folderCopy } end
			end
			CPUtil.breathe()
		end
	end
	local found = CPUtil.firstExisting(groups, remote)

	-- 2. Photos that don't need Lightroom's render: the camera JPEG (SOOC
	-- passthrough) or a symlink to the folders/ copy. Rendering reads the
	-- original, which on a slow network volume is the expensive part, so
	-- these skip the render entirely. skipRender() only works before
	-- rendering starts, which exportContext:renditions() does.
	for _, it in ipairs(items) do
		if it.leaf then
			local src = it.soocQ and found[it.soocQ]
			local folderCopy = it.folderCopyQ and found[it.folderCopyQ] and it.folderCopy
			-- (a folders/ copy made before the edit existed, or of another
			-- extension, is not this file: copy the edit instead)
			if folderCopy and it.videoEdit and LrPathUtils.leafName(folderCopy) ~= it.leaf then
				folderCopy = nil
			end
			if folderCopy and (it.video or not src) then
				it.shortcut = { src = folderCopy, link = true }
			elseif it.videoEdit and not it.offline then
				-- never a link: the published file gets its own metadata
				it.shortcut = { src = it.videoEdit, link = false,
					fix = editFix and editFix.exiftool and { exiftool = editFix.exiftool, from = it.video } or nil }
			elseif it.video and not it.offline then
				it.shortcut = { src = it.video, link = linkVideos }
			elseif src then
				-- (a link to an original outside the mirror would dangle on a remote)
				it.shortcut = { src = src, link = canLink and not soocCopy and not remote }
			end
			-- (no folders/ copy yet, e.g. it publishes later: render and store
			-- a real file; it becomes a symlink when this photo republishes)
			if it.shortcut and not LrTasks.pcall(function() it.rendition:skipRender() end) then
				it.shortcut = nil
			end
		end
	end

	-- 3. Where each file goes: the plain name, unless a file of another
	-- photo (or another photo in this batch) already has it.
	local claimed = {}
	for _, it in ipairs(items) do
		if it.plain and it.plain == it.oldPath then
			it.target = it.plain
			claimed[it.plain] = true
		end
	end
	for _, it in ipairs(items) do
		if it.plain and not it.target then
			local target = it.plain
			if claimed[target] or (it.plainQ and found[it.plainQ]) then
				target = LrPathUtils.child(targetDir, suffixedName(it.leaf, it.id))
			end
			it.target = target
			claimed[target] = true
		end
	end

	-- 4. Render what needs rendering, and write everything out in batches:
	-- one shell process per batch instead of several per photo. Lightroom
	-- keeps rendering ahead while a batch is written.
	exportContext:configureProgress {
		title = string.format('Publishing %d photo(s) to %s', nPhotos, relPath),
	}
	local counts = { linked = 0, copied = 0, rendered = 0, failed = 0, edited = 0 }
	local failures = {}
	local aborted = nil -- why the rest of this publish is being failed fast
	local function fail(it, msg)
		counts.failed = counts.failed + 1
		if #failures < 3 then failures[#failures + 1] = msg end
		LrTasks.pcall(function() it.rendition:uploadFailed(msg) end)
	end

	local queue, weight = {}, 0
	local function flush()
		if #queue == 0 then return end
		local ops, prune = {}, {}
		for i, q in ipairs(queue) do
			-- the previous copy goes once the new one is in place, when the
			-- path changed (never anything outside the destination)
			local cleanup = q.it.oldPath
			if cleanup == q.it.target or not (cleanup and cleanup:sub(1, #rootDir + 1) == rootDir .. '/') then
				cleanup = nil
			end
			ops[i] = { id = i, op = q.op, src = q.src, dest = writePath(q.it.target),
				cleanup = cleanup and writePath(cleanup) or nil, oldPath = cleanup, fix = q.fix }
		end
		-- a copy of a large video gets time to finish: one second per
		-- megabyte on top of the usual budget
		local largest = 0
		for _, q in ipairs(queue) do
			if q.op ~= 'link' and (q.it.bytes or 0) > largest then largest = q.it.bytes end
		end
		local results, err, stalled = CPUtil.applyFileOps(ops, touchActivity,
			{ stall = CPUtil.TIMEOUTS.BATCH_STALL + math.floor(largest / 1e6) })
		local written = 0
		for i, q in ipairs(queue) do
			if results[i] then
				q.it.rendition:recordPublishedPhotoId(q.it.target)
				counts[q.kind] = counts[q.kind] + 1
				if q.it.videoEdit then counts.edited = counts.edited + 1 end
				written = written + 1
				if ops[i].cleanup then
					prune[#prune + 1] = LrPathUtils.parent(ops[i].cleanup)
					-- the old file on the host goes with the next push
					if staged then remote.queueDeletes({ ops[i].oldPath }) end
				end
			else
				fail(q.it, 'Failed to write ' .. q.it.target)
			end
		end
		if #prune > 0 then CPUtil.pruneEmptyDirsAll(prune, writeRoot) end
		if type(err) == 'string' and err:find('%S') then
			CPUtil.log('publish', relPath, 'file errors:', (err:gsub('%s+$', ''):sub(1, 500)))
		end
		if stalled then
			-- the destination stopped taking writes: what was written is
			-- recorded, the rest of the collection stays pending
			aborted = 'destination stalled'
			CPUtil.log(string.format('publish %s: writes stalled after %d of %d file(s); the rest stay pending',
				relPath, written, #queue))
		end
		queue, weight = {}, 0
		touchActivity()
	end
	local function enqueue(it, op, src, kind, w, fix)
		queue[#queue + 1] = { it = it, op = op, src = src, kind = kind, fix = fix }
		weight = weight + w
		if weight >= BATCH_WEIGHT then flush() end
	end

	touchActivity()
	for _, rendition in exportContext:renditions { stopIfCanceled = true } do
		local it = byId[rendition.photo.localIdentifier] or newItem(rendition)
		it.rendition = rendition
		if not aborted and AutoPublish and AutoPublish._state and AutoPublish._state.abortPublish then
			aborted = 'publish aborted after making no progress'
		end
		if aborted then
			-- no more waiting for renders or writes; the photo stays pending
			fail(it, aborted .. ': ' .. tostring(it.target or it.leaf or '?'))
		elseif rendition.wasSkipped then
			if it.offline then
				-- nothing recorded: the photo stays pending
			elseif it.shortcut then
				if it.shortcut.link then
					enqueue(it, 'link', it.shortcut.src, 'linked', WEIGHT_LINK)
				else
					enqueue(it, 'copy', it.shortcut.src, 'copied', WEIGHT_COPY, it.shortcut.fix)
				end
			end
		else
			local success, pathOrMessage = rendition:waitForRender()
			touchActivity()
			if success then
				if not it.target then
					-- destinationPath was unavailable up front: name it now
					local leaf = LrPathUtils.leafName(pathOrMessage)
					local plain = LrPathUtils.child(targetDir, leaf)
					if plain ~= it.oldPath and (claimed[plain] or CPUtil.exists(plain) or (remote and remote.has(plain))) then
						plain = LrPathUtils.child(targetDir, suffixedName(leaf, it.id))
					end
					it.target = plain
					claimed[plain] = true
				end
				enqueue(it, 'move', pathOrMessage, 'rendered', WEIGHT_COPY)
			else
				fail(it, tostring(pathOrMessage))
			end
		end
	end
	if aborted then
		for _, q in ipairs(queue) do fail(q.it, aborted .. ': ' .. tostring(q.it.target)) end
		queue = {}
	else
		flush()
	end

	if nPhotos > 0 then
		CPUtil.log(string.format('published %s: %d photo(s) in %.1fs (%d linked, %d copied, %d rendered, %d failed)',
			relPath, nPhotos, CPUtil.now() - t0, counts.linked, counts.copied, counts.rendered, counts.failed))
		for _, msg in ipairs(failures) do CPUtil.log('  failed:', msg) end
		if counts.edited > 0 then
			CPUtil.log(string.format('  %d video(s) published as their edit', counts.edited))
		end
		if offline > 0 then
			CPUtil.log(string.format('  left pending: %d photo(s) whose originals are on a volume that is not mounted', offline))
		end
	end
end

function provider.deletePhotosFromPublishedCollection(publishSettings, arrayOfPhotoIds, deletedCallback, localCollectionId)
	local rootDir = CPUtil.setting(publishSettings, 'cp_rootDir')
	local haveRoot = type(rootDir) == 'string' and rootDir ~= ''
	if haveRoot and not CPUtil.destinationAvailable(rootDir) and not RemotePush.remoteFor(publishSettings) then
		-- don't acknowledge deletions we couldn't perform; Lightroom keeps
		-- them pending and retries once the destination is mounted again
		CPUtil.log('delete: destination not available, deferring', #arrayOfPhotoIds, 'deletion(s)')
		return
	end
	if haveRoot then
		local paths = {}
		for _, photoId in ipairs(arrayOfPhotoIds) do
			if type(photoId) == 'string' and photoId ~= '' then paths[#paths + 1] = photoId end
		end
		local remote = RemotePush.remoteFor(publishSettings)
		LrTasks.pcall(function() CPUtil.deletePublishedFiles(paths, rootDir, remote) end)
	end
	for _, photoId in ipairs(arrayOfPhotoIds) do
		deletedCallback(photoId)
	end
end

function provider.deletePublishedCollection(publishSettings, info)
	local rootDir = CPUtil.setting(publishSettings, 'cp_rootDir')
	if type(rootDir) ~= 'string' or rootDir == '' then return end
	local coll = info and info.publishedCollection
	if not coll then return end
	LrTasks.pcall(function()
		local paths = {}
		for _, pp in ipairs(coll:getPublishedPhotos() or {}) do
			local ok, remoteId = LrTasks.pcall(function() return pp:getRemoteId() end)
			if ok and type(remoteId) == 'string' then paths[#paths + 1] = remoteId end
		end
		CPUtil.deletePublishedFiles(paths, rootDir, RemotePush.remoteFor(publishSettings))
	end)
end

return provider
