local time = require("time")
local funcs = require("funcs")
local upload_repo = require("upload_repo")
local upload_type = require("upload_type")
local upload_tokens = require("upload_tokens")
local security = require("security")

local STATUS = {
    UPLOADED = "uploaded",
    QUEUED = "queued",
    PROCESSING = "processing",
    COMPLETED = "completed",
    ERROR = "error"
}

local USER_NOTIFICATION_TOPIC = "user.%s"
local UPLOAD_STATUS_TOPIC = "upload:%s"

local CURSOR_KEY = "__pipeline_cursor"
local CURSOR_STATE = {
    ACTIVE = "active",
    DEFERRED = "deferred",
}

type Cursor = {
    index: number?,
    func: string?,
    state: string?,
    recoveries: number?,
}

local pipeline_lib = {}

-- Send notification about upload status change
function pipeline_lib.notify_status_change(upload, status, stage_title, error_msg)
    if not upload or not upload.user_id or not upload.uuid then
        return
    end

    -- Format topics
    local user_topic = string.format(USER_NOTIFICATION_TOPIC, upload.user_id)
    local upload_topic = string.format(UPLOAD_STATUS_TOPIC, upload.uuid)

    -- Prepare notification payload
    local notification = {
        uuid = upload.uuid,
        status = status,
        timestamp = time.now():format_rfc3339()
    }

    -- Add stage title if provided
    if stage_title then
        notification.stage = stage_title
    end

    -- Add error details if available
    if error_msg then
        notification.error = error_msg
    end

    -- Send to user notification topic
    process.send(user_topic, upload_topic, notification)

    print("Sent notification to", user_topic, "about upload", upload.uuid, "status:", status, stage_title and ("stage: " .. stage_title) or "")
end

-- Merge metadata instead of overwriting
function pipeline_lib.merge_metadata(existing_metadata, new_metadata)
    if not existing_metadata then
        return new_metadata
    end

    if not new_metadata then
        return existing_metadata
    end

    local merged = {}

    -- Copy existing metadata
    for k, v in pairs(existing_metadata) do
        merged[k] = v
    end

    -- Merge in new metadata (overwriting existing keys)
    for k, v in pairs(new_metadata) do
        merged[k] = v
    end

    return merged
end

function pipeline_lib.invoke_upload_token(upload, status, error_msg)
    if not upload or not upload.metadata or not upload.metadata.__upload_token then
        return
    end

    -- Token decoding can raise when the callback key is unavailable. The upload
    -- is already stored, so handle that failure like an unreadable token.
    local ok, payload, err = pcall(upload_tokens.unpack, tostring(upload.metadata.__upload_token))
    if not ok or err then
        print("Upload token unpack failed for", upload.uuid, ":", err or payload)
        return
    end

    if status == STATUS.UPLOADED and not payload.announce_uploaded then
        return
    end

    local func_id = tostring(status == STATUS.ERROR and payload.on_error_id or payload.function_id)
    if not func_id or func_id == "nil" then
        return
    end

    local actor = security.new_actor(tostring(payload.actor_id), {})
    local scope = security.named_scope(tostring(payload.actor_scope))

    local executor = funcs.new()
        :with_actor(actor)
        :with_scope(scope)
        :with_context({
            upload_id = upload.uuid,
            user_id = upload.user_id,
        })

    -- Build callback metadata without the token itself
    local clean_metadata = {}
    if upload.metadata then
        for k, v in pairs(upload.metadata) do
            if k ~= "__upload_token" then
                clean_metadata[k] = v
            end
        end
    end

    local _, call_err = executor:call(tostring(func_id), {
        upload_id = upload.uuid,
        status = status,
        error = error_msg,
        mime_type = upload.mime_type,
        size = upload.size,
        storage_id = upload.storage_id,
        storage_path = upload.storage_path,
        type_id = upload.type_id,
        metadata = clean_metadata,
        params = payload.params,
    })

    if call_err then
        print("Upload token callback failed for", upload.uuid, ":", call_err)
    end
