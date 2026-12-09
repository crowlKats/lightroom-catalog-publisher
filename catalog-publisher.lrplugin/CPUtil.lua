local LrPathUtils = import 'LrPathUtils'
local LrFileUtils = import 'LrFileUtils'
local LrLogger = import 'LrLogger'
local LrTasks = import 'LrTasks'
local LrPrefs = import 'LrPrefs'
local LrDate = import 'LrDate'

CPUtil = CPUtil or {}

local logger = LrLogger('CatalogPublisher')
logger:enable('logfile')

function CPUtil.log(...)
	local parts = {}
	for i = 1, select('#', ...) do
		parts[#parts + 1] = tostring(select(i, ...))
	end
	logger:info(table.concat(parts, ' '))
end

-- Seconds with sub-second resolution, for timing log lines.
function CPUtil.now()
	return LrDate.currentTime()
end

-- Plug-in code runs on Lightroom's main thread and only lets the UI run when
-- it yields. Call this inside long loops over photos or collections; it
-- yields every `every` calls (default 200).
local breathCount = 0
function CPUtil.breathe(every)
	breathCount = breathCount + 1
	if breathCount % (every or 200) == 0 and LrTasks.canYield() then
		LrTasks.yield()
	end
end

-- catalog:batchGetRawMetadata for any number of photos, in chunks with a
-- yield between them so a catalog-sized batch doesn't freeze the UI.
-- Returns one table keyed by photo, like the SDK call.
function CPUtil.batchRawMetadata(catalog, photos, keys)
	local CHUNK = 2000
	local merged = {}
	for i = 1, #photos, CHUNK do
		local chunk = {}
		for j = i, math.min(i + CHUNK - 1, #photos) do chunk[#chunk + 1] = photos[j] end
		local ok, meta = LrTasks.pcall(function() return catalog:batchGetRawMetadata(chunk, keys) end)
		if not ok or type(meta) ~= 'table' then return nil end
		for photo, m in pairs(meta) do merged[photo] = m end
		if i + CHUNK <= #photos and LrTasks.canYield() then LrTasks.yield() end
	end
	return merged
end

-- Path components must not contain separators; Lightroom names can.
function CPUtil.sanitize(name)
	name = tostring(name or ''):gsub('[/\\:]', '_')
	-- avoid trailing dots/spaces which are problematic on some filesystems
	name = name:gsub('%s+$', ''):gsub('%.+$', '')
	if name == '' then name = '_' end
	return name
end

-- rel is a '/'-separated relative path; joins onto root using native separators
function CPUtil.toAbsolute(root, rel)
	local path = root
	for part in tostring(rel):gmatch('[^/]+') do
		path = LrPathUtils.child(path, part)
	end
	return path
end

-- The path under rootDir for a published file id. Ids are absolute
-- destination paths; when the destination has moved (a NAS mount replaced
-- by a local staging folder, see RemotePush) an id from the old root maps
-- to the same place under the new one by its mirror part (folders/... or
-- collections/...). Anything else comes back unchanged.
function CPUtil.localPathFor(id, rootDir)
	if type(id) ~= 'string' or type(rootDir) ~= 'string' or rootDir == '' then return id end
	if id:sub(1, #rootDir + 1) == rootDir .. '/' then return id end
	local rel = id:match('/(folders/.+)$') or id:match('/(collections/.+)$')
	if not rel then return id end
	return CPUtil.toAbsolute(rootDir, rel)
end

-- Read one plug-in setting from a settings table. Depending on where the
-- table came from, plug-in keys are either plain ('cp_rootDir') or prefixed
-- with the plug-in id ('com...catalogpublisher_cp_rootDir').
function CPUtil.setting(settings, key)
	if type(settings) ~= 'table' then return nil end
	local v = settings[key]
	if v == nil then
		v = settings[_PLUGIN.id .. '_' .. key]
	end
	return v
end

-- Normalize a publish-settings table: unwrap '< contents >' nesting and add
-- unprefixed aliases for '<pluginId>_'-prefixed keys.
function CPUtil.normalizeSettings(s)
	if type(s) ~= 'table' then return {} end
	if type(s['< contents >']) == 'table' then s = s['< contents >'] end
	local out = {}
	local prefix = _PLUGIN.id .. '_'
	for k, v in pairs(s) do
		out[k] = v
	end
	for k, v in pairs(s) do
		if type(k) == 'string' and k:sub(1, #prefix) == prefix then
			local short = k:sub(#prefix + 1)
			if out[short] == nil then out[short] = v end
		end
	end
	return out
end

local function shellQuote(s)
	return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end
CPUtil.shellQuote = shellQuote

-- ExifTool: the path set in the Stack Bursts dialog (plug-in preferences),
-- else the first of the usual install locations that exists.
local EXIFTOOL_CANDIDATES = {
	'/opt/homebrew/bin/exiftool',
	'/usr/local/bin/exiftool',
	'/usr/bin/exiftool',
	'C:\\Windows\\exiftool.exe',
}

function CPUtil.exiftoolPath()
	local ok, p = LrTasks.pcall(function() return LrPrefs.prefsForPlugin().cp_exiftoolPath end)
	if ok and type(p) == 'string' and p ~= '' then return p end
	for _, c in ipairs(EXIFTOOL_CANDIDATES) do
		if LrFileUtils.exists(c) then return c end
	end
	return EXIFTOOL_CANDIDATES[1]
end

-- Edited videos: a video next to the original, named like it plus this
-- suffix (C0012_edit.mov beside C0012.MP4), publishes in the original's
-- place. nil when the service has the feature off (empty suffix).
function CPUtil.videoEditSuffix(settings)
	local v = CPUtil.setting(settings, 'cp_videoEditSuffix')
	if v == nil then v = '_edit' end
	v = tostring(v):gsub('^%s+', ''):gsub('%s+$', '')
	if v == '' or v:find('[/\\]') then return nil end
	return v
end

local VIDEO_EDIT_EXTS = { 'mov', 'MOV', 'mp4', 'MP4', 'm4v', 'M4V' }

-- Where the edit of a video may be, in order of preference: the original's
-- own extension first, then the other video extensions.
function CPUtil.videoEditCandidates(path, suffix)
	local base = LrPathUtils.removeExtension(path) .. suffix
	local ext = LrPathUtils.extension(path)
	local list, seen = {}, {}
	if ext and ext ~= '' then
		list[1] = base .. '.' .. ext
		seen[ext] = true
	end
	for _, e in ipairs(VIDEO_EDIT_EXTS) do
		if not seen[e] then list[#list + 1] = base .. '.' .. e end
	end
	return list
end

-- The ExifTool command that gives the published edit the clip's identity:
-- the original's QuickTime dates (as stored, no UTC conversion either way),
-- GPS and camera. A render carries its export time otherwise, and Immich
-- would file it on that day. -P keeps the file's modification time, which
-- the sync compares against the edit's to notice a re-export.
function CPUtil.exiftoolCopyCommand(exiftool, from, to)
	local args = {
		shellQuote(exiftool), '-q', '-m', '-P', '-overwrite_original', '-api', 'QuickTimeUTC=0',
		'-tagsFromFile', shellQuote(from),
		'-QuickTime:CreateDate', '-QuickTime:ModifyDate',
		'-TrackCreateDate', '-TrackModifyDate', '-MediaCreateDate', '-MediaModifyDate',
		'-Keys:CreationDate', '-GPSCoordinates', '-Make', '-Model',
		shellQuote(to),
	}
	return table.concat(args, ' ')
end

-- File operations on the destination and the originals. Plug-in tasks run on
-- Lightroom's main thread, so a synchronous LrFileUtils call on a slow
-- network volume freezes the whole UI until it returns, and so does
-- LrTasks.execute for as long as its command runs. On macOS, file work is
-- therefore done by shell scripts started in the background; the task then
-- waits for the result file with LrTasks.sleep, which always yields, so
-- Lightroom stays usable no matter how long the copies take. Each job costs
-- a process spawn, so anything that touches many files goes through
-- runShellScript / applyFileOps / firstExisting / missingFiles, which do a
-- whole batch in one job. Elsewhere, or outside a task, fall back to
-- LrFileUtils.
local function useShell()
	return MAC_ENV and LrTasks.canYield()
end

-- Seconds a shell job may take before it is killed (a table, so tests can
-- shorten them)
local T = {
	DEFAULT_WAIT = 120, -- a short command (a hung mount)
	BATCH_WAIT = 3600,  -- a silent batch (deletes)
	BATCH_STALL = 600,  -- a batch of copies, without finishing one file
	CHECK_WAIT = 180,   -- an existence sweep, before it is skipped
}
CPUtil.TIMEOUTS = T

local function tempFile(tag)
	return LrPathUtils.child(LrPathUtils.getStandardFilePath('temp'),
		string.format('catalogpublisher-%s-%d', tag, math.random(1000000000)))
end

local function readAll(path)
	local f = io.open(path, 'r')
	if not f then return '' end
	local data = f:read('*a') or ''
	f:close()
	return data
end

-- Lightroom's Lua has no os.remove; temp files go through LrFileUtils.
local function discard(path)
	LrTasks.pcall(function() LrFileUtils.delete(path) end)
end

local function fileSize(path)
	local ok, attrs = LrTasks.pcall(function() return LrFileUtils.fileAttributes(path) end)
	return ok and type(attrs) == 'table' and tonumber(attrs.fileSize) or 0
end
CPUtil.fileSize = fileSize

-- Stop a job that is being given up on: its shell, so no further command
-- starts, and the command it is in the middle of (listed before the shell
-- dies, since that orphans it). A cp or mv blocked in a network write dies
-- once that write returns or times out.
local function killJob(pidPath)
	local pid = tonumber(readAll(pidPath):match('%d+'))
	if not pid then return end
	LrTasks.pcall(function()
		LrTasks.execute(string.format(
			'kids=$(/usr/bin/pgrep -P %d); /bin/kill -TERM %d; [ -n "$kids" ] && /bin/kill -TERM $kids',
			pid, pid))
	end)
end

-- Run a shell script in the background and wait for it without holding the
-- main thread. opts.maxWait caps the whole run in seconds (nil: no cap);
-- opts.stall gives up after that many seconds without new output, which a
-- script that prints a line per step turns into a per-step timeout;
-- opts.onProgress is called whenever the job has printed more. A job that
-- is given up on is killed rather than left running behind the next one.
-- Returns the exit status (nil when the job could not be started or was
-- given up on), its stdout so far, its stderr, and whether it was started.
local function runScript(scriptText, opts)
	opts = opts or {}
	local base = tempFile('job')
	local scriptPath, outPath, errPath = base .. '.sh', base .. '.out', base .. '.err'
	local rcPath, pidPath = base .. '.rc', base .. '.pid'
	local f = io.open(scriptPath, 'w')
	if not f then return nil, '', 'cannot write ' .. scriptPath, false end
	f:write(scriptText)
	f:close()
	-- the job records its own pid, then becomes the script; the exit status
	-- lands in rcPath last (atomically), which is the signal that the job is
	-- done; every descriptor is redirected so the launcher returns at once
	local job = 'echo $$ > ' .. shellQuote(pidPath) .. '; exec /bin/sh ' .. shellQuote(scriptPath)
	local launch = string.format(
		'( /bin/sh -c %s > %s 2> %s < /dev/null; echo $? > %s && /bin/mv -f %s %s ) > /dev/null 2>&1 < /dev/null &',
		shellQuote(job), shellQuote(outPath), shellQuote(errPath),
		shellQuote(rcPath .. '.tmp'), shellQuote(rcPath .. '.tmp'), shellQuote(rcPath))
	local okL, launchRc = LrTasks.pcall(function() return LrTasks.execute(launch) end)
	if not okL or launchRc ~= 0 then
		discard(scriptPath)
		return nil, '', 'could not start /bin/sh', false
	end
	local maxWait, stall = opts.maxWait, opts.stall
	if not maxWait and not stall then maxWait = T.DEFAULT_WAIT end
	local started, delay = CPUtil.now(), 0.02
	local lastProgress, lastSize = started, 0
	while not LrFileUtils.exists(rcPath) do
		local now = CPUtil.now()
		if stall or opts.onProgress then
			local size = fileSize(outPath)
			if size > lastSize then
				lastSize, lastProgress = size, now
				if opts.onProgress then LrTasks.pcall(opts.onProgress) end
			end
		end
		local why
		if maxWait and now - started >= maxWait then
			why = string.format('still running after %ds', maxWait)
		elseif stall and now - lastProgress >= stall then
			why = string.format('made no progress for %ds', stall)
		end
		if why then
			CPUtil.log(string.format('shell job %s; killing it: %s', why, scriptPath))
			killJob(pidPath)
			local out, err = readAll(outPath), readAll(errPath)
			-- the script stays for a post-mortem; cleanupJobFiles sweeps it
			discard(outPath)
			discard(errPath)
			discard(pidPath)
			return nil, out, err, true
		end
		LrTasks.sleep(delay)
		if delay < 0.25 then delay = math.min(delay * 2, 0.25) end
	end
	local rc = tonumber(readAll(rcPath):match('%d+'))
	local out, err = readAll(outPath), readAll(errPath)
	discard(scriptPath)
	discard(outPath)
	discard(errPath)
	discard(rcPath)
	discard(pidPath)
	return rc, out, err, true
end

-- Run one shell command; true when it exits with status 0.
local function sh(cmd, maxWait)
	return runScript(cmd .. '\n', { maxWait = maxWait or T.DEFAULT_WAIT }) == 0
end

-- Run several commands as one script. opts as for runScript (default: give
-- up after T.BATCH_STALL seconds without output). Returns the lines the script
-- printed, its stderr, and whether it finished. A job that could not run or
-- was given up on returns nil, unless opts.partial asks for the lines it
-- printed before being stopped.
function CPUtil.runShellScript(lines, opts)
	if type(opts) == 'number' then opts = { maxWait = opts } end
	opts = opts or { stall = T.BATCH_STALL }
	local rc, out, err, started = runScript(table.concat(lines, '\n') .. '\n', opts)
	if rc == nil and not (opts.partial and started) then return nil, err, false end
	local result = {}
	for line in out:gmatch('[^\n]+') do result[#result + 1] = line end
	return result, err, rc ~= nil
end

-- Job files of a session that ended with jobs still running (Lightroom
-- quit, a job killed) stay in the temp folder; sweep the old ones.
function CPUtil.cleanupJobFiles()
	if not useShell() then return end
	local dir = LrPathUtils.getStandardFilePath('temp')
	sh('/usr/bin/find ' .. shellQuote(dir) .. " -maxdepth 1 -name 'catalogpublisher-*' -mmin +720 -delete")
end

-- True when something exists at path (following symlinks, so a dangling
-- symlink counts as missing).
function CPUtil.exists(path)
	if type(path) ~= 'string' or path == '' then return false end
	if useShell() then return sh('/bin/test -e ' .. shellQuote(path)) end
	return LrFileUtils.exists(path) and true or false
end

function CPUtil.isDirectory(path)
	if type(path) ~= 'string' or path == '' then return false end
	if useShell() then return sh('/bin/test -d ' .. shellQuote(path)) end
	local ok, kind = LrTasks.pcall(function() return LrFileUtils.exists(path) end)
	return ok and kind == 'directory'
end

function CPUtil.makeDirectories(dir)
	if useShell() then return sh('/bin/mkdir -p ' .. shellQuote(dir)) end
	return LrFileUtils.createAllDirectories(dir)
end

-- Copy src to dest, replacing dest. Returns true when dest exists afterwards.
function CPUtil.copyFile(src, dest)
	if useShell() then
		return sh('/bin/rm -f ' .. shellQuote(dest) .. ' && /bin/cp ' .. shellQuote(src) .. ' ' .. shellQuote(dest))
	end
	LrTasks.pcall(function() LrFileUtils.copy(src, dest) end)
	return LrFileUtils.exists(dest) and true or false
end

-- Move src to dest, replacing dest; across volumes this is a copy + delete.
-- Returns true when dest exists afterwards.
function CPUtil.moveFile(src, dest)
	if useShell() then
		return sh('/bin/mv -f ' .. shellQuote(src) .. ' ' .. shellQuote(dest))
	end
	local moved = LrFileUtils.move(src, dest)
	if not moved and LrFileUtils.exists(src) then
		LrFileUtils.copy(src, dest)
		LrFileUtils.delete(src)
	end
	return LrFileUtils.exists(dest) and true or false
end

-- Of the given paths, return the ones nothing exists at, as
-- { [path] = 'missing' }, or 'dangling' for a symlink whose target is gone,
-- and whether every path was checked. One shell job checks them all on
-- macOS; when it outruns T.CHECK_WAIT (a crawling network volume) the sweep
-- is abandoned and the second value is false.
local function missingLocally(paths)
	local missing = {}
	if #paths == 0 then return missing, true end
	if useShell() then
		local listPath = tempFile('check') .. '.txt'
		local f = io.open(listPath, 'w')
		if f then
			f:write(table.concat(paths, '\n'), '\n')
			f:close()
			local lines = CPUtil.runShellScript({
				'while IFS= read -r p; do',
				'  if [ ! -e "$p" ]; then',
				'    if [ -L "$p" ]; then printf \'L %s\\n\' "$p"; else printf \'M %s\\n\' "$p"; fi',
				'  fi',
				'done < ' .. shellQuote(listPath),
				'printf \'END\\n\'',
			}, { maxWait = T.CHECK_WAIT })
			discard(listPath)
			if lines and lines[#lines] == 'END' then
				for _, line in ipairs(lines) do
					local kind, path = line:match('^(%a) (.*)$')
					if kind == 'L' then
						missing[path] = 'dangling'
					elseif kind == 'M' then
						missing[path] = 'missing'
					end
				end
				return missing, true
			end
			return missing, false
		end
	end
	for i, path in ipairs(paths) do
		if not LrFileUtils.exists(path) then missing[path] = 'missing' end
		if i % 50 == 0 and LrTasks.canYield() then LrTasks.yield() end
	end
	return missing, true
end

-- As above, but with a remote destination (RemotePush) a path that has left
-- the staging folder counts as present when the remote listing has it;
-- without a listing the answer is incomplete.
function CPUtil.missingFiles(paths, remote)
	local missing, complete = missingLocally(paths)
	if not remote or not complete then return missing, complete end
	for path in pairs(missing) do
		local has = remote.has(path)
		if has == nil then return missing, false end
		if has then missing[path] = nil end
	end
	return missing, true
end

-- For each group of candidate paths, the first one that exists (or nil), as
-- an array aligned with groups. Checking stops at the first hit within a
-- group, and one shell job handles every group on macOS.
local function firstExistingLocally(groups)
	local found = {}
	if #groups == 0 then return found end
	if useShell() then
		local listPath = tempFile('first') .. '.txt'
		local f = io.open(listPath, 'w')
		if f then
			for _, group in ipairs(groups) do
				f:write(table.concat(group, '\t'), '\n')
			end
			f:close()
			local lines = CPUtil.runShellScript({
				'SEP="$(printf \'\\t\')"',
				'i=0',
				'while IFS= read -r line; do',
				'  i=$((i+1)); hit=',
				'  rest=$line',
				'  while [ -n "$rest" ]; do',
				'    case $rest in',
				'      *"$SEP"*) cand=${rest%%"$SEP"*}; rest=${rest#*"$SEP"} ;;',
				'      *) cand=$rest; rest= ;;',
				'    esac',
				'    if [ -e "$cand" ]; then hit=$cand; break; fi',
				'  done',
				'  printf \'%s %s\\n\' "$i" "$hit"',
				'done < ' .. shellQuote(listPath),
				'printf \'END\\n\'',
			}, { stall = T.CHECK_WAIT })
			discard(listPath)
			if lines and lines[#lines] == 'END' then
				for _, line in ipairs(lines) do
					local i, path = line:match('^(%d+) (.*)$')
					if i and path ~= '' then found[tonumber(i)] = path end
				end
				return found
			end
		end
	end
	for i, group in ipairs(groups) do
		for _, cand in ipairs(group) do
			if LrFileUtils.exists(cand) then
				found[i] = cand
				break
			end
		end
		if i % 50 == 0 and LrTasks.canYield() then LrTasks.yield() end
	end
	return found
end

-- As above, with files already pushed to a remote destination (RemotePush)
-- counting as existing.
function CPUtil.firstExisting(groups, remote)
	local found = firstExistingLocally(groups)
	if remote then
		for i, group in ipairs(groups) do
			if not found[i] then
				for _, cand in ipairs(group) do
					if remote.has(cand) then
						found[i] = cand
						break
					end
				end
			end
		end
	end
	return found
end

-- For published videos, whether each needs republishing because of its
-- edit (CatalogSync's edited-video check). items: { { pub = published
-- path, orig = original path, edits = candidate edit paths } }. Returns an
-- array aligned with items ('republish', 'keep' or 'skip' when a file to
-- compare is not there) and whether the check finished. One shell job on
-- macOS: the edit is newer than the published file, or there is no edit
-- and the published file is not the original's size (the edit was removed).
function CPUtil.videoEditVerdicts(items)
	local verdicts = {}
	if #items == 0 then return verdicts, true end
	if useShell() then
		local listPath = tempFile('vedit') .. '.txt'
		local f = io.open(listPath, 'w')
		if f then
			for _, it in ipairs(items) do
				f:write(it.pub, '\t', it.orig, '\t', table.concat(it.edits, '\t'), '\n')
			end
			f:close()
			local lines = CPUtil.runShellScript({
				'SEP="$(printf \'\\t\')"',
				'i=0',
				'while IFS= read -r line; do',
				'  i=$((i+1))',
				'  pub=${line%%"$SEP"*}; rest=${line#*"$SEP"}',
				'  orig=${rest%%"$SEP"*}; rest=${rest#*"$SEP"}',
				'  if [ ! -e "$pub" ] || [ ! -e "$orig" ]; then printf \'S %s\\n\' "$i"; continue; fi',
				'  edit=',
				'  while [ -n "$rest" ]; do',
				'    case $rest in',
				'      *"$SEP"*) cand=${rest%%"$SEP"*}; rest=${rest#*"$SEP"} ;;',
				'      *) cand=$rest; rest= ;;',
				'    esac',
				'    if [ -e "$cand" ]; then edit=$cand; break; fi',
				'  done',
				'  if [ -n "$edit" ]; then',
				'    if [ "$edit" -nt "$pub" ]; then printf \'R %s\\n\' "$i"; else printf \'K %s\\n\' "$i"; fi',
				'  elif [ "$(/usr/bin/stat -L -f %z "$pub")" != "$(/usr/bin/stat -L -f %z "$orig")" ]; then',
				'    printf \'R %s\\n\' "$i"',
				'  else',
				'    printf \'K %s\\n\' "$i"',
				'  fi',
				'done < ' .. shellQuote(listPath),
				'printf \'END\\n\'',
			}, { maxWait = T.CHECK_WAIT })
			discard(listPath)
			if lines and lines[#lines] == 'END' then
				local byCode = { R = 'republish', K = 'keep', S = 'skip' }
				for _, line in ipairs(lines) do
					local code, i = line:match('^(%a) (%d+)$')
					if code and byCode[code] then verdicts[tonumber(i)] = byCode[code] end
				end
				return verdicts, true
			end
			return verdicts, false
		end
	end
	local function attrs(path)
		local ok, a = LrTasks.pcall(function() return LrFileUtils.fileAttributes(path) end)
		return ok and type(a) == 'table' and a or nil
	end
	for i, it in ipairs(items) do
		local pub, orig = attrs(it.pub), attrs(it.orig)
		if not (pub and orig) then
			verdicts[i] = 'skip'
		else
			local edit
			for _, cand in ipairs(it.edits) do
				edit = attrs(cand)
				if edit then break end
			end
			if edit then
				verdicts[i] = (tonumber(edit.fileModificationDate) or 0) > (tonumber(pub.fileModificationDate) or 0)
					and 'republish' or 'keep'
			else
				verdicts[i] = (tonumber(pub.fileSize) ~= tonumber(orig.fileSize)) and 'republish' or 'keep'
			end
		end
		if i % 50 == 0 and LrTasks.canYield() then LrTasks.yield() end
	end
	return verdicts, true
end

-- Files written by applyFileOps land under this name first and are renamed
-- into place, so a consumer of the mirror (Immich scanning the folder) never
-- sees a half-written photo.
local TMP_SUFFIX = '.cptmp'

-- Apply a batch of file operations, in one shell process on macOS. Each op is
--   { id = <key>, op = 'link' | 'copy' | 'move' | 'remove', src = path, dest = path, cleanup = path or nil }
-- 'link' makes dest a relative symlink to src; 'copy' and 'move' replace
-- dest with src's content (dest's directory is created); 'remove' deletes
-- dest. cleanup names a previous file to delete once the op succeeded.
-- fix = { exiftool = path, from = path } on a copy runs ExifTool over the
-- new file before it is renamed into place (CPUtil.exiftoolCopyCommand);
-- a failure there is reported on stderr but does not fail the copy.
-- The ops run one after another and each reports as it finishes, so a
-- batch that stalls (no op finished for T.BATCH_STALL seconds) is stopped
-- with the finished ops still credited; onProgress is called as ops finish.
-- Returns { [id] = true | false }, any error output, and true when the
-- batch stalled. opts.stall replaces the T.BATCH_STALL budget (a batch
-- carrying a multi-gigabyte video needs longer for one file to finish).
function CPUtil.applyFileOps(ops, onProgress, opts)
	local results = {}
	if #ops == 0 then return results, '', false end
	if useShell() then
		local lines = {}
		local dirs, dirList = {}, {}
		for _, op in ipairs(ops) do
			if op.op ~= 'remove' and op.dest then
				local d = LrPathUtils.parent(op.dest)
				if d and not dirs[d] then
					dirs[d] = true
					dirList[#dirList + 1] = shellQuote(d)
				end
			end
		end
		if #dirList > 0 then
			lines[#lines + 1] = '/bin/mkdir -p ' .. table.concat(dirList, ' ')
		end
		for i, op in ipairs(ops) do
			local dest = shellQuote(op.dest)
			local cmd
			if op.op == 'link' then
				local rel = CPUtil.relativePath(LrPathUtils.parent(op.dest), op.src)
				cmd = '/bin/ln -sfn ' .. shellQuote(rel) .. ' ' .. dest
			elseif op.op == 'copy' or op.op == 'move' then
				-- a stale temp file could be anything; never let cp follow it.
				-- Renditions arrive from Lightroom's temp folder as owner-only
				-- files (0700); on a share that mode travels with them and other
				-- accounts on the host (Immich's) cannot read the photo, so the
				-- copy is made world-readable before it is renamed into place.
				local tmp = shellQuote(op.dest .. TMP_SUFFIX)
				cmd = '/bin/rm -f ' .. tmp .. ' && /bin/' .. (op.op == 'copy' and 'cp' or 'mv -f') .. ' '
					.. shellQuote(op.src) .. ' ' .. tmp
				if op.fix then
					cmd = cmd .. ' && { ' .. CPUtil.exiftoolCopyCommand(op.fix.exiftool, op.fix.from, op.dest .. TMP_SUFFIX)
						.. ' || true; }'
				end
				cmd = cmd .. ' && /bin/chmod 644 ' .. tmp .. ' && /bin/mv -f ' .. tmp .. ' ' .. dest
			else
				cmd = '/bin/rm -f ' .. dest
			end
			local after = ''
			if op.cleanup then
				after = '/bin/rm -f ' .. shellQuote(op.cleanup) .. ' 2>/dev/null; '
			end
			lines[#lines + 1] = string.format('if { %s; }; then %sprintf \'ok %d\\n\'; else printf \'fail %d\\n\'; fi',
				cmd, after, i, i)
		end
		local out, err, finished = CPUtil.runShellScript(lines,
			{ stall = (opts and opts.stall) or T.BATCH_STALL, partial = true, onProgress = onProgress })
		if out then
			local okIndex = {}
			for _, line in ipairs(out) do
				local status, i = line:match('^(%a+) (%d+)$')
				if status == 'ok' then okIndex[tonumber(i)] = true end
			end
			for i, op in ipairs(ops) do results[op.id] = okIndex[i] or false end
			return results, err or '', not finished
		end
		-- the script could not run at all: fall through to LrFileUtils
	end
	for _, op in ipairs(ops) do
		local ok = false
		LrTasks.pcall(function()
			if op.op == 'remove' then
				if LrFileUtils.exists(op.dest) then LrFileUtils.delete(op.dest) end
				ok = true
				return
			end
			local dir = LrPathUtils.parent(op.dest)
			if dir and not LrFileUtils.exists(dir) then LrFileUtils.createAllDirectories(dir) end
			if op.op == 'link' then
				ok = CPUtil.makeSymlink(op.dest, op.src)
			else
				if LrFileUtils.exists(op.dest) then LrFileUtils.delete(op.dest) end
				if op.op == 'copy' then
					LrFileUtils.copy(op.src, op.dest)
					if op.fix and LrFileUtils.exists(op.dest) then
						local cmd = CPUtil.exiftoolCopyCommand(op.fix.exiftool, op.fix.from, op.dest)
						if WIN_ENV then cmd = '"' .. cmd .. '"' end
						LrTasks.pcall(function() LrTasks.execute(cmd) end)
					end
				else
					local moved = LrFileUtils.move(op.src, op.dest)
					if not moved and LrFileUtils.exists(op.src) then
						LrFileUtils.copy(op.src, op.dest)
						LrFileUtils.delete(op.src)
					end
				end
				ok = LrFileUtils.exists(op.dest) and true or false
			end
			if ok and op.cleanup and LrFileUtils.exists(op.cleanup) then
				LrFileUtils.delete(op.cleanup)
			end
		end)
		results[op.id] = ok
	end
	return results, '', false
end

-- True when the destination root is reachable (exists as a directory).
-- A NAS or external drive that is not mounted fails this check, and callers
-- skip all disk work until it comes back rather than erroring every poll.
function CPUtil.destinationAvailable(rootDir)
	if type(rootDir) ~= 'string' or rootDir == '' then return false end
	return CPUtil.isDirectory(rootDir)
end

-- Read publish settings for a service, normalized.
function CPUtil.serviceSettings(service)
	local ok, s = LrTasks.pcall(function() return service:getPublishSettings() end)
	if not ok then return {} end
	return CPUtil.normalizeSettings(s)
end

-- Shell snippet that deletes now-empty directories from dir upward, stopping
-- at (and never deleting) stopAt; nil when there is nothing to walk. rmdir
-- refuses non-empty directories, which ends the walk; a directory holding
-- nothing but .DS_Store counts as empty.
local function pruneChain(dir, stopAt)
	local parts = {}
	while dir and #dir > #stopAt and dir:sub(1, #stopAt + 1) == stopAt .. '/' do
		local d = shellQuote(dir)
		parts[#parts + 1] = '{ [ ! -e ' .. d .. ' ] || /bin/rmdir ' .. d .. ' 2>/dev/null'
			.. ' || { [ "$(/bin/ls -A ' .. d .. ')" = .DS_Store ] && /bin/rm -f '
			.. shellQuote(dir .. '/.DS_Store') .. ' && /bin/rmdir ' .. d .. '; }; }'
		dir = LrPathUtils.parent(dir)
	end
	if #parts == 0 then return nil end
	return table.concat(parts, ' && ')
end

-- Delete now-empty directories from dir upward, stopping at (and never deleting) stopAt.
function CPUtil.pruneEmptyDirs(dir, stopAt)
	if type(dir) ~= 'string' or type(stopAt) ~= 'string' or stopAt == '' then return end
	if useShell() then
		local chain = pruneChain(dir, stopAt)
		if chain then sh(chain) end
		return
	end
	while dir and #dir > #stopAt and dir:sub(1, #stopAt) == stopAt do
		if not LrFileUtils.exists(dir) then
			dir = LrPathUtils.parent(dir)
		else
			local hasEntry = false
			for entry in LrFileUtils.directoryEntries(dir) do
				if LrPathUtils.leafName(entry) ~= '.DS_Store' then
					hasEntry = true
					break
				end
			end
			if hasEntry then break end
			local ds = LrPathUtils.child(dir, '.DS_Store')
			if LrFileUtils.exists(ds) then LrFileUtils.delete(ds) end
			LrFileUtils.delete(dir)
			dir = LrPathUtils.parent(dir)
		end
	end
end

-- Prune from several directories at once (one shell process on macOS).
function CPUtil.pruneEmptyDirsAll(dirs, stopAt)
	if type(stopAt) ~= 'string' or stopAt == '' then return end
	local unique, list = {}, {}
	for _, d in ipairs(dirs) do
		if type(d) == 'string' and not unique[d] then
			unique[d] = true
			list[#list + 1] = d
		end
	end
	if #list == 0 then return end
	if useShell() then
		local lines = {}
		for _, d in ipairs(list) do
			local chain = pruneChain(d, stopAt)
			if chain then lines[#lines + 1] = chain end
		end
		if #lines > 0 then CPUtil.runShellScript(lines, { maxWait = T.BATCH_WAIT }) end
		return
	end
	for _, d in ipairs(list) do CPUtil.pruneEmptyDirs(d, stopAt) end
end

-- Remove a file or symlink at path. exists() follows symlinks, so a dangling
-- symlink reports as missing — fall back to rm -f for those.
function CPUtil.removeFileOrLink(path)
	if useShell() then
		sh('/bin/rm -f ' .. shellQuote(path))
	elseif LrFileUtils.exists(path) then
		LrFileUtils.delete(path)
	elseif MAC_ENV then
		LrTasks.pcall(function() LrTasks.execute('/bin/rm -f ' .. shellQuote(path)) end)
	end
end

local function underRoot(path, root)
	return type(path) == 'string' and path ~= '' and path:sub(1, #root + 1) == root .. '/'
end

-- Delete a published file (by absolute path) and prune empty dirs up to root.
function CPUtil.deletePublishedFile(path, root, remote)
	if remote then return CPUtil.deletePublishedFiles({ path }, root, remote) end
	if type(root) ~= 'string' or root == '' then return end
	path = CPUtil.localPathFor(path, root)
	-- never touch files outside the destination root
	if not underRoot(path, root) then return end
	CPUtil.removeFileOrLink(path)
	CPUtil.pruneEmptyDirs(LrPathUtils.parent(path), root)
end

-- Delete many published files and prune their directories, in one shell
-- process on macOS. Paths outside root are ignored. With a remote
-- destination (RemotePush) the staging copies go too, so nothing deleted
-- is pushed later, and while the destination is not mounted the deletions
-- are queued for the host instead of attempted on the missing mount.
function CPUtil.deletePublishedFiles(paths, root, remote)
	if type(root) ~= 'string' or root == '' then return end
	if remote then
		local staged, mountPaths = {}, {}
		for _, p in ipairs(paths) do
			p = CPUtil.localPathFor(p, root)
			if underRoot(p, root) then
				mountPaths[#mountPaths + 1] = p
				staged[#staged + 1] = remote.stagePath(p)
			end
		end
		if #mountPaths == 0 then return end
		CPUtil.deletePublishedFiles(staged, remote.staging)
		if remote.mounted() then
			CPUtil.deletePublishedFiles(mountPaths, root)
		else
			remote.queueDeletes(mountPaths)
		end
		return
	end
	local files, dirs, seenDir = {}, {}, {}
	for _, p in ipairs(paths) do
		p = CPUtil.localPathFor(p, root)
		if underRoot(p, root) then
			files[#files + 1] = p
			local d = LrPathUtils.parent(p)
			if d and not seenDir[d] then
				seenDir[d] = true
				dirs[#dirs + 1] = d
			end
		end
	end
	if #files == 0 then return end
	if useShell() then
		local lines = {}
		for _, p in ipairs(files) do lines[#lines + 1] = '/bin/rm -f ' .. shellQuote(p) end
		-- deepest directories first, so a parent is empty by the time its turn comes
		table.sort(dirs, function(a, b) return #a > #b end)
		for _, d in ipairs(dirs) do
			local chain = pruneChain(d, root)
			if chain then lines[#lines + 1] = chain end
		end
		CPUtil.runShellScript(lines, { maxWait = T.BATCH_WAIT })
		return
	end
	for _, p in ipairs(files) do CPUtil.removeFileOrLink(p) end
	for _, d in ipairs(dirs) do CPUtil.pruneEmptyDirs(d, root) end
end

-- Exclusion patterns: one per line or comma-separated; '*' is a wildcard;
-- matching is case-insensitive against the mirror path with or without the
-- 'collections/'/'folders/' prefix, and a match on any ancestor path
-- excludes the whole subtree.
function CPUtil.parseExcludes(text)
	local pats = {}
	for line in tostring(text or ''):gmatch('[^\r\n,]+') do
		line = line:match('^%s*(.-)%s*$')
		if line ~= '' then pats[#pats + 1] = line:lower() end
	end
	return pats
end

-- Exclusions added via the menu commands live in plug-in preferences (the
-- SDK cannot write publish-service settings); they merge with the patterns
-- from the service settings' Exclude field.
function CPUtil.combinedExcludes(settingsText)
	local pats = CPUtil.parseExcludes(settingsText)
	local prefs = LrPrefs.prefsForPlugin()
	for _, p in ipairs(CPUtil.parseExcludes(prefs.cp_excludes)) do
		pats[#pats + 1] = p
	end
	return pats
end

local function globToPattern(glob)
	local p = glob:gsub('[%^%$%(%)%%%.%[%]%+%-%?]', '%%%0'):gsub('%*', '.*')
	return '^' .. p .. '$'
end

function CPUtil.isExcluded(relPath, patterns)
	if not patterns or #patterns == 0 then return false end
	local function ancestors(path)
		local list, acc = {}, nil
		for part in path:gmatch('[^/]+') do
			acc = acc and (acc .. '/' .. part) or part
			list[#list + 1] = acc
		end
		return list
	end
	local lower = tostring(relPath):lower()
	local stripped = lower:gsub('^collections/', ''):gsub('^folders/', '')
	local full = ancestors(lower)
	local short = ancestors(stripped)
	for _, pat in ipairs(patterns) do
		-- a pattern naming a tree matches the full path; others match the
		-- path without the 'collections/'/'folders/' prefix
		local sided = pat:find('^collections/') or pat:find('^folders/')
		local lpat = globToPattern(pat)
		for _, c in ipairs(sided and full or short) do
			if c:find(lpat) then return true end
		end
	end
	return false
end

-- Source roots: absolute paths, one per line or comma-separated. Only photos
-- stored under one of them are published; an empty list means everything.
-- Matching is case-insensitive (macOS volumes usually are).
local function normalizePath(p)
	p = tostring(p or ''):gsub('\\', '/'):gsub('/+$', '')
	return p:lower()
end

function CPUtil.parseIncludes(text)
	local roots = {}
	for line in tostring(text or ''):gmatch('[^\r\n,]+') do
		line = line:match('^%s*(.-)%s*$')
		if line ~= '' then roots[#roots + 1] = normalizePath(line) end
	end
	return roots
end

-- True when path is one of the roots or inside one (or no roots are set).
function CPUtil.isIncluded(path, roots)
	if not roots or #roots == 0 then return true end
	if type(path) ~= 'string' then return false end
	local p = normalizePath(path)
	for _, r in ipairs(roots) do
		if p == r or p:sub(1, #r + 1) == r .. '/' then return true end
	end
	return false
end

-- True when some root lies below path, so its subfolders must be walked.
function CPUtil.containsIncluded(path, roots)
	if type(path) ~= 'string' then return false end
	local p = normalizePath(path) .. '/'
	for _, r in ipairs(roots or {}) do
		if r:sub(1, #p) == p then return true end
	end
	return false
end

-- Relative path from fromDir to toPath (both absolute, '/'-separated).
function CPUtil.relativePath(fromDir, toPath)
	local function split(p)
		local t = {}
		for part in tostring(p):gmatch('[^/]+') do t[#t + 1] = part end
		return t
	end
	local a, b = split(fromDir), split(toPath)
	local i = 1
	while a[i] and b[i] and a[i] == b[i] do i = i + 1 end
	local parts = {}
	for _ = i, #a do parts[#parts + 1] = '..' end
	for j = i, #b do parts[#parts + 1] = b[j] end
	return table.concat(parts, '/')
end

-- Create/replace a relative symlink at linkPath pointing to targetPath.
-- Must be called from an async task. Returns true on success. macOS only.
function CPUtil.makeSymlink(linkPath, targetPath)
	if not MAC_ENV then return false end
	local rel = CPUtil.relativePath(LrPathUtils.parent(linkPath), targetPath)
	local cmd = '/bin/ln -sfn ' .. shellQuote(rel) .. ' ' .. shellQuote(linkPath)
	if LrTasks.canYield() then return sh(cmd) end
	return LrTasks.execute(cmd) == 0
end

-- On-disk relative path ('folders/...' or 'collections/...') for a mirrored
-- published collection: stored in its collection settings by CatalogSync,
-- with a tree-walk fallback. Must be called from an async task.
function CPUtil.relPathFor(pubCollection)
	local ok, info = LrTasks.pcall(function() return pubCollection:getCollectionInfoSummary() end)
	local cs = ok and info and info.collectionSettings or nil
	if cs and type(cs.relPath) == 'string' and cs.relPath ~= '' then
		return cs.relPath
	end
	local names = { pubCollection:getName() }
	local okP, parent = LrTasks.pcall(function() return pubCollection:getParent() end)
	parent = okP and parent or nil
	while parent do
		table.insert(names, 1, parent:getName())
		local okN, nextParent = LrTasks.pcall(function() return parent:getParent() end)
		parent = okN and nextParent or nil
	end
	if #names >= 2 and names[#names] == names[#names - 1] then
		table.remove(names) -- folder-with-subfolders duplication
	end
	names[1] = string.lower(names[1])
	for i = 1, #names do names[i] = CPUtil.sanitize(names[i]) end
	return table.concat(names, '/')
end

-- Collections the plug-in owns (Previous Import) live in a top-level
-- "Catalog Publisher" collection set, which CatalogSync never mirrors into
-- the publish service, so nothing in them gets published by accident.
CPUtil.COLLECTION_SET = 'Catalog Publisher'
CPUtil.PREVIOUS_IMPORT = 'Previous Import'

-- The plug-in's own regular collection `name` and its set, or nil.
function CPUtil.findPluginCollection(catalog, name)
	local okS, sets = LrTasks.pcall(function() return catalog:getChildCollectionSets() end)
	for _, set in ipairs(okS and sets or {}) do
		if set:getName() == CPUtil.COLLECTION_SET then
			local okC, colls = LrTasks.pcall(function() return set:getChildCollections() end)
			for _, coll in ipairs(okC and colls or {}) do
				if coll:getName() == name and not coll:isSmartCollection() then return coll, set end
			end
			return nil, set
		end
	end
	return nil, nil
end

-- The same, created along with the set when missing. Must run inside a
-- catalog write gate; the result is usable within that same gate.
function CPUtil.ensurePluginCollection(catalog, name)
	local coll, set = CPUtil.findPluginCollection(catalog, name)
	if coll then return coll end
	set = set or catalog:createCollectionSet(CPUtil.COLLECTION_SET, nil, true)
	return catalog:createCollection(name, set, true)
end

-- Switch the Library grid to `sources` and wait (up to 2 s) until the grid
-- reports them; source switching is asynchronous.
function CPUtil.setActiveSourcesAndWait(catalog, sources, matchFn)
	catalog:setActiveSources(sources)
	for _ = 1, 20 do
		local ok, srcs = LrTasks.pcall(function() return catalog:getActiveSources() end)
		if ok and type(srcs) == 'table' and matchFn(srcs) then return true end
		LrTasks.sleep(0.1)
	end
	return false
end

-- Whether the active sources are exactly the given collection.
function CPUtil.isActiveCollection(srcs, coll)
	local ok, same = LrTasks.pcall(function()
		return #srcs == 1 and srcs[1] ~= nil and srcs[1].localIdentifier == coll.localIdentifier
	end)
	return ok and same or false
end

CPUtil.LR_PROCESS = 'Adobe Lightroom Classic'

-- Run an AppleScript through osascript (macOS). Returns the exit code and
-- the combined output.
function CPUtil.osascript(lines)
	local tmp = LrPathUtils.getStandardFilePath('temp')
	local outPath = LrPathUtils.child(tmp, 'cp-osa-' .. tostring(math.random(1000000)) .. '.out')
	local cmd = '/usr/bin/osascript'
	for _, l in ipairs(lines) do cmd = cmd .. ' -e ' .. shellQuote(l) end
	cmd = cmd .. ' > ' .. shellQuote(outPath) .. ' 2>&1'
	local rc = LrTasks.execute(cmd)
	local out = LrFileUtils.exists(outPath) and LrFileUtils.readFile(outPath) or ''
	LrTasks.pcall(function() LrFileUtils.delete(outPath) end)
	return rc, (out:gsub('%s+$', ''))
end

-- Mirror bases ("Mirror folders relative to", same format as the source
-- roots): a Lightroom folder inside one of them mirrors as its path below
-- that base instead of below the catalog's root folder name, so a root
-- "2026" at /Volumes/footage/originals/2026 and a root "Pictures" holding
-- ~/Pictures/2026 both land in folders/2026 with the bases
-- /Volumes/footage/originals and ~/Pictures. nil when no base holds path.
function CPUtil.mirrorRelPath(path, bases)
	if type(path) ~= 'string' or not bases or #bases == 0 then return nil end
	local clean = path:gsub('\\', '/'):gsub('/+$', '')
	local lower = clean:lower()
	local best
	for _, b in ipairs(bases) do
		if (lower == b or lower:sub(1, #b + 1) == b .. '/') and (not best or #b > #best) then best = b end
	end
	if not best then return nil end
	local rel = 'folders'
	for part in clean:sub(#best + 2):gmatch('[^/]+') do
		rel = rel .. '/' .. CPUtil.sanitize(part)
	end
	return rel
end

-- Move published files inside the destination: moves is a list of
-- { from =, to = } absolute paths under root. Directories are created as
-- needed and the ones left empty pruned, all in one shell job on macOS.
-- Nothing is overwritten: a file whose target exists stays put. Returns
-- { [from] = 'moved' | 'exists' | 'missing' | 'failed' } and whether every
-- move was attempted (a stalled job leaves the rest for next time).
function CPUtil.movePublishedFiles(moves, root)
	local result = {}
	if type(root) ~= 'string' or root == '' then return result, true end
	local ops = {}
	for _, mv in ipairs(moves) do
		if underRoot(mv.from, root) and underRoot(mv.to, root) and mv.from ~= mv.to then
			ops[#ops + 1] = mv
		end
	end
	if #ops == 0 then return result, true end
	local oldDirs, seen = {}, {}
	for _, mv in ipairs(ops) do
		local d = LrPathUtils.parent(mv.from)
		if d and not seen[d] then
			seen[d] = true
			oldDirs[#oldDirs + 1] = d
		end
	end
	if useShell() then
		local lines = {}
		for i, mv in ipairs(ops) do
			local from, to = shellQuote(mv.from), shellQuote(mv.to)
			lines[#lines + 1] = string.format(
				"if [ ! -e %s ] && [ ! -L %s ]; then printf 'missing %d\\n';"
				.. " elif [ -e %s ] || [ -L %s ]; then printf 'exists %d\\n';"
				.. " elif /bin/mkdir -p %s && /bin/mv -f %s %s; then printf 'moved %d\\n';"
				.. " else printf 'failed %d\\n'; fi",
				from, from, i, to, to, i, shellQuote(LrPathUtils.parent(mv.to)), from, to, i, i)
		end
		table.sort(oldDirs, function(a, b) return #a > #b end)
		for _, d in ipairs(oldDirs) do
			local chain = pruneChain(d, root)
			if chain then lines[#lines + 1] = chain end
		end
		lines[#lines + 1] = "printf 'END\\n'"
		local out = CPUtil.runShellScript(lines, { stall = T.BATCH_STALL, partial = true })
		local finished = false
		for _, line in ipairs(out or {}) do
			local status, i = line:match('^(%a+) (%d+)$')
			local op = status and ops[tonumber(i)]
			if op then result[op.from] = status end
			if line == 'END' then finished = true end
		end
		for _, mv in ipairs(ops) do
			if not result[mv.from] then result[mv.from] = 'failed' end
		end
		return result, finished
	end
	for _, mv in ipairs(ops) do
		local status = 'failed'
		LrTasks.pcall(function()
			if not LrFileUtils.exists(mv.from) then
				status = 'missing'
			elseif LrFileUtils.exists(mv.to) then
				status = 'exists'
			else
				local dir = LrPathUtils.parent(mv.to)
				if dir and not LrFileUtils.exists(dir) then LrFileUtils.createAllDirectories(dir) end
				if CPUtil.moveFile(mv.from, mv.to) then status = 'moved' end
			end
		end)
		result[mv.from] = status
	end
	for _, d in ipairs(oldDirs) do CPUtil.pruneEmptyDirs(d, root) end
	return result, true
end

return CPUtil
