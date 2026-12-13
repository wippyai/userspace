local http = require("http")
local security = require("security")
local json = require("json")

local upload_lib = require("upload_lib")

local function first_text(value: string | {string} | nil): string?
    if type(value) == "table" then
        return value[1]
    end
    return value
end

-- Upload file handler
local function handler()
    local req, err = http.request()
    local res = http.response()

    if err then
        -- Handle request creation error
        if res then
            res:set_status(http.STATUS.INTERNAL_ERROR)
            res:write_json({
                success = false,
                error = "Failed to create request context",
                details = err
            })
        end
        return
    end

    if not req or not res then
        return nil, "Failed to get HTTP context"
    end

    -- Set JSON content type for response
    res:set_content_type(http.CONTENT.JSON)

    -- Check for multipart content
    if not req:is_content_type(http.CONTENT.MULTIPART) then
        res:set_status(http.STATUS.BAD_REQUEST)
        res:write_json({
            success = false,
            error = "Request must be multipart/form-data"
        })
        return
    end

    -- Get current user from security context
    local actor = security.actor()
    if not actor then
        res:set_status(http.STATUS.UNAUTHORIZED)
        res:write_json({
            success = false,
            error = "Authentication required"
        })
        return
    end

    -- Get user ID from actor
    local user_id = actor:id()
    if not user_id or user_id == "" then
        res:set_status(http.STATUS.UNAUTHORIZED)
        res:write_json({
            success = false,
            error = "Invalid user ID"
        })
        return
    end

    -- Parse multipart form with size limit
    local max_size = 50 * 1024 * 1024 -- 50MB limit
    local form, err = req:parse_multipart(max_size)
    if err then
        res:set_status(http.STATUS.BAD_REQUEST)
        res:write_json({
            success = false,
            error = "Failed to parse form data",
            details = err
        })
        return
    end

    -- Check if we have the file field
    if not form.files or not form.files.file or #form.files.file == 0 then
        res:set_status(http.STATUS.BAD_REQUEST)
        res:write_json({
            success = false,
            error = "No file uploaded",
            details = "Missing 'file' field in form data"
        })
        return
    end

    -- Get the file from the parsed form
    local file_part = form.files.file[1]

    local filename = file_part:name() or "unknown"
    local mime_type = file_part:header("Content-Type") or "application/octet-stream"
    local file_size = file_part:size() or 0

    -- Validate file
    if file_size <= 0 then
        res:set_status(http.STATUS.BAD_REQUEST)
        res:write_json({
            success = false,
            error = "Empty file"
        })
        return
    end

    -- Get file stream
    local stream, err = file_part:stream()
    if err then
        res:set_status(http.STATUS.INTERNAL_ERROR)
        res:write_json({
            success = false,
            error = "Failed to create file stream",
            details = tostring(err)
        })
        return
    end

    -- Parse metadata if provided
    local metadata = {}
    if form.values and form.values.metadata then
        local metadata_str = first_text(form.values.metadata)
        if metadata_str and metadata_str:match("^%s*{") then
            local decoded, decode_err = json.decode(metadata_str)
            if not decode_err and type(decoded) == "table" then
                -- These belong to the upload lifecycle. The callback token has
                -- its own form field below, separate from application metadata.
                decoded.__pipeline_cursor = nil
                decoded.__multipart_upload_id = nil
                decoded.__upload_token = nil
                metadata = decoded
            end
        end
    end

    -- Extract upload token if provided
    if form.values and form.values.upload_token then
        metadata.__upload_token = first_text(form.values.upload_token)
    end

    -- Determine storage type if specified
    local storage_type: string? = nil
    if form.values and form.values.storage_type then
        storage_type = first_text(form.values.storage_type)
    end

    -- Upload the file
    local upload, err = upload_lib.upload_file(
        user_id,
        stream,
        filename,
        file_size,
        mime_type,
        storage_type,
        metadata
    )

    if err then
        local status, payload = upload_lib.failure_response(err, "Failed to upload file")
        res:set_status(status)
        res:write_json(payload)
        return
    end

    -- Return success with upload record
    res:set_status(http.STATUS.OK)
    res:write_json({
        success = true,
        uuid = upload.uuid
    })
end

return {
    handler = handler
}