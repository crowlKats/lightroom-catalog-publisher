--[[
RemotePush: push the destination folder to a remote host with rsync over SSH.

With a remote host and path configured for a destination that is a mounted
share, the plug-in keeps writing to the share directly whenever it is
mounted. When it is not (away from home), it publishes into a local staging
folder instead, laid out like the destination, and after each cycle pushes
what is there to <host>:<path> with rsync, which streams the files instead
of waiting on the network for every chunk the way a mounted volume does. A
file leaves the staging folder once it is on the remote. Once the share is
mounted again, whatever is still staged is moved onto it directly (and queued
deletions applied there), with no need for the host to answer. Published
photos always record their destination path, so the two modes see the same
mirror.
Deletions made while unmounted are queued in a file under the staging root
and applied over SSH before the next push. Existence questions while
unmounted are answered from the staging folder and a listing of the remote
tree.
]]

local LrPathUtils = import 'LrPathUtils'
local LrFileUtils = import 'LrFileUtils'
local LrTasks = import 'LrTasks'
local LrProgressScope = import 'LrProgressScope'

require 'CPUtil'

RemotePush = RemotePush or {}
local state = RemotePush._state or { index = {} } -- host:path -> { set, time, count, stale }
RemotePush._state = state

local DELETES_FILE = '.cp-remote-deletes'
local INDEX_FILE = '.cp-remote-index'
local BATCH_FILES = 8     -- files per rsync run: each run is one step of the progress bar
local BATCH_BYTES = 64 * 1048576 -- a run also ends once it holds this much, so a video is a step of its own
local BATCH_MAX_WAIT = 4 * 3600 -- a run is bounded by rsync's own I/O timeout; this is a backstop
local RETRY_AFTER = 300   -- seconds before an unreachable host is tried again

-- Programs, overridable (tests point ssh at a local stand-in).
RemotePush.commands = {
	ssh = '/usr/bin/ssh',
	sshOpts = '-o BatchMode=yes -o ConnectTimeout=20 -o ServerAliveInterval=15 -o ServerAliveCountMax=4',
	rsync = nil, -- nil: Homebrew's rsync when installed, else the system one
	agent = nil, -- SSH agent socket; nil: detect, '': none
}

local q = CPUtil.shellQuote

local function trimSlash(p)
	return (tostring(p or ''):gsub('/+$', ''))
end

local function trim(s)
	return (tostring(s or ''):match('^%s*(.-)%s*$'))
end

local function rsyncPath()
	if RemotePush.commands.rsync then return RemotePush.commands.rsync end
	if LrFileUtils.exists('/opt/homebrew/bin/rsync') then return '/opt/homebrew/bin/rsync' end
	return '/usr/bin/rsync'
end

-- The SSH agent for connections made from inside Lightroom, which has no
-- SSH_AUTH_SOCK of its own: the environment's when there is one, else
-- gpg-agent's SSH socket (a hardware-backed key). Found once per
-- session. A key that needs a touch or PIN for every use still cannot be
-- used unattended; a multiplexed master connection (ControlMaster) opened
-- by hand covers that case without any agent here.
local function agentSocket()
	local c = RemotePush.commands
	if c.agent ~= nil then return c.agent ~= '' and c.agent or nil end
	if state.agent ~= nil then return state.agent or nil end
	local found = false
	local okE, env = pcall(function() return os.getenv and os.getenv('SSH_AUTH_SOCK') end)
	if okE and type(env) == 'string' and env ~= '' and CPUtil.exists(env) then
		found = env
	else
		local home = LrPathUtils.getStandardFilePath('home')
		local gpg = LrPathUtils.child(LrPathUtils.child(home, '.gnupg'), 'S.gpg-agent.ssh')
		if CPUtil.exists(gpg) then found = gpg end
	end
	if found and found:find('[%s\'"]') then found = false end -- cannot be passed unquoted
	state.agent = found
	if found then CPUtil.log('remote: using the SSH agent at', found) end
	return found or nil
end

function RemotePush.sshProgram()
	local c = RemotePush.commands
	local prog = c.ssh .. (c.sshOpts ~= '' and (' ' .. c.sshOpts) or '')
	local agent = agentSocket()
	if agent then prog = prog .. ' -o IdentityAgent=' .. agent end
	return prog
end
local sshProgram = RemotePush.sshProgram

