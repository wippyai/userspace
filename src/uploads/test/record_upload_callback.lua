local upload_lib = require("upload_lib")
local security = require("security")

local function record_callback(event)
    assert(event.metadata.__upload_token == nil, "callback received its own token")
    local upload = assert(upload_lib.get_upload(event.upload_id))
    upload.metadata.callback_status = event.status
    upload.metadata.callback_actor = assert(security.actor()):id()
    return upload_lib.update_metadata(event.upload_id, upload.metadata)
end

return { record = record_callback }
