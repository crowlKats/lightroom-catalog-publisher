local LrTasks = import 'LrTasks'
local LrFunctionContext = import 'LrFunctionContext'
local LrDialogs = import 'LrDialogs'

require 'CPUtil'
require 'CardImport'

LrTasks.startAsyncTask(function()
	LrFunctionContext.callWithContext('CatalogPublisher.UndoImport', function(context)
		local ok, err = LrTasks.pcall(function() CardImport.undo(context) end)
		if not ok then
			CPUtil.log('undo last import failed:', err)
			LrDialogs.message('Catalog Publisher: undo failed', tostring(err), 'critical')
		end
	end)
end)
