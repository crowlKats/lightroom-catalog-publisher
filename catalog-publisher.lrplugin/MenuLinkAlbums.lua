-- Show and edit which Immich album each collection is linked to. Normally
-- the links are made by the sync (by name, then kept by id); this is the
-- way back when they are lost or wrong: a catalog restored from a backup
-- made before the links existed, a collection re-created from scratch, an
-- album that should take over another's shares. Linking an album renames
-- it to the collection's name on the next sync; "not linked" lets the sync
-- adopt an album with the collection's name or create one.

local LrTasks = import 'LrTasks'
local LrDialogs = import 'LrDialogs'
local LrFunctionContext = import 'LrFunctionContext'
local LrBinding = import 'LrBinding'
local LrView = import 'LrView'

require 'CPUtil'
require 'CatalogSync'
require 'Immich'
require 'AutoPublish'

local NONE = ''

local function linkDialog(service, settings, cfg)
	local entries = CatalogSync.albumEntries(settings)
	table.sort(entries, function(a, b) return Immich.albumName(a) < Immich.albumName(b) end)
	if #entries == 0 then
		return 'No collection with publishable photos.'
	end

	local albums = Immich.listAlbums(cfg)
	table.sort(albums, function(a, b)
		if a.albumName ~= b.albumName then return a.albumName < b.albumName end
		return a.id < b.id
	end)
	local byId = {}
	local items = { { title = '(not linked: adopt by name or create)', value = NONE } }
	for _, a in ipairs(albums) do
		byId[a.id] = a
		local n = tonumber(a.assetCount)
		items[#items + 1] = {
			title = a.albumName .. (n and string.format('  (%d)', n) or ''),
			value = a.id,
		}
	end

	local map = Immich.albumMap(service)
	local result, newMap = nil, nil
	LrFunctionContext.callWithContext('cpLinkAlbums', function(context)
		local f = LrView.osFactory()
		local props = LrBinding.makePropertyTable(context)
		local rows = {}
		for i, entry in ipairs(entries) do
			local key = 'c' .. i
			local linked = map[tostring(entry.id)]
			props[key] = (linked and byId[linked]) and linked or NONE
			rows[#rows + 1] = f:row {
				spacing = f:label_spacing(),
				f:static_text {
					title = Immich.albumName(entry),
					width = 280,
					truncation = 'middle',
					tooltip = Immich.albumName(entry),
				},
				f:popup_menu {
					value = LrView.bind(key),
					items = items,
					width = 340,
				},
			}
		end

		result = LrDialogs.presentModalDialog {
			title = 'Catalog Publisher: Link Immich Albums (' .. service:getName() .. ')',
			contents = f:column {
				spacing = f:control_spacing(),
				bind_to_object = props,
				f:static_text {
					title = 'Each collection and the Immich album it is linked to. A linked album is renamed to the\n'
						.. 'collection\'s name on the next sync and keeps its shares and settings. "Not linked" lets\n'
						.. 'the sync adopt an album with the collection\'s name, or create one.',
					height_in_lines = 3,
				},
				f:scrolled_view {
					width = 660,
					height = 420,
					horizontal_scroller = false,
					f:column {
						spacing = f:label_spacing(),
						unpack(rows),
					},
				},
				f:static_text {
					title = string.format('%d collection(s), %d album(s) in Immich. Links are stored in the catalog.',
						#entries, #albums),
					font = '<system/small>',
				},
			},
			actionVerb = 'Save and Sync',
		}
		if result ~= 'ok' then return end

		newMap = {}
		for k, v in pairs(map) do newMap[k] = v end
		local owner = {}
		for i, entry in ipairs(entries) do
			local v = props['c' .. i]
			local collId = tostring(entry.id)
			if type(v) == 'string' and v ~= NONE then
				if owner[v] then
					result = 'conflict'
					LrDialogs.message('Catalog Publisher: links not saved',
						string.format('"%s" and "%s" are both linked to the album "%s". One album per collection.',
							owner[v], Immich.albumName(entry), byId[v] and byId[v].albumName or v),
						'warning')
					return
				end
				owner[v] = Immich.albumName(entry)
				newMap[collId] = v
			else
				newMap[collId] = nil
			end
		end
	end)

	if result ~= 'ok' then return nil end
	local saved, why = Immich.saveAlbumMap(service, newMap)
	if not saved then
		return 'Could not store the links in the catalog: ' .. tostring(why)
	end
	local ok, summary = LrTasks.pcall(function() return Immich.sync(service, settings, true) end)
	if not ok then return 'Links saved. Immich sync error: ' .. tostring(summary) end
	return 'Links saved. ' .. tostring(summary)
end

LrTasks.startAsyncTask(function()
	local lines = {}
	local ok, err = LrTasks.pcall(function()
		local any = false
		for _, service in ipairs(AutoPublish.services()) do
			local settings = CPUtil.serviceSettings(service)
			local cfg, why = Immich.config(settings)
			if cfg then
				any = true
				local okD, line = LrTasks.pcall(function() return linkDialog(service, settings, cfg) end)
				if not okD then
					lines[#lines + 1] = service:getName() .. ': ' .. tostring(line)
				elseif line then
					lines[#lines + 1] = service:getName() .. ': ' .. line
				end
			elseif why == 'incomplete' then
				lines[#lines + 1] = service:getName() .. ': Immich URL or API key missing.'
			end
		end
		if not any and #lines == 0 then
			lines[1] = 'No Catalog Publisher service has Immich album sync turned on.'
		end
	end)
	if not ok then
		CPUtil.log('link albums failed:', err)
		lines[#lines + 1] = tostring(err)
	end
	if #lines > 0 then
		LrDialogs.message('Catalog Publisher: Link Immich Albums', table.concat(lines, '\n'), 'info')
	end
end)
