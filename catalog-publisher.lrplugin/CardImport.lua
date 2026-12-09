-- Plug-in driven import: copies files from a memory card (or any folder)
-- into a date folder under the destination, adds them to the catalog with a
-- develop preset (optionally a different one for flash shots) and/or a
-- metadata preset, and stacks burst frames at add time via
-- catalog:addPhoto(path, stackWithPhoto). This replaces Lightroom's Import
-- dialog for the "copy + preset + stack" case; the SDK offers no hook into
-- the real import, and no way to stack existing photos.

local LrApplication = import 'LrApplication'
local LrTasks = import 'LrTasks'
local LrPathUtils = import 'LrPathUtils'
local LrFileUtils = import 'LrFileUtils'
local LrDate = import 'LrDate'
local LrDialogs = import 'LrDialogs'
local LrView = import 'LrView'
local LrBinding = import 'LrBinding'
local LrPrefs = import 'LrPrefs'
local LrProgressScope = import 'LrProgressScope'
local LrSelection = import 'LrSelection'
local LrApplicationView = import 'LrApplicationView'

require 'CPUtil'
require 'CPJson'
require 'BurstGroup'

CardImport = CardImport or {}

local RAW_EXTS = { arw = true, dng = true, cr2 = true, cr3 = true, nef = true, raf = true, orf = true, rw2 = true, pef = true }
local JPEG_EXTS = { jpg = true, jpeg = true }
local HEIF_EXTS = { hif = true, heic = true, heif = true }
local VIDEO_EXTS = { mp4 = true, mov = true }
local SIDECAR_EXTS = { xmp = true }

local NONE = '__none__'
local SAME = '__same__' -- flash preset: use the regular develop preset

local function extOf(path)
	return string.lower(LrPathUtils.extension(path) or '')
end

local function kindOf(path)
	local e = extOf(path)
	if RAW_EXTS[e] then return 'raw' end
	if JPEG_EXTS[e] then return 'jpeg' end
	if HEIF_EXTS[e] then return 'heif' end
	if VIDEO_EXTS[e] then return 'video' end
	if SIDECAR_EXTS[e] then return 'xmp' end
	return nil
end

-- Folders a memory card keeps media in, relative to its root. Stills go
-- to DCIM; Sony cameras write XAVC clips to PRIVATE/M4ROOT/CLIP (the
-- THMBNL folder next to it holds JPEG thumbnails, which are not wanted).
local CARD_MEDIA_DIRS = { 'DCIM', 'PRIVATE/M4ROOT/CLIP' }

local function isCardRoot(path)
	return LrFileUtils.exists(LrPathUtils.child(path, 'DCIM')) == 'directory'
end

