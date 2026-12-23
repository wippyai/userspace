local env = require("env")
local logger = require("logger")

local log = logger:named("upload_limits")

local ENV_MAX_SIZE = "userspace.uploads.env:max_upload_size"

local KiB = 1024
local MiB = 1024 * KiB
local GiB = 1024 * MiB
local TiB = 1024 * GiB

local SINGLE_PUT_MAX = 5 * TiB
local MULTIPART_MAX_PARTS = 10000
local MULTIPART_MAX_PART_SIZE = 5 * GiB
local MULTIPART_MAX = MULTIPART_MAX_PARTS * MULTIPART_MAX_PART_SIZE

local FILE_TOO_LARGE = "file_too_large"
local SIZE_MISMATCH = "size_mismatch"
local NOT_RECEIVED = "upload_not_received"
local STORAGE_UNAVAILABLE = "storage_unavailable"
local LIMITS_INVALID = "upload_limits_invalid"

local INVALID_SIZE = "Invalid file size"

local UNITS = {
    b = 1,
    kb = 1000,
    mb = 1000 ^ 2,
    gb = 1000 ^ 3,
    tb = 1000 ^ 4,
    kib = KiB,
    mib = MiB,
    gib = GiB,
    tib = TiB,
}

local upload_limits = {}

upload_limits.SINGLE_PUT_MAX = SINGLE_PUT_MAX
upload_limits.MULTIPART_MAX_PARTS = MULTIPART_MAX_PARTS
upload_limits.MULTIPART_MAX_PART_SIZE = MULTIPART_MAX_PART_SIZE
upload_limits.MULTIPART_MAX = MULTIPART_MAX
upload_limits.FILE_TOO_LARGE = FILE_TOO_LARGE
upload_limits.SIZE_MISMATCH = SIZE_MISMATCH
upload_limits.NOT_RECEIVED = NOT_RECEIVED
upload_limits.STORAGE_UNAVAILABLE = STORAGE_UNAVAILABLE
upload_limits.LIMITS_INVALID = LIMITS_INVALID
upload_limits.INVALID_SIZE = INVALID_SIZE

local function is_byte_count(value)
    return type(value) == "number"
        and value == value
        and value > 0
        and value ~= math.huge
        and value == math.floor(value)
end

local function bytes_text(value)
    if type(value) ~= "number" then
        return tostring(value)
    end
    if value == math.floor(value) and math.abs(value) < 2 ^ 53 then
        return string.format("%.0f", value)
    end
    return string.format("%g", value)
end

local function nonblank(value)
    if value == nil then
        return nil
    end
    local text = tostring(value)
    if text:match("^%s*$") then
        return nil
    end
    return text
end

local function kind_of(err)
    if err == nil then
        return nil
    end
    local ok, kind = pcall(function()
        return err:kind()
    end)
    if ok then
        return kind
    end
    return nil
end

local function parse_size(text)
    local amount_text, unit = text:match("^%s*([%d%.]+)%s*(%a*)%s*$")
    if not amount_text then
        return nil
    end

    local amount = tonumber(amount_text)
    if not amount then
        return nil
    end

    local multiplier = 1
    if unit ~= "" then
        multiplier = UNITS[unit:lower()]
        if not multiplier then
            return nil
        end
    end

    local bytes = amount * multiplier
    if not is_byte_count(bytes) then
        return nil
    end
    return bytes
end

function upload_limits.too_large(size, limit)
    return errors.new({
        message = "File is too large: " .. bytes_text(size)
            .. " bytes, the limit is " .. bytes_text(limit) .. " bytes",
        kind = errors.INVALID,
        retryable = false,
        details = { code = FILE_TOO_LARGE, size = size, max_size = limit },
    })
end

function upload_limits.size_mismatch(declared, received)
    return errors.new({
        message = "Upload size mismatch: declared " .. bytes_text(declared)
            .. " bytes, storage holds " .. bytes_text(received) .. " bytes",
        kind = errors.INVALID,
        retryable = false,
        details = { code = SIZE_MISMATCH, declared = declared, received = received },
    })
end

function upload_limits.not_received(message)
    return errors.new({
        message = message or "The upload has not reached storage yet",
        kind = errors.CONFLICT,
        retryable = true,
        details = { code = NOT_RECEIVED },
    })
end

function upload_limits.storage_unavailable(message, retryable)
    return errors.new({
        message = tostring(message),
        kind = errors.UNAVAILABLE,
        retryable = retryable == true,
        details = { code = STORAGE_UNAVAILABLE },
    })
end

function upload_limits.invalid_config(message)
    return errors.new({
        message = tostring(message),
        kind = errors.INTERNAL,
        retryable = false,
        details = { code = LIMITS_INVALID },
    })
end

function upload_limits.parse_config(raw)
    raw = raw or {}

    local text = nonblank(raw.max_size)
    if not text then
        return { max_size = nil }
    end

    local bytes = parse_size(text)
    if not bytes then
        return nil, "max_upload_size must be a number of bytes or a number with KB, MB, GB, TB"
            .. " (powers of 1000) or KiB, MiB, GiB, TiB (powers of 1024); leave it empty for"
            .. " no limit, got '" .. text .. "'"
    end

    return { max_size = bytes }
end

-- The module's HTTP handlers read this through the userspace.uploads:settings_access
-- policy, whatever the caller's policies grant. Code calling upload_lib from
-- its own functions reads it in its own scope; a scope that may not read it
-- (an explicit deny, or no grant there) gets no limit of its own, with an
-- error in the log, rather than an outage.
function upload_limits.load_config()
    local value, err = env.get(ENV_MAX_SIZE)
    if err then
        if kind_of(err) ~= errors.NOT_FOUND then
            log:error("cannot read max_upload_size; no upload size limit of its own applies", {
                error = tostring(err),
            })
        end
        return { max_size = nil }
    end

    local config, parse_err = upload_limits.parse_config({ max_size = value })
    if not config then
        log:error("max_upload_size is invalid; new uploads are refused until it is fixed, uploads under way are held to the storage ceiling", {
            value = value,
            error = parse_err,
        })
        return nil, upload_limits.invalid_config(parse_err)
    end
    return config
end

function upload_limits.limit_for(ceiling, config)
    local max_size = config and config.max_size
    if max_size and (ceiling == nil or max_size < ceiling) then
        return max_size
    end
    return ceiling
end

function upload_limits.check_max(size, ceiling, config)
    local limit = upload_limits.limit_for(ceiling, config)
    if limit and type(size) == "number" and size > limit then
        return nil, upload_limits.too_large(size, limit)
    end
    return true
end

function upload_limits.check(size, ceiling, config)
    if not is_byte_count(size) then
        return nil, INVALID_SIZE
    end
    return upload_limits.check_max(size, ceiling, config)
end

return upload_limits
