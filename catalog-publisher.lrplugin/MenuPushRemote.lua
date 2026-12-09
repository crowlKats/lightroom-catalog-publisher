local LrTasks = import 'LrTasks'
local LrDialogs = import 'LrDialogs'

require 'AutoPublish'

LrTasks.startAsyncTask(function()
	LrDialogs.showBezel('Catalog Publisher: pushing to the remote…')
	local summary = AutoPublish.pushAllNow()
	LrDialogs.showBezel('Catalog Publisher: ' .. summary:gsub('\n', ' | '))
end)