-- A shell line running remoteCommand on the host (the remote login shell
-- parses it, so paths inside are quoted for sh).
local function sshCmd(remote, remoteCommand)
	return sshProgram() .. ' ' .. q(remote.host) .. ' ' .. q(remoteCommand)
end

local function ensureStaging(remote)
	if not LrFileUtils.exists(remote.staging) then
		LrTasks.pcall(function() LrFileUtils.createAllDirectories(remote.staging) end)
	end
end
local function deletesPath(remote) return LrPathUtils.child(remote.staging, DELETES_FILE) end
local function indexPath(remote) return LrPathUtils.child(remote.staging, INDEX_FILE) end

-- The staging folder for a service: its setting, else a folder in Pictures.
function RemotePush.stagingDir(settings)
	local dir = trimSlash(trim(CPUtil.setting(settings, 'cp_stagingDir')))
	if dir ~= '' then return dir end
	return LrPathUtils.child(LrPathUtils.getStandardFilePath('pictures'), 'Catalog Publisher Staging')
end

-- The remote target of a service, or nil when none is configured:
-- { host, path, root, staging, key, mounted(), rel(abs), stagePath(abs),
--   has(abs), queueDeletes(absList) }.
-- root is the destination (the share's mount point) and staging the local
-- folder used while it is not mounted; both hold the same relative layout.
-- has() says whether a destination path exists in the staging folder or,
-- by the remote listing, on the host; nil when no listing is available.
function RemotePush.remoteFor(settings)
	local host = trim(CPUtil.setting(settings, 'cp_remoteHost'))
	local path = trimSlash(trim(CPUtil.setting(settings, 'cp_remotePath')))
	local root = trimSlash(CPUtil.setting(settings, 'cp_rootDir'))
	if host == '' or path == '' or root == '' then return nil end
	local staging = RemotePush.stagingDir(settings)
	if staging == root then return nil end
	local remote = { host = host, path = path, root = root, staging = staging, key = host .. ':' .. path }
	function remote.mounted()
		return CPUtil.destinationAvailable(root)
	end
	function remote.rel(absPath)
		if type(absPath) ~= 'string' then return nil end
		for _, base in ipairs { root, staging } do
			if absPath:sub(1, #base + 1) == base .. '/' then return absPath:sub(#base + 2) end
		end
		return nil
	end
	function remote.stagePath(absPath)
		local rel = remote.rel(absPath)
		if not rel then return absPath end
		return CPUtil.toAbsolute(staging, rel)
	end
	function remote.has(absPath)
		local rel = remote.rel(absPath)
		if not rel then return false end
		if LrFileUtils.exists(CPUtil.toAbsolute(staging, rel)) then return true end
		local index = RemotePush.index(remote)
		if not index then return nil end
		return index[rel] == true
	end
	function remote.queueDeletes(absPaths)
		return RemotePush.queueDeletes(remote, absPaths)
	end
	return remote
end

-- What an ssh/rsync failure means, in words a person can act on.
local function explain(err)
	err = tostring(err or '')
	if err:find('Permission denied') then
		return 'SSH login refused: the key is not available (hardware key unplugged, agent not running?)'
	elseif err:find('Host key verification failed') then
		return 'host key not trusted: connect once from Terminal'
	elseif err:find('Could not resolve') or err:find('nodename nor servname') then
		return 'host name does not resolve (VPN down?)'
	elseif err:find('not currently available') then
		return 'the account on the host has no login shell'
	elseif err:find('unexpected end of file') or err:find('connection unexpectedly closed') then
		return 'connection lost during the transfer'
	elseif err:find('timed out') or err:find('Connection refused') or err:find('No route')
		or err:find('Network is unreachable') or err:find('Connection closed') or err:find('Broken pipe') then
		return 'no connection to the host'
	end
	local line = err:match('[^\n]+')
	return line and ('ssh: ' .. line:sub(1, 120)) or 'ssh failed without a message'
end

-- Whether the host answers an SSH connection (one short command). Returns
-- true, or false and the reason.
function RemotePush.reachable(remote)
	local lines, err = CPUtil.runShellScript({ sshCmd(remote, 'true') .. " && printf 'ok\\n'" }, { maxWait = 60 })
	local ok = lines ~= nil and lines[1] == 'ok'
	state.unreachable = state.unreachable or {}
	state.unreachable[remote.key] = (not ok) and CPUtil.now() or nil
	if ok then return true end
	if lines == nil and (err == nil or err == '') then return false, 'no answer from the host within 60 s' end
	-- the raw text goes to the log; the summary gets the explanation
	CPUtil.log('remote: ssh to', remote.host, 'failed:', (tostring(err or ''):gsub('%s+$', ''):gsub('\n', ' | '):sub(1, 300)))
	return false, explain(err)
end

local function parseListing(lines, last)
	local set, n = {}, 0
	for i = 1, last do
		local rel = lines[i]:match('^%./(.+)$')
		if rel then
			set[rel] = true
			n = n + 1
		end
	end
	return set, n
end

-- Files and links on the remote, as { [relPath] = true }, from one find over
-- SSH; refresh=true fetches again even when a listing is in memory. When the
-- host is unreachable the listing saved by the last successful fetch is
-- used (marked stale). nil when there is none at all.
function RemotePush.index(remote, refresh)
	local entry = state.index[remote.key]
	if entry and not refresh and not entry.stale then return entry.set end
	local lastFail = state.unreachable and state.unreachable[remote.key]
	local skip = lastFail and (CPUtil.now() - lastFail) < RETRY_AFTER
	if not skip then
		-- Empty files and files dated 1970 are the remains of a copy that died
		-- half way; they are left out so the repair pass publishes them again.
		-- Temp files of the mount-based flush (*.cptmp) and empty files older
		-- than a day are dropped: nothing will ever finish them, and an empty
		-- file nobody publishes any more would otherwise sit there for good
		-- (shown by Immich as a broken photo).
		local cmd = sshCmd(remote, 'cd ' .. q(remote.path)
				.. " && find . -type f \\( -name '*.cptmp' -o -size 0 \\) -mmin +1440 -delete"
				.. " ; find . \\( -type l -o -type f ! -size 0 -newermt 2000-01-01 ! -name '*.cptmp' \\) -print")
			.. " && printf 'END\\n'"
		local lines = CPUtil.runShellScript({ cmd }, { stall = CPUtil.TIMEOUTS.CHECK_WAIT })
		if lines and lines[#lines] == 'END' then
			local set, n = parseListing(lines, #lines - 1)
			state.index[remote.key] = { set = set, time = CPUtil.now(), count = n }
			ensureStaging(remote)
			local f = io.open(indexPath(remote), 'w')
			if f then
				for i = 1, #lines - 1 do f:write(lines[i], '\n') end
				f:close()
			end
			if state.unreachable then state.unreachable[remote.key] = nil end
			return set
		end
		state.unreachable = state.unreachable or {}
		state.unreachable[remote.key] = CPUtil.now()
	end
	if entry then return entry.set end
	local f = io.open(indexPath(remote), 'r')
	if not f then return nil end
	local lines = {}
	for line in f:lines() do lines[#lines + 1] = line end
	f:close()
	local set, n = parseListing(lines, #lines)
	state.index[remote.key] = { set = set, time = 0, count = n, stale = true }
	CPUtil.log(string.format('remote index: %s unreachable, using the saved listing (%d files)', remote.host, n))
	return set
end

-- Remember that the files at these relative paths are now on the remote.
local function indexAdd(remote, rels)
	local entry = state.index[remote.key]
	if not entry then return end
	for _, rel in ipairs(rels) do entry.set[rel] = true end
end

-- Queue deletions (absolute staging paths) for the remote. Returns how many
-- were queued; paths outside the staging root are ignored.
function RemotePush.queueDeletes(remote, absPaths)
	local rels = {}
	for _, p in ipairs(absPaths) do
		local rel = remote.rel(p)
		if rel then rels[#rels + 1] = rel end
	end
	if #rels == 0 then return 0 end
	ensureStaging(remote)
	local f = io.open(deletesPath(remote), 'a')
	if not f then
		CPUtil.log('remote: cannot write the deletion queue in', remote.staging)
		return 0
	end
	f:write(table.concat(rels, '\n'), '\n')
	f:close()
	local entry = state.index[remote.key]
	if entry then
		for _, rel in ipairs(rels) do entry.set[rel] = nil end
	end
	return #rels
end

local function readQueue(remote)
	local f = io.open(deletesPath(remote), 'r')
	if not f then return {} end
	local rels, seen = {}, {}
	for line in f:lines() do
		if line ~= '' and not seen[line] then
			seen[line] = true
			rels[#rels + 1] = line
		end
	end
	f:close()
	return rels
end

-- Apply the queued deletions on the remote (one ssh), or on the mounted
-- share itself when onShare, then drop them from the queue; anything queued
-- meanwhile stays. Returns ok, count.
local function applyDeletes(remote, onShare)
	local rels = readQueue(remote)
	if #rels == 0 then return true, 0 end
	local listPath = deletesPath(remote) .. '.0'
	local lf = io.open(listPath, 'w')
	if not lf then return false, #rels end
	lf:write(table.concat(rels, '\0'), '\0')
	lf:close()
	local remove = 'xargs -0 rm -f && find . -mindepth 1 -type d -empty -delete'
	-- the list goes in on stdin: of ssh, or of a subshell on the share
	local cmd = onShare
		and ('( cd ' .. q(remote.root) .. ' && ' .. remove .. ' )')
		or sshCmd(remote, 'cd ' .. q(remote.path) .. ' && ' .. remove)
	cmd = cmd .. ' < ' .. q(listPath) .. " && printf 'ok\\n'"
	local lines, err = CPUtil.runShellScript({ cmd }, { maxWait = CPUtil.TIMEOUTS.BATCH_WAIT })
	LrTasks.pcall(function() LrFileUtils.delete(listPath) end)
	if not (lines and lines[1] == 'ok') then
		CPUtil.log('remote: deleting', #rels, 'file(s) on', onShare and remote.root or remote.host, 'failed:',
			(tostring(err or ''):gsub('%s+$', ''):sub(1, 300)))
		return false, #rels
	end
	local applied = {}
	for _, rel in ipairs(rels) do applied[rel] = true end
	local rest = {}
	for _, rel in ipairs(readQueue(remote)) do
		if not applied[rel] then rest[#rest + 1] = rel end
	end
	LrTasks.pcall(function() LrFileUtils.delete(deletesPath(remote)) end)
	if #rest > 0 then
		local f = io.open(deletesPath(remote), 'w')
		if f then
			f:write(table.concat(rest, '\n'), '\n')
			f:close()
		end
	end
	return true, #rels
end

-- Move published files (moves: { from =, to = } absolute destination paths)
-- where they are right now: a copy still in the staging folder moves there;
-- the rest move on the share while it is mounted, otherwise on the host in
-- one ssh (a sh script with a line per file, so nothing is overwritten and
-- each file reports for itself). Returns { [from] = 'moved' | 'exists' |
-- 'missing' | 'failed' } and whether every move was attempted.
function RemotePush.moveFiles(remote, moves)
	local result, complete = {}, true
	local staged, rest = {}, {}
	for _, mv in ipairs(moves) do
		local sFrom = remote.stagePath(mv.from)
		if sFrom ~= mv.from and LrFileUtils.exists(sFrom) then
			staged[#staged + 1] = { from = sFrom, to = remote.stagePath(mv.to), orig = mv.from }
		else
			rest[#rest + 1] = mv
		end
	end
	if #staged > 0 then
		local r, done = CPUtil.movePublishedFiles(staged, remote.staging)
		for _, mv in ipairs(staged) do result[mv.orig] = r[mv.from] or 'failed' end
		complete = complete and done
	end
	if #rest == 0 then return result, complete end
	if remote.mounted() then
		local r, done = CPUtil.movePublishedFiles(rest, remote.root)
		for _, mv in ipairs(rest) do result[mv.from] = r[mv.from] or 'failed' end
		return result, complete and done
	end
	local last = state.unreachable and state.unreachable[remote.key]
	if last and CPUtil.now() - last < RETRY_AFTER then
		for _, mv in ipairs(rest) do result[mv.from] = 'failed' end
		return result, false
	end
	local ops, lines = {}, {}
	for _, mv in ipairs(rest) do
		local a, b = remote.rel(mv.from), remote.rel(mv.to)
		if a and b and a ~= b then
			ops[#ops + 1] = mv
			local i = #ops
			local dir = b:match('^(.*)/[^/]+$') or '.'
			lines[#lines + 1] = string.format(
				"if [ ! -e %s ] && [ ! -L %s ]; then printf 'missing %d\\n';"
				.. " elif [ -e %s ] || [ -L %s ]; then printf 'exists %d\\n';"
				.. " elif mkdir -p %s && mv -f %s %s; then printf 'moved %d\\n';"
				.. " else printf 'failed %d\\n'; fi",
				q(a), q(a), i, q(b), q(b), i, q(dir), q(a), q(b), i, i)
		else
			result[mv.from] = 'failed'
		end
	end
	if #ops == 0 then return result, complete end
	lines[#lines + 1] = 'find . -mindepth 1 -type d -empty -delete 2>/dev/null'
	lines[#lines + 1] = "printf 'END\\n'"
	ensureStaging(remote)
	local scriptPath = LrPathUtils.child(remote.staging, '.cp-remote-moves.sh')
	local f = io.open(scriptPath, 'w')
	if not f then
		for _, mv in ipairs(ops) do result[mv.from] = 'failed' end
		return result, false
	end
	f:write(table.concat(lines, '\n'), '\n')
	f:close()
	-- the script goes in on stdin of the remote shell
	local cmd = sshCmd(remote, 'cd ' .. q(remote.path) .. ' && sh -s') .. ' < ' .. q(scriptPath)
	local out, err = CPUtil.runShellScript({ cmd }, { maxWait = CPUtil.TIMEOUTS.BATCH_WAIT })
	LrTasks.pcall(function() LrFileUtils.delete(scriptPath) end)
	local finished, movedRels = false, {}
	for _, line in ipairs(out or {}) do
		local status, i = line:match('^(%a+) (%d+)$')
		local op = status and ops[tonumber(i)]
		if op then
			result[op.from] = status
			if status == 'moved' then movedRels[#movedRels + 1] = op end
		end
		if line == 'END' then finished = true end
	end
	for _, mv in ipairs(ops) do
		if not result[mv.from] then result[mv.from] = 'failed' end
	end
	if not finished then
		CPUtil.log('remote: moving', #ops, 'file(s) on', remote.host, 'failed:',
			(tostring(err or ''):gsub('%s+$', ''):gsub('\n', ' | '):sub(1, 300)))
		state.unreachable = state.unreachable or {}
		state.unreachable[remote.key] = CPUtil.now()
	end
	local entry = state.index[remote.key]
	if entry then
		for _, op in ipairs(movedRels) do
			entry.set[remote.rel(op.from)] = nil
			entry.set[remote.rel(op.to)] = true
		end
	end
	return result, complete and finished
end

-- Files and links waiting in the staging root, as relative paths (nil when
-- the folder could not be listed).
local function listStaging(remote)
	if not LrFileUtils.exists(remote.staging) then return {} end
	local lines = CPUtil.runShellScript({
		'cd ' .. q(remote.staging) .. ' && find . \\( -type f -o -type l \\) ! -name ' .. q('.cp-*')
			.. ' ! -name .DS_Store -print',
		"printf 'END\\n'",
	}, { maxWait = CPUtil.TIMEOUTS.DEFAULT_WAIT })
	if not lines or lines[#lines] ~= 'END' then return nil end
	local rels = {}
	for i = 1, #lines - 1 do
		local rel = lines[i]:match('^%./(.+)$')
		if rel then rels[#rels + 1] = rel end
	end
	return rels
end

-- How much is waiting: files in the staging folder plus queued deletions
-- (nil when the folder could not be listed).
function RemotePush.pendingCount(remote)
	local pending = listStaging(remote)
	if not pending then return nil end
	return #pending + #readQueue(remote)
end

-- Push the staging root to the remote: queued deletions first, then the
-- files in runs of up to BATCH_FILES files or BATCH_BYTES bytes. The system
-- rsync prints nothing until it is done (and its source removal is unreliable
-- with a file list), so each run is one step of the progress bar (a large
-- file such as a video is a run by itself) and the plug-in itself removes a
-- run's files from staging once rsync has confirmed them; a dead link ends
-- a run through rsync's own --timeout. While the share is mounted the same
-- runs go straight onto it (rsync from folder to folder, no ssh), so what
-- was staged away from home lands at home without the host being reachable.
-- Returns a one-line summary and a table { pushed, waiting, running,
-- blocked, failed, canceled, target } for the caller's bookkeeping
-- (blocked/failed hold the reason in words; target names where the files
-- went: the host, or 'the share').
function RemotePush.push(remote)
	local t0 = CPUtil.now()
	local pending = listStaging(remote)
	if not pending then return 'remote: could not list ' .. remote.staging, { failed = 'cannot list ' .. remote.staging, waiting = 0 } end
	local queued = #readQueue(remote)
	if #pending == 0 and queued == 0 then return 'remote: up to date', { pushed = 0, waiting = 0 } end
	-- one push at a time per staging folder, also across plug-in reloads
	-- (a reload does not stop a push the previous instance started)
	local pattern = 'rsync .* ' .. remote.staging:gsub('[%^%$%(%)%%%.%[%]%*%+%-%?|{}\\]', '\\%0') .. '/ '
	local running = CPUtil.runShellScript({
		'/usr/bin/pgrep -f ' .. q(pattern) .. " > /dev/null && printf 'yes\\n'",
		"printf 'END\\n'",
	}, { maxWait = 30 })
	if running and running[1] == 'yes' then
		return string.format('remote: a push is still running; %d file(s) waiting', #pending),
			{ running = true, waiting = #pending }
	end
	-- the share is back: drain onto it directly, the host need not answer
	local onShare = remote.mounted() and true or false
	local target = onShare and remote.root or remote.host
	if not onShare then
		local okR, why = RemotePush.reachable(remote)
		if not okR then
			return string.format('remote: %d file(s) and %d deletion(s) waiting for %s: %s',
				#pending, queued, remote.host, why), { blocked = why, waiting = #pending + queued }
		end
	end
	local parts = {}
	-- target: where the files went, for messages ("the share" or the host)
	local info = { pushed = 0, waiting = 0, target = onShare and 'the share' or remote.host }
	if queued > 0 then
		local ok, n = applyDeletes(remote, onShare)
		parts[#parts + 1] = string.format('%d deletion(s)%s', n, ok and '' or ' FAILED')
		if not ok then
			info.failed = onShare and 'deleting on the share failed' or 'deleting on the host failed'
			info.waiting = info.waiting + n
		end
	end
	if #pending > 0 then
		-- folders/ first: collections/ links point into it
		table.sort(pending, function(a, b)
			local fa, fb = a:sub(1, 8) == 'folders/', b:sub(1, 8) == 'folders/'
			if fa ~= fb then return fa end
			return a < b
		end)
		-- sizes, for a rate and a time estimate in the progress bar
		local sizes, totalBytes = {}, 0
		for _, rel in ipairs(pending) do
			local okA, attrs = LrTasks.pcall(function()
				return LrFileUtils.fileAttributes(CPUtil.toAbsolute(remote.staging, rel))
			end)
			local n = okA and type(attrs) == 'table' and tonumber(attrs.fileSize) or 0
			sizes[rel] = n
			totalBytes = totalBytes + n
		end
		local function mb(n) return string.format('%.0f MB', n / 1048576) end
		local scope = LrProgressScope {
			title = onShare
				and string.format('Catalog Publisher: moving %d staged file(s) (%s) onto %s', #pending, mb(totalBytes), remote.root)
				or string.format('Catalog Publisher: pushing %d file(s) (%s) to %s', #pending, mb(totalBytes), remote.host),
		}
		scope:setCancelable(true)
		local sent, failed, canceled = 0, false, false
		local sentBytes, tStart = 0, CPUtil.now()
		local listPath = LrPathUtils.child(remote.staging, '.cp-remote-batch')
		local i = 1
		while i <= #pending do
			if scope:isCanceled() then
				canceled = true
				break
			end
			local batch, batchBytes = {}, 0
			while i <= #pending and #batch < BATCH_FILES do
				local n = sizes[pending[i]] or 0
				if #batch > 0 and batchBytes + n > BATCH_BYTES then break end
				batch[#batch + 1] = pending[i]
				batchBytes = batchBytes + n
				i = i + 1
			end
			-- (in MB: the bridge to Lightroom does not like numbers past 2^31)
			scope:setPortionComplete(sentBytes / 1048576, totalBytes > 0 and totalBytes / 1048576 or 1)
			local caption = string.format('%d of %d: %s', sent + 1, #pending, LrPathUtils.leafName(batch[1]))
			local elapsed = CPUtil.now() - tStart
			if sentBytes > 0 and elapsed > 0 then
				local rate = sentBytes / elapsed
				local leftSec = (totalBytes - sentBytes) / rate
				caption = caption .. string.format(' - %.1f MB/s, about %s left', rate / 1048576,
					leftSec >= 3600 and string.format('%.1f h', leftSec / 3600) or string.format('%d min', math.max(1, leftSec / 60)))
			end
			scope:setCaption(caption)
			local lf = io.open(listPath, 'w')
			if not lf then
				failed = 'cannot write ' .. listPath
				break
			end
			lf:write(table.concat(batch, '\n'), '\n')
			lf:close()
			-- no --partial: a run that dies mid-file must leave nothing under the
			-- file's final name, or whatever reads the share (Immich) imports a
			-- truncated photo. The file is sent again from the start next time.
			local cmd = rsyncPath() .. ' -rltO --timeout=600'
				.. ' --files-from=' .. q(listPath)
				.. (onShare and '' or (' -e ' .. q(sshProgram())))
				.. ' ' .. q(remote.staging .. '/') .. ' '
				.. q(onShare and (remote.root .. '/') or (remote.host .. ':' .. remote.path .. '/'))
				.. " && printf 'RSYNC-OK\\n'"
			local lines, err = CPUtil.runShellScript({ cmd }, { maxWait = BATCH_MAX_WAIT, partial = true })
			if not (lines and lines[#lines] == 'RSYNC-OK') then
				failed = (tostring(err or ''):gsub('%s+$', ''):sub(1, 500))
				if failed == '' then failed = 'rsync did not finish' end
				break
			end
			-- confirmed on the remote: out of staging, into the listing
			local abs = {}
			for _, rel in ipairs(batch) do abs[#abs + 1] = CPUtil.toAbsolute(remote.staging, rel) end
			CPUtil.deletePublishedFiles(abs, remote.staging)
			indexAdd(remote, batch)
			sent = sent + #batch
			for _, rel in ipairs(batch) do sentBytes = sentBytes + (sizes[rel] or 0) end
		end
		LrTasks.pcall(function() LrFileUtils.delete(listPath) end)
		scope:done()
		local left = #pending - sent
		info.pushed, info.waiting = sent, info.waiting + left
		parts[#parts + 1] = string.format('%d file(s) %s in %.0fs%s', sent,
			onShare and 'moved onto the share' or 'pushed', CPUtil.now() - t0,
			left > 0 and string.format(', %d still waiting', left) or '')
		if canceled then
			parts[#parts + 1] = 'canceled'
			info.canceled = true
		elseif failed then
			CPUtil.log('remote: rsync to', target, 'failed:', failed)
			info.failed = onShare and ('copying onto the share failed: ' .. (failed:match('[^\n]+') or failed)) or explain(failed)
			parts[#parts + 1] = info.failed
		end
	end
	local summary = 'remote: ' .. table.concat(parts, ', ')
	CPUtil.log('push to ' .. (onShare and remote.root or (remote.host .. ':' .. remote.path)) .. ':', summary)
	return summary, info
end

-- Check the configuration from the settings dialog: SSH access and rsync on
-- the host. Returns a message for the user.
function RemotePush.test(settings)
	local remote = RemotePush.remoteFor(settings)
	if not remote then return 'Fill in the destination, the host and the remote path first (the staging folder must differ from the destination).' end
	local okR, why = RemotePush.reachable(remote)
	if not okR then
		return string.format('Cannot connect to %s: %s.\nCheck in Terminal: ssh -o BatchMode=yes %s true',
			remote.host, why, remote.host)
	end
	local lines = CPUtil.runShellScript({
		sshCmd(remote, 'command -v rsync >/dev/null 2>&1 && printf \'rsync\\n\'; test -d ' .. q(remote.path)
			.. ' && printf \'dir\\n\'; true'),
	}, { maxWait = 60 })
	local has = {}
	for _, l in ipairs(lines or {}) do has[l] = true end
	if not has.rsync then return 'Connected to ' .. remote.host .. ', but rsync is not installed there.' end
	if not has.dir then return 'Connected to ' .. remote.host .. ', rsync found; the folder ' .. remote.path .. ' does not exist yet (the first push creates it).' end
	return 'Connected to ' .. remote.host .. '; rsync found and ' .. remote.path .. ' exists.'
end