end

function pipeline_lib.cursor_of(upload: any): Cursor?
    local metadata = upload and upload.metadata
    if type(metadata) ~= "table" then
        return nil
    end

    local cursor = metadata[CURSOR_KEY]
    if type(cursor) == "table" then
        return cursor
    end
    if type(cursor) == "string" and cursor ~= "" then
        return { func = cursor }
    end
    return nil
end

function pipeline_lib.is_deferred(cursor: Cursor?): boolean
    if type(cursor) ~= "table" then
        return false
    end
    return cursor.state ~= CURSOR_STATE.ACTIVE
end

function pipeline_lib.heartbeat(upload_id)
    return upload_repo.touch(upload_id)
end

local function clear_resume_cursor(upload)
    if not upload.metadata or upload.metadata[CURSOR_KEY] == nil then
        return
    end

    local cleaned = {}
    for k, v in pairs(upload.metadata) do
        if k ~= CURSOR_KEY then
            cleaned[k] = v
        end
    end

    local _, err = upload_repo.update_metadata(upload.uuid, cleaned)
    if err then
        print("Warning: failed to clear pipeline cursor for", upload.uuid, ":", err)
    else
        upload.metadata = cleaned
    end
end

function pipeline_lib.fail_upload(upload, error_msg, stage_title)
    print("Error processing upload", upload.uuid, ":", error_msg)

    clear_resume_cursor(upload)

    local _, update_err = upload_repo.update_status(
        upload.uuid,
        STATUS.ERROR,
        error_msg
    )

    if update_err then
        print("Failed to update error status for upload", upload.uuid, ":", update_err)
    end

    pipeline_lib.notify_status_change(upload, STATUS.ERROR, stage_title, error_msg)

    pipeline_lib.invoke_upload_token(upload, STATUS.ERROR, error_msg)

    return false, error_msg
end

local function resume_index(pipeline, cursor)
    if not cursor or cursor.func == nil then
        return 1
    end

    local func = tostring(cursor.func)
    local index = tonumber(cursor.index)
    if index and pipeline[index] and pipeline[index].func == func then
        return index
    end

    for i, stage in ipairs(pipeline) do
        if stage.func == func then
            return i
        end
    end

    return nil, "Cannot resume upload: stage '" .. func .. "' is not in the pipeline"
end

local function active_cursor(pipeline, index, previous)
    return {
        index = index,
        func = tostring(pipeline[index].func),
        state = CURSOR_STATE.ACTIVE,
        recoveries = previous and previous.recoveries or nil,
    }
end