-- Volumes that look like memory cards (have a DCIM folder); returns the
-- volume roots so the clip folder next to DCIM is imported too.
local function detectCards()
	local cards = {}
	if not MAC_ENV then return cards end
	local ok = LrTasks.pcall(function()
		for vol in LrFileUtils.directoryEntries('/Volumes') do
			if isCardRoot(vol) then cards[#cards + 1] = vol end
		end
	end)
	table.sort(cards)
	return cards
end

-- The folders to scan for a source: on a card root the known media
-- folders (so the card's own XML, database and thumbnail files stay out
-- of the way); anywhere else the folder itself.
local function scanRoots(source)
	if not isCardRoot(source) then return { source } end
	local roots = {}
	for _, rel in ipairs(CARD_MEDIA_DIRS) do
		local dir = CPUtil.toAbsolute(source, rel)
		if LrFileUtils.exists(dir) == 'directory' then roots[#roots + 1] = dir end
	end
	return roots
end
CardImport._scanRoots = scanRoots -- exposed for offline tests

function CardImport.settings()
	local prefs = LrPrefs.prefsForPlugin()
	local s = {
		source = prefs.ci_source,
		destRoot = prefs.ci_destRoot,
		folderFormat = prefs.ci_folderFormat,
		developPreset = prefs.ci_developPreset,
		flashPreset = prefs.ci_flashPreset,
		metadataPreset = prefs.ci_metadataPreset,
		stack = prefs.ci_stack,
		collapse = prefs.ci_collapse,
		jpegSeparate = prefs.ci_jpegSeparate,
		skipExisting = prefs.ci_skipExisting,
	}
	if type(s.source) ~= 'string' then s.source = '' end
	-- earlier versions remembered the DCIM folder itself; the card root
	-- also covers the clip folder next to it
	if LrPathUtils.leafName(s.source) == 'DCIM' then s.source = LrPathUtils.parent(s.source) or s.source end
	if type(s.destRoot) ~= 'string' then s.destRoot = '' end
	if type(s.folderFormat) ~= 'string' or s.folderFormat == '' then s.folderFormat = '%Y/%Y-%m-%d' end
	if type(s.developPreset) ~= 'string' or s.developPreset == '' then s.developPreset = NONE end
	if type(s.flashPreset) ~= 'string' or s.flashPreset == '' then s.flashPreset = SAME end
	if type(s.metadataPreset) ~= 'string' or s.metadataPreset == '' then s.metadataPreset = NONE end
	if s.stack == nil then s.stack = true end
	if s.collapse == nil then s.collapse = false end
	if s.jpegSeparate == nil then s.jpegSeparate = false end
	if s.skipExisting == nil then s.skipExisting = true end
	return s
end

local function saveSettings(s)
	local prefs = LrPrefs.prefsForPlugin()
	prefs.ci_source = s.source
	prefs.ci_destRoot = s.destRoot
	prefs.ci_folderFormat = s.folderFormat
	prefs.ci_developPreset = s.developPreset
	prefs.ci_flashPreset = s.flashPreset
	prefs.ci_metadataPreset = s.metadataPreset
	prefs.ci_stack = s.stack
	prefs.ci_collapse = s.collapse
	prefs.ci_jpegSeparate = s.jpegSeparate
	prefs.ci_skipExisting = s.skipExisting
end

-- Develop presets are remembered by "folder / name": preset:getUuid()
-- returns a different ID in every Lightroom session, so a saved UUID never
-- matches again. Returns the popup items and the current UUID per item.
local function developPresetItems()
	local items = { { title = 'None', value = NONE } }
	local uuids = {}
	LrTasks.pcall(function()
		for _, folder in ipairs(LrApplication.developPresetFolders() or {}) do
			local fname = folder:getName()
			for _, preset in ipairs(folder:getDevelopPresets() or {}) do
				local key = fname .. ' / ' .. preset:getName()
				if not uuids[key] then
					items[#items + 1] = { title = key, value = key }
					uuids[key] = preset:getUuid()
				end
			end
		end
	end)
	return items, uuids
end

-- Remembered by name too, like develop presets.
local function metadataPresetItems()
	local items = { { title = 'None', value = NONE } }
	local list, uuids = {}, {}
	LrTasks.pcall(function()
		for name, uuid in pairs(LrApplication.metadataPresets() or {}) do
			list[#list + 1] = { title = tostring(name), value = tostring(name) }
			uuids[tostring(name)] = tostring(uuid)
		end
	end)
	table.sort(list, function(a, b) return a.title < b.title end)
	for _, it in ipairs(list) do items[#items + 1] = it end
	return items, uuids
end

local function ensureValue(items, value, fallback)
	for _, it in ipairs(items) do
		if it.value == value then return value end
	end
	return fallback or NONE
end

-- Root folders of the catalog (what the Folders panel shows at top level),
-- like the native Import dialog's Destination tree. Mounted ones first.
local function catalogRootFolders()
	local paths = {}
	LrTasks.pcall(function()
		for _, folder in ipairs(LrApplication.activeCatalog():getFolders() or {}) do
			local okP, path = LrTasks.pcall(function() return folder:getPath() end)
			if okP and type(path) == 'string' and path ~= '' then
				paths[#paths + 1] = { path = path, mounted = LrFileUtils.exists(path) == 'directory' }
			end
		end
	end)
	table.sort(paths, function(a, b)
		if a.mounted ~= b.mounted then return a.mounted end
		return a.path < b.path
	end)
	return paths
end

function CardImport.showDialog(context)
	local s = CardImport.settings()
	local cards = detectCards()
	if s.source == '' or not LrFileUtils.exists(s.source) then
		s.source = cards[1] or s.source
	end
	local roots = catalogRootFolders()
	if s.destRoot == '' then
		-- default to the first mounted root folder, as the native importer
		-- defaults to a folder you already use
		for _, r in ipairs(roots) do
			if r.mounted then s.destRoot = r.path break end
		end
	end
	local rootItems = {}
	for _, r in ipairs(roots) do
		rootItems[#rootItems + 1] = {
			title = r.path .. (r.mounted and '' or '  (not mounted)'),
			value = r.path,
		}
	end
	local devItems, devUuids = developPresetItems()
	local flashItems = { { title = 'Same as without flash', value = SAME } }
	for _, it in ipairs(devItems) do flashItems[#flashItems + 1] = it end
	local metaItems, metaUuids = metadataPresetItems()

	local props = LrBinding.makePropertyTable(context)
	props.source = s.source
	props.destRoot = s.destRoot
	props.folderFormat = s.folderFormat
	props.developPreset = ensureValue(devItems, s.developPreset)
	props.flashPreset = ensureValue(flashItems, s.flashPreset, SAME)
	props.metadataPreset = ensureValue(metaItems, s.metadataPreset)
	props.stack = s.stack
	props.collapse = s.collapse
	props.jpegSeparate = s.jpegSeparate
	props.skipExisting = s.skipExisting

	local f = LrView.osFactory()
	local bind = LrView.bind
	local labelWidth = LrView.share 'ci_label'

	local function pathRow(label, key, chooseTitle, dirs)
		return f:row {
			spacing = f:label_spacing(),
			f:static_text { title = label, alignment = 'right', width = labelWidth },
			f:edit_field { value = bind(key), width_in_chars = 40, immediate = true },
			f:push_button {
				title = 'Choose…',
				action = function()
					local r = LrDialogs.runOpenPanel {
						title = chooseTitle,
						canChooseFiles = not dirs,
						canChooseDirectories = dirs,
						canCreateDirectories = dirs,
						allowsMultipleSelection = false,
					}
					if r and r[1] then props[key] = r[1] end
				end,
			},
		}
	end

	local cardNote = #cards > 0
		and ('Cards detected: ' .. table.concat(cards, ', '))
		or 'No memory card with a DCIM folder detected; choose any source folder.'

	local contents = f:column {
		bind_to_object = props,
		spacing = f:control_spacing(),

		pathRow('Source:', 'source', 'Choose the card or source folder', true),
		f:row {
			f:static_text { title = '', width = labelWidth },
			f:static_text { title = cardNote, font = '<system/small>', width_in_chars = 60, truncation = 'middle' },
		},
		pathRow('Destination:', 'destRoot', 'Choose the destination root folder', true),
		#rootItems > 0 and f:row {
			spacing = f:label_spacing(),
			f:static_text { title = '', width = labelWidth },
			f:static_text { title = 'Catalog folders:', font = '<system/small>' },
			f:popup_menu {
				value = bind 'destRoot',
				items = rootItems,
				width_in_chars = 40,
				font = '<system/small>',
			},
		} or f:row {},
		f:row {
			spacing = f:label_spacing(),
			f:static_text { title = 'Folder:', alignment = 'right', width = labelWidth },
			f:edit_field { value = bind 'folderFormat', width_in_chars = 20, immediate = true },
			f:static_text {
				title = 'strftime pattern from capture date, e.g. %Y/%Y-%m-%d → 2026/2026-09-20',
				font = '<system/small>',
			},
		},
		f:row {
			spacing = f:label_spacing(),
			f:static_text { title = 'Develop preset:', alignment = 'right', width = labelWidth },
			f:popup_menu { value = bind 'developPreset', items = devItems, width_in_chars = 40 },
		},
		f:row {
			spacing = f:label_spacing(),
			f:static_text { title = 'With flash:', alignment = 'right', width = labelWidth },
			f:popup_menu { value = bind 'flashPreset', items = flashItems, width_in_chars = 40 },
		},
		f:row {
			f:static_text { title = '', width = labelWidth },
			f:static_text {
				title = 'Used for photos whose EXIF says the flash fired (read with ExifTool)',
				font = '<system/small>',
			},
		},
		f:row {
			spacing = f:label_spacing(),
			f:static_text { title = 'Metadata preset:', alignment = 'right', width = labelWidth },
			f:popup_menu { value = bind 'metadataPreset', items = metaItems, width_in_chars = 40 },
		},
		f:row {
			spacing = f:label_spacing(),
			f:static_text { title = 'Bursts:', alignment = 'right', width = labelWidth },
			f:checkbox { title = 'Stack burst frames (needs ExifTool, see Stack Bursts settings)', value = bind 'stack' },
		},
		f:row {
			f:static_text { title = '', width = labelWidth },
			f:checkbox {
				title = 'Collapse stacks afterwards (drives Photo > Stacking via System Events)',
				value = bind 'collapse',
				enabled = bind 'stack',
			},
		},
		f:row {
			spacing = f:label_spacing(),
			f:static_text { title = 'Files:', alignment = 'right', width = labelWidth },
			f:checkbox { title = 'Skip files already present at the destination (same size)', value = bind 'skipExisting' },
		},
		f:row {
			f:static_text { title = '', width = labelWidth },
			f:checkbox { title = 'Add JPEGs that pair with a raw as separate photos', value = bind 'jpegSeparate' },
		},
		f:row {
			f:static_text {
				title = 'Raws, JPEGs, HEIF (.hif) and videos are copied (on a card: DCIM and PRIVATE/M4ROOT/CLIP).\n'
					.. 'JPEGs next to a raw of the same name are copied as sidecars, or left on the card when\n'
					.. 'the raw gets a develop preset. Files are added in place ("Add without moving") with\n'
					.. 'the presets above; videos get the metadata preset only. A video\'s capture time is written\n'
					.. 'into the copy in the stills\' time zone: cameras store it in UTC, which Lightroom shows as is and cannot edit.',
				font = '<system/small>',
				height_in_lines = 5,
			},
		},
	}

	local result = LrDialogs.presentModalDialog {
		title = 'Catalog Publisher: Import from Card',
		contents = contents,
		actionVerb = 'Import',
	}
	if result ~= 'ok' then return nil end

	s.source = tostring(props.source or '')
	s.destRoot = tostring(props.destRoot or '')
	s.folderFormat = tostring(props.folderFormat or '%Y/%Y-%m-%d')
	s.developPreset = props.developPreset or NONE
	s.flashPreset = props.flashPreset or SAME
	-- this session's UUIDs, for addPhoto (not saved, see developPresetItems)
	s.developUuid = devUuids[s.developPreset]
	s.flashUuid = devUuids[s.flashPreset]
	s.metadataUuid = metaUuids[s.metadataPreset]
	s.metadataPreset = props.metadataPreset or NONE
	s.stack = props.stack and true or false
	s.collapse = props.collapse and true or false
	s.jpegSeparate = props.jpegSeparate and true or false
	s.skipExisting = props.skipExisting and true or false
	saveSettings(s)
	return s
end

local function fileSize(path)
	local ok, attrs = LrTasks.pcall(function() return LrFileUtils.fileAttributes(path) end)
	return ok and attrs and tonumber(attrs.fileSize) or nil
end

local function fileModTime(path)
	local ok, attrs = LrTasks.pcall(function() return LrFileUtils.fileAttributes(path) end)
	return ok and attrs and tonumber(attrs.fileModificationDate) or nil
end

-- Copy src to dest; returns true when dest ends up present with src's size.
local function copyFile(src, dest, skipExisting)
	local srcSize = fileSize(src)
	if skipExisting and LrFileUtils.exists(dest) and fileSize(dest) == srcSize then
		return true, 'skipped'
	end
	CPUtil.makeDirectories(LrPathUtils.parent(dest))
	CPUtil.removeFileOrLink(dest)
	if CPUtil.copyFile(src, dest) and (srcSize == nil or fileSize(dest) == srcSize) then
		return true, 'copied'
	end
	LrTasks.pcall(function() LrFileUtils.delete(dest) end)
	return false, 'copy failed'
end

-- What the last import added is remembered twice: in the regular
-- collection "Catalog Publisher › Previous Import" (photos added through
-- the SDK never show up in Lightroom's own Previous Import) and in a JSON
-- record next to the catalog, which Undo Last Import reads:
--   <catalog folder>/<catalog name> Catalog Publisher/last-import.json
function CardImport.recordPath(catalog)
	local cat = catalog:getPath()
	local dir = LrPathUtils.child(LrPathUtils.parent(cat),
		LrPathUtils.removeExtension(LrPathUtils.leafName(cat)) .. ' ' .. CPUtil.COLLECTION_SET)
	return LrPathUtils.child(dir, 'last-import.json')
end

function CardImport.readRecord(catalog)
	local path = CardImport.recordPath(catalog)
	if LrFileUtils.exists(path) ~= 'file' then return nil end
	local ok, rec = LrTasks.pcall(function() return CPJson.decode(LrFileUtils.readFile(path)) end)
	if ok and type(rec) == 'table' and type(rec.added) == 'table' then return rec end
	CPUtil.log('import record unreadable:', path, ok and '' or tostring(rec))
	return nil
end

function CardImport.writeRecord(catalog, rec)
	local path = CardImport.recordPath(catalog)
	local ok, err = LrTasks.pcall(function()
		CPUtil.makeDirectories(LrPathUtils.parent(path))
		local f = assert(io.open(path, 'w'))
		f:write(CPJson.encode(rec))
		f:close()
	end)
	if ok then
		CPUtil.log('import: record written to', path)
	else
		CPUtil.log('import: record not written to', path, '-', tostring(err))
	end
	return ok
end

-- Replace the contents of the Previous Import collection. Must run inside
-- a catalog write gate.
local function setPreviousImport(catalog, photos)
	local coll = CPUtil.ensurePluginCollection(catalog, CPUtil.PREVIOUS_IMPORT)
	coll:removeAllPhotos()
	if #photos > 0 then coll:addPhotos(photos) end
	return coll
end

function CardImport.run(context, s)
	local catalog = LrApplication.activeCatalog()
	local bs = BurstGroup.settings()

	if s.source == '' or LrFileUtils.exists(s.source) ~= 'directory' then
		LrDialogs.message('Catalog Publisher: source not found', 'No folder at ' .. tostring(s.source), 'critical')
		return
	end
	if s.destRoot == '' or not CPUtil.destinationAvailable(s.destRoot) then
		LrDialogs.message('Catalog Publisher: destination not available',
			'No folder at ' .. tostring(s.destRoot) .. ' (NAS not mounted?)', 'critical')
		return
	end
	local useFlash = s.flashPreset ~= SAME and s.flashPreset ~= s.developPreset
	if (s.stack or useFlash) and not LrFileUtils.exists(bs.exiftoolPath) then
		LrDialogs.message('Catalog Publisher: ExifTool not found',
			'Burst stacking and the flash preset need ExifTool; no file at ' .. bs.exiftoolPath
				.. '. Set the path in Stack Bursts…, or turn off stacking and set the flash preset to "Same as without flash".', 'critical')
		return
	end

	local scope = LrProgressScope { title = 'Catalog Publisher: importing from ' .. LrPathUtils.leafName(s.source), functionContext = context }
	scope:setCancelable(true)
	scope:setCaption('Scanning source…')

	-- 1. enumerate
	local files = {} -- { src, kind, base (lowercase dir/basename), dest, t }
	local byBase = {}
	local roots = scanRoots(s.source)
	CPUtil.log('import: scanning ' .. table.concat(roots, ', '))
	for _, root in ipairs(roots) do
		for path in LrFileUtils.recursiveFiles(root) do
			local kind = kindOf(path)
			local leaf = LrPathUtils.leafName(path)
			if kind and leaf:sub(1, 1) ~= '.' then
				local base = string.lower(LrPathUtils.child(LrPathUtils.parent(path), LrPathUtils.removeExtension(leaf)))
				local rec = { src = path, kind = kind, base = base }
				files[#files + 1] = rec
				byBase[base] = byBase[base] or {}
				table.insert(byBase[base], rec)
			end
		end
	end
	if #files == 0 then
		scope:done()
		LrDialogs.showBezel('Catalog Publisher: nothing to import in ' .. s.source)
		return
	end
	table.sort(files, function(a, b) return a.src < b.src end)

	-- 2. one ExifTool pass over every media file: capture time (+ burst
	-- fields for raws; videos only have a CreateDate). Sidecar .xmp files
	-- are handled by name.
	local mediaPaths = {}
	for _, r in ipairs(files) do
		if r.kind ~= 'xmp' then mediaPaths[#mediaPaths + 1] = r.src end
	end
	local info = {}
	if #mediaPaths > 0 then
		info = BurstGroup._readBurstInfo(bs.exiftoolPath, mediaPaths, scope)
	end
	if scope:isCanceled() then scope:done() return end

	-- The zone the card was shot in, from the stills; the Mac's zone when
	-- no still says (and after travelling that is the wrong one, but it is
	-- all there is). Clips carry their time in UTC and are filed by it.
	local cardOff, cardOffStr = BurstGroup.cardOffset(info)
	local zoneSource = 'the stills'
	if not cardOff then
		local okZ, z = LrTasks.pcall(function() return (LrDate.timeZone()) end)
		cardOff = okZ and tonumber(z) or 0
		cardOffStr = BurstGroup.offsetString(cardOff)
		zoneSource = 'this Mac'
	end
	for _, d in pairs(info) do
		if d.cdate then d.wall = BurstGroup.utcToWall(d.cdate, cardOff) end
	end

	-- 3. destination folder per file
	local function rawSiblingOf(rec)
		for _, o in ipairs(byBase[rec.base] or {}) do
			if o.kind == 'raw' then return o end
		end
		return nil
	end
	for _, r in ipairs(files) do
		local d = info[r.src]
		local t = d and BurstGroup._parseExifDate(d.dto) or nil
		if t and d and d.subsec then t = t + d.subsec end
		if not t and d then t = BurstGroup._parseExifDate(d.wall) end
		r.t = t
		r.rm = d and d.rm or nil
		r.seq = d and d.seq or nil
		r.flash = d and d.flash ~= nil and d.flash % 2 == 1 -- bit 0: flash fired
	end
	-- A camera JPEG next to a raw only matters as the unedited rendition
	-- (see "Use camera JPEG for unedited photos"); once the raw gets a
	-- develop preset there is none, so the JPEG stays on the card unless
	-- it is wanted as a separate photo.
	local devUuid = s.developUuid
	local flashUuid = devUuid
	if useFlash then flashUuid = s.flashUuid end
	local leftBehind = 0
	for _, r in ipairs(files) do
		local anchor = r.kind ~= 'raw' and rawSiblingOf(r) or nil
		local t = (anchor and anchor.t) or r.t or fileModTime(r.src) or LrDate.currentTime()
		r.t = r.t or t
		local sub = LrDate.timeToUserFormat(t, s.folderFormat)
		r.dest = CPUtil.toAbsolute(s.destRoot, (sub:gsub('\\', '/')))
		r.dest = LrPathUtils.child(r.dest, LrPathUtils.leafName(r.src))
		if r.kind == 'jpeg' and anchor and not s.jpegSeparate then
			local preset = anchor.flash and flashUuid or devUuid
			if preset then
				r.leave = true
				leftBehind = leftBehind + 1
			end
		end
	end

	-- 4. copy
	local copied, skipped, failed = 0, 0, {}
	local copiedFiles = {} -- written by this import (not the skipped ones)
	local totalBytes, doneBytes = 0, 0
	for _, r in ipairs(files) do
		if not r.leave then totalBytes = totalBytes + (fileSize(r.src) or 0) end
	end
	for i, r in ipairs(files) do
		if scope:isCanceled() then scope:done() return end
		if not r.leave then
			scope:setCaption(string.format('Copying %d of %d: %s', i, #files, LrPathUtils.leafName(r.src)))
			local ok, how = copyFile(r.src, r.dest, s.skipExisting)
			if ok then
				r.ok = true
				if how == 'copied' then
					copied = copied + 1
					r.copied = true
					copiedFiles[#copiedFiles + 1] = r.dest
				else
					skipped = skipped + 1
				end
			else
				failed[#failed + 1] = LrPathUtils.leafName(r.src) .. ': ' .. how
			end
			doneBytes = doneBytes + (fileSize(r.src) or 0)
			scope:setPortionComplete(doneBytes, math.max(totalBytes, 1))
		end
	end
	CPUtil.log(string.format('import: %d copied, %d skipped (already present), %d failed', copied, skipped, #failed))
	-- 4b. videos: write the capture time into the copy as wall-clock time
	-- in the card's zone (plus the zone itself, for Immich), since
	-- Lightroom takes the stored (UTC) value as it is and cannot edit it
	-- later; the card keeps the untouched original
	local vdates = {}
	for _, r in ipairs(files) do
		local d = info[r.src]
		if r.copied and r.kind == 'video' and d and d.wall then
			vdates[#vdates + 1] = { path = r.dest, time = d.wall, offset = cardOffStr }
		end
	end
	if #vdates > 0 and LrFileUtils.exists(bs.exiftoolPath) then
		local okV, n = LrTasks.pcall(BurstGroup._localizeVideoDates, bs.exiftoolPath, vdates, scope)
		if okV then
			CPUtil.log(string.format('import: capture time in zone %s (from %s) written into %d of %d video(s)',
				cardOffStr, zoneSource, n, #vdates))
		else
			CPUtil.log('import: writing video capture times failed: ' .. tostring(n))
		end
	end
	if leftBehind > 0 then
		CPUtil.log(string.format('import: %d camera JPEG(s) left on the card (their raws get a develop preset)', leftBehind))
	end

	-- 5. what to add: raws, HEIF, video, unpaired JPEGs (paired ones are
	-- sidecars unless requested as separate photos)
	local toAdd = {}
	for _, r in ipairs(files) do
		if r.ok and r.kind ~= 'xmp' then
			local paired = r.kind == 'jpeg' and rawSiblingOf(r) ~= nil
			if not paired or s.jpegSeparate then toAdd[#toAdd + 1] = r end
		end
	end

	-- 6. bursts among the raws
	local units = {} -- each unit: array of recs; multi-rec units are stacks
	local inBurst = {}
	local burstCount = 0
	if s.stack then
		local raws = {}
		for _, r in ipairs(toAdd) do
			if r.kind == 'raw' then raws[#raws + 1] = { rec = r, path = r.dest, t = r.t or 0, rm = r.rm, seq = r.seq } end
		end
		table.sort(raws, function(a, b)
			if a.t ~= b.t then return a.t < b.t end
			return a.path < b.path
		end)
		for _, g in ipairs(BurstGroup.group(raws, bs.gap)) do
			if #g >= 2 then
				local unit = {}
				for j, x in ipairs(g) do unit[j] = x.rec inBurst[x.rec] = true end
				units[#units + 1] = unit
				burstCount = burstCount + 1
			end
		end
	end
	for _, r in ipairs(toAdd) do
		if not inBurst[r] then units[#units + 1] = { r } end
	end
	table.sort(units, function(a, b)
		local ta, tb = a[1].t or 0, b[1].t or 0
		if ta ~= tb then return ta < tb end
		return a[1].dest < b[1].dest
	end)

	-- 7. add to catalog in batches (keeps the UI responsive)
	local flashCount = 0
	local metaUuid = s.metadataUuid
	local added, already, addFailed, stacksMade = 0, 0, {}, 0
	local addedPhotos, addedPaths = {}, {}
	local destFolders = {}
	local BATCH = 20
	-- progress counts photos, not units: a burst stack is one unit
	local totalPhotos, donePhotos = 0, 0
	for _, unit in ipairs(units) do totalPhotos = totalPhotos + #unit end

	-- Which destination files are already in the catalog: one folder read
	-- per destination folder instead of a findPhotoByPath per photo (a
	-- folder not in the catalog has nothing to find). Folders whose read
	-- fails fall back to the per-photo lookup.
	local tLookup = CPUtil.now()
	local existingByPath, lookupFolder = {}, {}
	for _, unit in ipairs(units) do
		for _, r in ipairs(unit) do lookupFolder[LrPathUtils.parent(r.dest)] = false end
	end
	local known = 0
	for dir in pairs(lookupFolder) do
		local okF, folder = LrTasks.pcall(function() return catalog:getFolderByPath(dir) end)
		local photos = okF and folder and folder:getPhotos(false) or nil
		local meta = photos and #photos > 0 and CPUtil.batchRawMetadata(catalog, photos, { 'path' }) or nil
		if photos and #photos > 0 and not meta then
			lookupFolder[dir] = true -- fall back to findPhotoByPath for this folder
		elseif meta then
			for photo, m in pairs(meta) do
				if m.path then existingByPath[m.path] = photo known = known + 1 end
			end
		end
	end
	tLookup = CPUtil.now() - tLookup
	local function existingPhoto(path)
		if lookupFolder[LrPathUtils.parent(path)] then return catalog:findPhotoByPath(path) end
		return existingByPath[path]
	end

	local tAddTotal, tGateTotal = 0, 0
	local idx = 1
	while idx <= #units do
		if scope:isCanceled() then break end
		local last = math.min(idx + BATCH - 1, #units)
		local batchPhotos = 0
		for u = idx, last do batchPhotos = batchPhotos + #units[u] end
		scope:setCaption(string.format('Adding to catalog %d of %d photo(s)…', donePhotos + batchPhotos, totalPhotos))
		local tBatch, tGate, tAdd, batchAdded = CPUtil.now(), nil, 0, 0
		catalog:withWriteAccessDo('Import from card', function()
			tGate = CPUtil.now() - tBatch
			for u = idx, last do
				local unit = units[u]
				local anchor = nil
				for j, r in ipairs(unit) do
					local existing = existingPhoto(r.dest)
					local photo = existing
					if existing then
						already = already + 1
					else
						local preset = devUuid
						if r.flash then preset = flashUuid end
						if r.kind == 'video' then preset = nil end
						local t0 = CPUtil.now()
						local ok, res = LrTasks.pcall(function()
							if j > 1 and anchor then
								return catalog:addPhoto(r.dest, anchor, 'below', metaUuid, preset)
							end
							return catalog:addPhoto(r.dest, nil, nil, metaUuid, preset)
						end)
						tAdd = tAdd + (CPUtil.now() - t0)
						if ok then
							photo = res
							added = added + 1
							batchAdded = batchAdded + 1
							if res then
								existingByPath[r.dest] = res
								addedPhotos[#addedPhotos + 1] = res
								addedPaths[#addedPaths + 1] = r.dest
							end
							if r.flash then flashCount = flashCount + 1 end
						else
							addFailed[#addFailed + 1] = LrPathUtils.leafName(r.dest) .. ': ' .. tostring(res)
						end
					end
					if photo then
						destFolders[LrPathUtils.parent(r.dest)] = true
						-- chain so frames keep capture order inside the stack
						anchor = photo
					end
				end
				if #unit >= 2 and anchor then stacksMade = stacksMade + 1 end
			end
		end, { timeout = 120 })
		tBatch = CPUtil.now() - tBatch
		tAddTotal, tGateTotal = tAddTotal + tAdd, tGateTotal + (tGate or 0)
		donePhotos = donePhotos + batchPhotos
		CPUtil.log(string.format('import: batch of %d unit(s): %d photo(s) added in %.1fs (addPhoto %.1fs, gate wait %.1fs, commit %.1fs), %d of %d done',
			last - idx + 1, batchAdded, tBatch, tAdd, tGate or 0, math.max(tBatch - tAdd - (tGate or 0), 0), donePhotos, totalPhotos))
		scope:setPortionComplete(donePhotos, totalPhotos)
		idx = last + 1
	end
	CPUtil.log(string.format('import: %d photo(s) added in %.1fs (%.2fs per photo in addPhoto, %.1fs waiting for the catalog, lookup of %d known file(s) %.1fs)',
		added, tAddTotal + tGateTotal, added > 0 and tAddTotal / added or 0, tGateTotal, known, tLookup))

	-- 8. remember what was added: the Previous Import collection and the
	-- record for Undo Last Import (both left alone when nothing was added)
	if #addedPhotos > 0 then
		scope:setCaption('Updating ' .. CPUtil.COLLECTION_SET .. ' › ' .. CPUtil.PREVIOUS_IMPORT .. '…')
		local okC, errC = LrTasks.pcall(function()
			catalog:withWriteAccessDo('Import from card: Previous Import', function()
				setPreviousImport(catalog, addedPhotos)
			end, { timeout = 120 })
		end)
		if not okC then CPUtil.log('import: Previous Import collection not updated:', tostring(errC)) end
		CardImport.writeRecord(catalog, {
			version = 1,
			time = LrDate.timeToUserFormat(LrDate.currentTime(), '%Y-%m-%d %H:%M:%S'),
			source = s.source,
			destRoot = s.destRoot,
			added = CPJson.array(addedPaths),
			files = CPJson.array(copiedFiles),
			copied = copied,
			skipped = skipped,
			already = already,
			stacks = stacksMade,
			failed = #failed + #addFailed,
			canceled = scope:isCanceled() or nil,
		})
	end
	scope:done()

	-- 9. show the imported folder(s)
	local folders = {}
	for dir in pairs(destFolders) do
		local fo = catalog:getFolderByPath(dir)
		if fo then folders[#folders + 1] = fo end
	end
	if #folders > 0 then
		LrTasks.pcall(function() catalog:setActiveSources(folders) end)
		if s.stack and s.collapse and stacksMade > 0 and MAC_ENV then
			LrTasks.sleep(0.5)
			LrSelection.selectNone()
			BurstGroup._clickStackingMenu('Collapse All Stacks')
		end
	end

	local summary = string.format(
		'Catalog Publisher: %d file(s) copied, %d already present; %d photo(s) added (%d already in catalog); %d burst stack(s)',
		copied, skipped, added, already, stacksMade)
	CPUtil.log(summary)
	if useFlash then CPUtil.log(string.format('import: %d photo(s) with flash got the flash preset', flashCount)) end
	local problems = {}
	for _, x in ipairs(failed) do problems[#problems + 1] = x end
	for _, x in ipairs(addFailed) do problems[#problems + 1] = x end
	if #problems > 0 then
		local shown = {}
		for i = 1, math.min(#problems, 15) do shown[i] = problems[i] end
		if #problems > 15 then shown[#shown + 1] = string.format('… and %d more (see log)', #problems - 15) end
		for _, x in ipairs(problems) do CPUtil.log('import problem:', x) end
		LrDialogs.message('Catalog Publisher: import finished with problems',
			summary .. '\n\n' .. table.concat(shown, '\n'), 'warning')
	else
		LrDialogs.showBezel(summary)
	end
end

-- Remove the selected photos from the catalog. Lightroom 14.3+ gives
-- plug-ins the command itself; older versions get Photo > Remove Photos
-- from Catalog through System Events (macOS), matched loosely by title
-- (English: "Remove Photos from Catalog") with Option-Delete, its
-- shortcut, as the fallback for other UI languages. Either way Lightroom
-- may still ask for confirmation.
local function removeSelectedFromCatalog()
	if type(LrSelection.removeFromCatalog) == 'function' then
		local ok, err = LrTasks.pcall(LrSelection.removeFromCatalog)
		if ok then return true end
		CPUtil.log('undo import: LrSelection.removeFromCatalog failed:', tostring(err))
	end
	if not MAC_ENV then return false end
	local proc = CPUtil.LR_PROCESS
	local rc, out = CPUtil.osascript {
		'tell application "' .. proc .. '" to activate',
		'tell application "System Events" to tell process "' .. proc .. '"',
		'set found to (menu items of menu 1 of menu bar item "Photo" of menu bar 1 whose name contains "from Catalog")',
		'if (count of found) is 0 then error "no Remove from Catalog item"',
		'click item 1 of found',
		'end tell',
	}
	if rc == 0 then return true end
	CPUtil.log('undo import: menu click failed:', out)
	local rc2, out2 = CPUtil.osascript {
		'tell application "' .. proc .. '" to activate',
		'tell application "System Events" to key code 51 using option down',
	}
	if rc2 == 0 then return true end
	CPUtil.log('undo import: Option-Delete failed:', out2)
	return false
end

local function targetCount(catalog)
	local ok, t = LrTasks.pcall(function() return catalog:getTargetPhotos() end)
	return ok and type(t) == 'table' and #t or 0
end

-- Select everything in the grid: wait for it to show all `expected`
-- photos (with nothing selected the target photos are the whole
-- filmstrip), select all, then wait for the selection to catch up. Both
-- steps are asynchronous and the second takes a while for hundreds of
-- photos. Returns how many ended up selected.
local function selectAllInGrid(catalog, expected)
	LrSelection.selectNone()
	for _ = 1, 100 do -- up to 10 s for the grid to load
		if targetCount(catalog) >= expected then break end
		LrTasks.sleep(0.1)
	end
	LrSelection.selectAll()
	local n, stableFor = -1, 0
	for _ = 1, 240 do -- up to 2 min, or until the count stops changing
		LrTasks.sleep(0.5)
		local now = targetCount(catalog)
		if now >= expected then return now end
		if now == n then stableFor = stableFor + 1 else n, stableFor = now, 0 end
		if stableFor >= 10 then break end -- unchanged for 5 s
	end
	return targetCount(catalog)
end

-- How many of the paths are still photos in the catalog; with `limit`,
-- stops counting there (cheap "any left?" check).
local function stillInCatalog(catalog, paths, limit)
	local n = 0
	for _, p in ipairs(paths) do
		local ok, photo = LrTasks.pcall(function() return catalog:findPhotoByPath(p) end)
		if ok and photo then
			n = n + 1
			if limit and n >= limit then return n end
		end
		CPUtil.breathe(50)
	end
	return n
end

-- Files the import wrote for the given photos, as far as they are still
-- on disk: from the record's file list when it has one (same folder and
-- base name, which also covers the JPEG/XMP sidecars copied next to a
-- raw), else the photo files plus those sidecar names. Files of photos
-- that were already in the catalog never match.
local function importedFilesFor(rec, photoPaths)
	local wanted = {}
	for _, p in ipairs(photoPaths) do wanted[string.lower(LrPathUtils.removeExtension(p))] = true end
	local candidates = {}
	if type(rec.files) == 'table' and #rec.files > 0 then
		for _, f in ipairs(rec.files) do
			if wanted[string.lower(LrPathUtils.removeExtension(f))] then candidates[#candidates + 1] = f end
		end
	else
		for _, p in ipairs(photoPaths) do
			candidates[#candidates + 1] = p
			local base = LrPathUtils.removeExtension(p)
			for _, ext in ipairs({ 'jpg', 'JPG', 'jpeg', 'JPEG', 'xmp', 'XMP' }) do
				candidates[#candidates + 1] = base .. '.' .. ext
			end
		end
	end
	-- one entry per file: case-insensitive volumes report a.jpg for a.JPG
	local files, seen = {}, {}
	for _, f in ipairs(candidates) do
		local key = string.lower(f)
		if not seen[key] and LrFileUtils.exists(f) == 'file' then
			seen[key] = true
			files[#files + 1] = f
		end
		CPUtil.breathe(50)
	end
	return files
end

-- Undo Last Import: show the Previous Import collection with everything
-- the last import added selected (select-all there, so collapsed stacks
-- hide nothing), remove the photos from the catalog, then offer to move
-- the files the import copied for them to the Trash.
function CardImport.undo(context)
	local catalog = LrApplication.activeCatalog()
	local rec = CardImport.readRecord(catalog)
	if not rec then
		LrDialogs.message('Catalog Publisher: nothing to undo',
			'No record of an Import from Card for this catalog (looked for ' .. CardImport.recordPath(catalog) .. ').', 'info')
		return
	end
	local when = tostring(rec.time or '?')
	local photos, paths, gone = {}, {}, 0
	for _, path in ipairs(rec.added) do
		local okF, photo = LrTasks.pcall(function() return catalog:findPhotoByPath(path) end)
		if okF and photo then
			photos[#photos + 1] = photo
			paths[#paths + 1] = path
		else
			gone = gone + 1
		end
		CPUtil.breathe(50)
	end
	if #photos == 0 then
		LrDialogs.message('Catalog Publisher: nothing to undo',
			string.format('None of the %d photo(s) added by the import on %s is in the catalog any more.', #rec.added, when), 'info')
		return
	end

	local coll
	catalog:withWriteAccessDo('Undo last import: select photos', function()
		coll = setPreviousImport(catalog, photos)
	end, { timeout = 120 })
	LrTasks.pcall(function()
		LrApplicationView.switchToModule('library')
		LrApplicationView.gridView()
	end)
	if not CPUtil.setActiveSourcesAndWait(catalog, { coll }, function(srcs) return CPUtil.isActiveCollection(srcs, coll) end) then
		CPUtil.log('undo import: grid did not switch to the Previous Import collection')
	end
	LrDialogs.showBezel(string.format('Catalog Publisher: selecting %d photo(s)…', #photos))
	local selected = selectAllInGrid(catalog, #photos)

	local where = CPUtil.COLLECTION_SET .. ' › ' .. CPUtil.PREVIOUS_IMPORT
	local what = string.format(
		'The import on %s from %s added %d photo(s) to the catalog (%d file(s) copied to %s, %d burst stack(s)).',
		when, tostring(rec.source or '?'), #rec.added, tonumber(rec.copied) or 0, tostring(rec.destRoot or '?'),
		tonumber(rec.stacks) or 0)
	if gone > 0 then
		what = what .. string.format(' %d of them %s no longer in the catalog.', gone, gone == 1 and 'is' or 'are')
	end
	if selected ~= #photos then
		LrDialogs.message('Catalog Publisher: cannot select the whole import',
			what .. string.format('\n\nOnly %d of the remaining %d photo(s) ended up selected in %s. A Library filter hides photos; '
				.. 'otherwise select all in that collection yourself (Cmd-A) and use Photo > Remove Photos from Catalog.',
				selected, #photos, where), 'warning')
		return
	end
	local r = LrDialogs.confirm('Catalog Publisher: remove the last import from the catalog?',
		what .. string.format('\n\nThe remaining %d photo(s) are now selected in the collection %s. Lightroom may ask for '
			.. 'confirmation. Once they are gone, the plug-in offers to move the files the import copied for them to the Trash.',
			#photos, where),
		'Remove from Catalog', 'Leave Selected')
	if r ~= 'ok' then return end
	if not removeSelectedFromCatalog() then
		LrDialogs.message('Catalog Publisher: could not invoke Remove from Catalog',
			'The photos stay selected: choose Photo > Remove Photos from Catalog (Option-Delete) yourself. If this keeps '
				.. 'failing, allow Lightroom under System Settings > Privacy & Security > Accessibility and Automation.', 'warning')
		return
	end

	-- the removal may run asynchronously or wait for Lightroom's own
	-- confirmation: poll until the photos are gone, asking before giving up
	local remaining, rounds = 0, 0
	while true do
		for _ = 1, 30 do -- 15 s
			remaining = stillInCatalog(catalog, paths, 1)
			if remaining == 0 then break end
			LrTasks.sleep(0.5)
		end
		if remaining == 0 then break end
		rounds = rounds + 1
		remaining = stillInCatalog(catalog, paths)
		local okD, again = LrTasks.pcall(LrDialogs.confirm, 'Catalog Publisher: waiting for Lightroom',
			string.format('%d of the %d photo(s) are still in the catalog. If Lightroom is still removing them or asking '
				.. 'you, choose Wait; if the removal was cancelled, choose Stop.', remaining, #photos),
			'Wait', 'Stop')
		if (okD and again ~= 'ok') or rounds >= 8 then
			LrDialogs.showBezel(string.format('Catalog Publisher: %d photo(s) still in the catalog; files left alone', remaining))
			return
		end
	end
	CPUtil.log(string.format('undo import: %d photo(s) removed from the catalog', #photos))
	rec.undone = LrDate.timeToUserFormat(LrDate.currentTime(), '%Y-%m-%d %H:%M:%S')
	CardImport.writeRecord(catalog, rec)

	local files = importedFilesFor(rec, paths)
	if #files == 0 then
		LrDialogs.showBezel(string.format('Catalog Publisher: %d photo(s) removed; their files are already gone', #photos))
		return
	end
	local r2 = LrDialogs.confirm(string.format('Catalog Publisher: %d photo(s) removed from the catalog', #photos),
		string.format('%d file(s) the import copied for them are still under %s (raws and their sidecars). Move them to the '
			.. 'Trash? Keep them if you mean to add the photos again without copying from the card.', #files, tostring(rec.destRoot or '?')),
		'Move to Trash', 'Keep Files')
	if r2 ~= 'ok' then return end
	local trashed, failed = 0, {}
	for _, f in ipairs(files) do
		local ok, why = LrFileUtils.moveToTrash(f)
		if ok then trashed = trashed + 1 else failed[#failed + 1] = LrPathUtils.leafName(f) .. ': ' .. tostring(why) end
		CPUtil.breathe(20)
	end
	CPUtil.log(string.format('undo import: %d file(s) moved to the Trash, %d failed', trashed, #failed))
	rec.trashed = trashed
	CardImport.writeRecord(catalog, rec)
	if #failed > 0 then
		local shown = {}
		for i = 1, math.min(#failed, 10) do shown[i] = failed[i] end
		LrDialogs.message('Catalog Publisher: some files could not be moved to the Trash',
			string.format('%d moved, %d failed:\n%s', trashed, #failed, table.concat(shown, '\n')), 'warning')
	else
		LrDialogs.showBezel(string.format('Catalog Publisher: %d photo(s) removed, %d file(s) moved to the Trash', #photos, trashed))
	end
end

return CardImport