-- Process a single upload using funcs library
function pipeline_lib.process_upload(upload)
    -- Update status to processing
    local _, err = upload_repo.update_status(upload.uuid, STATUS.PROCESSING)
    if err then
        print("Failed to update status for upload", upload.uuid, ":", err)
        return false, "Status update failed: " .. err
    end

    -- Notify about processing status
    pipeline_lib.notify_status_change(upload, STATUS.PROCESSING)

    -- Check if upload has a type_id
    if not upload.type_id or upload.type_id == "" then
        return pipeline_lib.fail_upload(upload, "Upload has no type_id assigned")
    end

    -- Get pipeline stages for this upload type
    local pipeline, err = upload_type.get_pipeline(upload.type_id)
    if err then
        return pipeline_lib.fail_upload(upload, "Failed to get pipeline: " .. err)
    end

    local actor = security.new_actor(tostring(upload.user_id), { context_id = "upload:" .. tostring(upload.uuid) })

    -- Create a function executor with context
    local executor = funcs.new():with_context({
        upload_id = upload.uuid,
        user_id = upload.user_id,
        mime_type = upload.mime_type,
        type_id = upload.type_id
    }):with_actor(actor)

    local cursor = pipeline_lib.cursor_of(upload)
    local start_index, resume_err = resume_index(pipeline, cursor)
    if not start_index then
        return pipeline_lib.fail_upload(upload, resume_err .. " for type " .. tostring(upload.type_id))
    end
    if start_index > 1 then
        print("Resuming upload", upload.uuid, "from stage", start_index, "of", #pipeline)
    end

    if cursor and pipeline_lib.is_deferred(cursor) then
        local resumed = pipeline_lib.merge_metadata(upload.metadata or {}, {})
        resumed[CURSOR_KEY] = active_cursor(pipeline, start_index, cursor)

        local _, resume_meta_err = upload_repo.update_metadata(upload.uuid, resumed)
        if resume_meta_err then
            print("Warning: Failed to mark the resumed stage active for", upload.uuid, ":", resume_meta_err)
        else
            upload.metadata = resumed
        end
    end

    -- Execute each processor in sequence
    for i = start_index, #pipeline do
        local stage = pipeline[i]
        if not stage then
            return pipeline_lib.fail_upload(upload, "Pipeline stage " .. i .. " is missing for type " ..
                tostring(upload.type_id))
        end

        local processor_id = stage.func
        local stage_title = stage.title or ("Stage " .. i)

        print("Running processor", i, processor_id, "for upload", upload.uuid, "stage:", stage_title)

        -- Notify about current stage processing
        pipeline_lib.notify_status_change(upload, STATUS.PROCESSING, stage_title)

        -- Call the processor function
        local result, err = executor:call(tostring(processor_id), {
            upload_id = upload.uuid,
            mime_type = upload.mime_type,
            storage_id = upload.storage_id,
            storage_path = upload.storage_path,
            size = upload.size,
            metadata = upload.metadata,
            processor_id = processor_id
        })

        -- Check for errors
        if err or not result then
            local error_msg = tostring(err) or "Processing failed at step " .. i
            return pipeline_lib.fail_upload(upload, error_msg, stage_title)
        end

        if result.defer then
            local merged = pipeline_lib.merge_metadata(upload.metadata or {}, result.metadata or {})
            merged[CURSOR_KEY] = {
                index = i,
                func = tostring(processor_id),
                state = CURSOR_STATE.DEFERRED,
                recoveries = cursor and cursor.recoveries or nil,
            }

            local _, metadata_err = upload_repo.update_metadata(upload.uuid, merged)
            if metadata_err then
                return pipeline_lib.fail_upload(upload, "Failed to persist deferred state at stage '" ..
                    tostring(processor_id) .. "': " .. tostring(metadata_err), stage_title)
            end

            upload.metadata = merged
            return true
        end

        local merged = pipeline_lib.merge_metadata(upload.metadata or {}, result.metadata or {})
        if i < #pipeline then
            merged[CURSOR_KEY] = active_cursor(pipeline, i + 1, cursor)
        else
            merged[CURSOR_KEY] = nil
        end

        local _, metadata_err = upload_repo.update_metadata(upload.uuid, merged)
        if metadata_err then
            print("Warning: Failed to update metadata for upload", upload.uuid, ":", metadata_err)
        else
            upload.metadata = merged
        end
    end

    clear_resume_cursor(upload)

    -- Update status to completed
    local _, update_err = upload_repo.update_status(upload.uuid, STATUS.COMPLETED)
    if update_err then
        print("Failed to update completion status for upload", upload.uuid, ":", update_err)
        return false, "Status update failed: " .. update_err
    end

    -- Notify about completion status
    pipeline_lib.notify_status_change(upload, STATUS.COMPLETED)

    pipeline_lib.invoke_upload_token(upload, STATUS.COMPLETED)

    return true
end

-- Export constants
pipeline_lib.STATUS = STATUS
pipeline_lib.CURSOR_KEY = CURSOR_KEY
pipeline_lib.CURSOR_STATE = CURSOR_STATE

return pipeline_lib
