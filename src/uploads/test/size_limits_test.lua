local test = require("test")
local uuid = require("uuid")
local json = require("json")
local env = require("env")
local store = require("store")
local client = require("http_client")
local security = require("security")
local upload_lib = require("upload_lib")
local upload_repo = require("upload_repo")
local upload_limits = require("upload_limits")

local KiB = 1024
local MiB = 1024 * KiB
local GiB = 1024 * MiB
local TiB = 1024 * GiB

local SINGLE_PUT_MAX = 5 * TiB
local MULTIPART_MAX = 10000 * 5 * GiB

local RTF_TYPE = "app:type.rtf_test"
local S3_ID = "app:uploads.s3"
local MAX_SIZE_ENV = "userspace.uploads.env:max_upload_size"
local FAKE_S3_STORE = "app:fake_s3_store"
local DENY_SIZE_LIMIT = "app:upload_test_deny_size_limit"
local ALLOW_WITHOUT_ENV = "app:upload_test_allow_without_env"

-- Sets max_upload_size in the environment while fn runs. The test app keeps
-- its environment in a file, so the value is cleared even when fn fails, or
-- it would leak into the next run.
local function with_max_upload_size(value, fn)
    local _, set_err = env.set(MAX_SIZE_ENV, value)
    test.is_nil(set_err)
    local ok, err = pcall(fn)
    env.set(MAX_SIZE_ENV, "")
    if not ok then
        error(err, 0)
    end
end

-- A stand-in for the S3 handle: objects maps keys to { size = n, headers = t },
-- with fail_heads = k to fail the first k HEADs or error = err to fail them
-- all; calls records what the code under test asked for.
local function fake_storage(objects)
    local calls = { opened = 0, released = 0, head = {}, deleted = {}, completed = {}, presigned = {} }
    local storage = {}

    function storage:head_object(key)
        calls.head[#calls.head + 1] = key
        local object = objects[key]
        if object == nil then
            return nil, errors.new({ message = "not_found", kind = errors.NOT_FOUND, retryable = false })
        end
        if object.fail_heads and object.fail_heads > 0 then
            object.fail_heads = object.fail_heads - 1
            return nil, errors.new({ message = "storage unavailable", kind = errors.UNAVAILABLE, retryable = true })
        end
        if object.error then
            return nil, object.error
        end
        return { size = object.size, etag = "\"etag\"", headers = object.headers }
    end

    function storage:delete_objects(keys)
        for _, key in ipairs(keys) do
            calls.deleted[#calls.deleted + 1] = key
            objects[key] = nil
        end
        return true
    end

    function storage:complete_multipart_upload(key, _upload_id, _parts)
        calls.completed[#calls.completed + 1] = key
        return { etag = "\"etag\"" }
    end

    function storage:presigned_put_url(key, options)
        calls.presigned[#calls.presigned + 1] = { key = key, options = options }
        return "https://storage.test/" .. key
    end

    function storage:release()
        calls.released = calls.released + 1
        return true
    end

    local function open(_storage_id)
        calls.opened = calls.opened + 1
        return storage
    end

    return open, calls
end

local function recorder()
    local published = {}
    return published, function(upload_id)
        published[#published + 1] = upload_id
        return true
    end
end

local function pending_upload(user_id, size, metadata, filename)
    local id = uuid.v4()
    local key = user_id .. "/" .. id .. "/" .. (filename or "report.rtf")
    local _, err = upload_repo.create(
        id, user_id, size, "application/rtf",
        S3_ID, key, RTF_TYPE, metadata or { filename = "report.rtf" },
        "pending"
    )
    test.is_nil(err)
    return id, key
end

local function multipart_upload(user_id, size, filename)
    return pending_upload(user_id, size, { filename = "report.rtf", __multipart_upload_id = "mp-1" }, filename)
end

local function status_of(id)
    local row = assert(upload_repo.get(id))
    return row.status, row
end

local function deleted_by_fake_s3(key)
    local records = assert(store.get(FAKE_S3_STORE))
    local value = records:get("deleted:" .. key)
    records:release()
    return value == true
end

local function bearer_for(user, extra_policies, base_policy)
    local tokens = assert(security.token_store("app:upload_tokens_store"))
    local policies = { assert(security.policy(base_policy or "app:upload_test_allow")) }
    for _, id in ipairs(extra_policies or {}) do
        policies[#policies + 1] = assert(security.policy(id))
    end
    local bearer = assert(tokens:create(security.new_actor(user), security.new_scope(policies)))
    tokens:close()
    return bearer
end

local function post_json(user, path, payload, extra_policies, base_policy)
    local response = assert(client.post("http://127.0.0.1:19086/api" .. path, {
        headers = {
            Authorization = "Bearer " .. bearer_for(user, extra_policies, base_policy),
            ["Content-Type"] = "application/json",
        },
        body = json.encode(payload),
    }))
    return response.status_code, json.decode(response.body or "{}")
end

local function post_form(user, filename, content)
    local body = '--size-test\r\nContent-Disposition: form-data; name="file"; filename="' .. filename .. '"\r\n'
        .. 'Content-Type: application/rtf\r\n\r\n' .. content .. '\r\n--size-test--\r\n'
    local response = assert(client.post("http://127.0.0.1:19086/api/uploads", {
        headers = {
            Authorization = "Bearer " .. bearer_for(user),
            ["Content-Type"] = "multipart/form-data; boundary=size-test",
        },
        body = body,
    }))
    return response.status_code, json.decode(response.body or "{}")
end

local function presign_over_http(user, filename, size)
    local status, body = post_json(user, "/uploads/presigned", {
        filename = filename, size = size, content_type = "application/rtf",
    })
    test.eq(status, 200)
    return body.upload_id
end

local function define_tests()
    describe("Upload size settings", function()
        it("sets no limit of its own unless one is configured", function()
            local config, err = upload_limits.parse_config({})
            test.is_nil(err)
            test.is_nil(config.max_size)

            test.is_nil(upload_limits.parse_config({ max_size = "" }).max_size)
            test.is_nil(upload_limits.parse_config({ max_size = "   " }).max_size)
        end)

        it("reads a byte count, a decimal unit or a binary unit", function()
            local function parsed(text)
                local config, err = upload_limits.parse_config({ max_size = text })
                test.is_nil(err, text)
                return config.max_size
            end

            test.eq(parsed("1048576"), 1048576)
            test.eq(parsed("512KiB"), 512 * KiB)
            test.eq(parsed("50MiB"), 50 * MiB)
            test.eq(parsed("2 GiB"), 2 * GiB)
            test.eq(parsed("1TiB"), TiB)
            test.eq(parsed("50mib"), 50 * MiB)
            test.eq(parsed("1.5GiB"), 1536 * MiB)
            test.eq(parsed("50MB"), 50 * 1000 * 1000)
            test.eq(parsed("1GB"), 1000 * 1000 * 1000)
            test.eq(parsed("2 kb"), 2000)
            test.eq(parsed("1.5MB"), 1500 * 1000)
            test.eq(parsed("3TB"), 3 * 1000 * 1000 * 1000 * 1000)
        end)

        it("refuses a value it cannot read instead of dropping the limit", function()
            for _, text in ipairs({ "lots", "0", "-1", "1.5", "0.3KiB", "1.0001KB", "10 parsecs" }) do
                local config, err = upload_limits.parse_config({ max_size = text })
                test.is_nil(config, text)
                test.contains(err, "max_upload_size")
            end

            local _, err = upload_limits.parse_config({ max_size = "10 parsecs" })
            test.contains(err, "MB")
            test.contains(err, "MiB")
        end)

        it("reads the setting from the environment", function()
            local config, err = upload_limits.load_config()
            test.is_nil(err)
            test.is_nil(config.max_size, "the test app configures no limit")

            with_max_upload_size("1KiB", function()
                test.eq(assert(upload_limits.load_config()).max_size, 1024)
            end)
            with_max_upload_size(" 2 MiB ", function()
                test.eq(assert(upload_limits.load_config()).max_size, 2 * MiB)
            end)
        end)

        it("reports an unreadable setting with a code and keeps its value from clients", function()
            with_max_upload_size("50 parsecs", function()
                local config, err = upload_limits.load_config()
                test.is_nil(config)
                test.eq(upload_lib.error_code(err), upload_limits.LIMITS_INVALID)

                local status, payload = upload_lib.failure_response(err, "Failed")
                test.eq(status, 500)
                test.eq(payload.code, "upload_limits_invalid")
                test.is_nil(payload.details)
                test.is_nil(payload.error:find("parsecs", 1, true))
            end)
        end)
    end)

    describe("Upload size checks", function()
        it("rejects a size that is not a positive whole number", function()
            for _, size in ipairs({ "10", 0, -1, 1.5, 0 / 0 }) do
                local ok, err = upload_limits.check(size, SINGLE_PUT_MAX, {})
                test.is_nil(ok)
                test.eq(err, "Invalid file size")
            end
            local ok, err = upload_limits.check(nil, SINGLE_PUT_MAX, {})
            test.is_nil(ok)
            test.eq(err, "Invalid file size")
        end)

        it("allows up to what the storage takes when nothing is configured", function()
            test.eq(upload_limits.check(SINGLE_PUT_MAX, SINGLE_PUT_MAX, {}), true)

            local ok, err = upload_limits.check(SINGLE_PUT_MAX + 1, SINGLE_PUT_MAX, {})
            test.is_nil(ok)
            test.eq(upload_lib.error_code(err), upload_limits.FILE_TOO_LARGE)
            test.eq(err:kind(), errors.INVALID)
            test.eq(err:retryable(), false)
            test.eq(err:details().max_size, SINGLE_PUT_MAX)
            test.eq(err:details().size, SINGLE_PUT_MAX + 1)
        end)

        it("applies the configured max where it is the lower limit", function()
            test.eq(upload_limits.check(1024, SINGLE_PUT_MAX, { max_size = 1024 }), true)

            local _, lowered = upload_limits.check(2048, SINGLE_PUT_MAX, { max_size = 1024 })
            test.eq(upload_lib.error_code(lowered), upload_limits.FILE_TOO_LARGE)
            test.eq(lowered:details().max_size, 1024)

            local _, storage_wins = upload_limits.check(6 * TiB, SINGLE_PUT_MAX, { max_size = 10 * TiB })
            test.eq(storage_wins:details().max_size, SINGLE_PUT_MAX)
        end)

        it("applies only the configured max where storage sets none", function()
            test.eq(upload_limits.check(10 * GiB, nil, {}), true)

            local _, err = upload_limits.check(2048, nil, { max_size = 1024 })
            test.eq(upload_lib.error_code(err), upload_limits.FILE_TOO_LARGE)
        end)

        it("reports sizes beyond the integer range as too large instead of failing", function()
            for _, size in ipairs({ 2 ^ 63, 2 ^ 64, 1e300 }) do
                local ok, err = upload_limits.check(size, SINGLE_PUT_MAX, {})
                test.is_nil(ok)
                test.eq(upload_lib.error_code(err), upload_limits.FILE_TOO_LARGE)
                test.contains(tostring(err), "limit")
            end

            local _, fractional = upload_limits.check_max(10.5, nil, { max_size = 5 })
            test.eq(upload_lib.error_code(fractional), upload_limits.FILE_TOO_LARGE)
        end)

        it("answers size failures with their own status and code", function()
            local _, too_large = upload_limits.check(2048, nil, { max_size = 1024 })
            local status, payload = upload_lib.failure_response(too_large, "Failed")
            test.eq(status, 413)
            test.eq(payload.success, false)
            test.eq(payload.code, "file_too_large")
            test.eq(payload.retryable, false)
            test.eq(payload.max_size, 1024)

            local mismatch_status, mismatch = upload_lib.failure_response(upload_limits.size_mismatch(10, 12), "Failed")
            test.eq(mismatch_status, 422)
            test.eq(mismatch.code, "size_mismatch")
            test.eq(mismatch.retryable, false)

            local missing_status, missing = upload_lib.failure_response(upload_limits.not_received(), "Failed")
            test.eq(missing_status, 409)
            test.eq(missing.code, "upload_not_received")
            test.eq(missing.retryable, true)

            local outage_status, outage = upload_lib.failure_response(upload_limits.storage_unavailable("down", true), "Failed")
            test.eq(outage_status, 503)
            test.eq(outage.code, "storage_unavailable")
            test.eq(outage.retryable, true)
            test.is_nil(outage.details, "the storage error stays in the log")

            local _, final = upload_lib.failure_response(upload_limits.storage_unavailable("down", false), "Failed")
            test.eq(final.retryable, false)
        end)
    end)

    describe("Presigned upload size", function()
        it("refuses a declared size over one PUT before touching storage", function()
            local open, calls = fake_storage({})
            local _, err = upload_lib.generate_presigned_url(
                "presign-size-user", "report.rtf", SINGLE_PUT_MAX + 1, "application/rtf", 900, {},
                { storage = open, limits = {} }
            )
            test.eq(upload_lib.error_code(err), upload_limits.FILE_TOO_LARGE)
            test.eq(err:details().max_size, SINGLE_PUT_MAX)
            test.eq(calls.opened, 0)
        end)

        it("refuses a declared size over the configured max", function()
            local open, calls = fake_storage({})
            local _, err = upload_lib.generate_presigned_url(
                "presign-size-user", "report.rtf", 2048, "application/rtf", 900, {},
                { storage = open, limits = { max_size = 1024 } }
            )
            test.eq(upload_lib.error_code(err), upload_limits.FILE_TOO_LARGE)
            test.eq(err:details().max_size, 1024)
            test.eq(calls.opened, 0)
            test.eq(#assert(upload_repo.list_by_user("presign-size-user")), 0)
        end)

        it("refuses a size that is not a whole number of bytes", function()
            local open, calls = fake_storage({})
            local _, err = upload_lib.generate_presigned_url(
                "presign-size-user", "report.rtf", 1.5, "application/rtf", 900, {},
                { storage = open, limits = {} }
            )
            test.eq(err, "Invalid file size")
            test.eq(calls.opened, 0)
        end)

        it("refuses to presign while the configured max cannot be read", function()
            local open, calls = fake_storage({})
            with_max_upload_size("50 parsecs", function()
                local _, err = upload_lib.generate_presigned_url(
                    "presign-size-user", "report.rtf", 1234, "application/rtf", 900, {}, { storage = open }
                )
                test.eq(upload_lib.error_code(err), upload_limits.LIMITS_INVALID)
            end)
            test.eq(calls.opened, 0)
        end)

        it("asks storage to sign the declared size", function()
            local open, calls = fake_storage({})
            local presigned, err = upload_lib.generate_presigned_url(
                "presign-size-user", "report.rtf", 1234, "application/rtf", 900, {},
                { storage = open, limits = {} }
            )
            test.is_nil(err)
            test.eq(#calls.presigned, 1)
            test.eq(calls.presigned[1].options.content_length, 1234)
            upload_repo.delete(presigned.upload_id)
        end)

        it("issues a URL that S3 only accepts for the declared size", function()
            local presigned, err = upload_lib.generate_presigned_url(
                "presign-size-user", "report.rtf", 1234, "application/rtf", 900, {},
                { limits = {} }
            )
            test.is_nil(err)

            local signed = presigned.url:match("[?&]X%-Amz%-SignedHeaders=([^&]+)")
            test.not_nil(signed, presigned.url)
            signed = signed:gsub("%%3[Bb]", ";")
            test.not_nil(signed:find("content-length", 1, true), signed)

            local record = assert(upload_repo.get(presigned.upload_id))
            test.eq(record.status, "pending")
            test.eq(record.size, 1234)
            upload_repo.delete(presigned.upload_id)
        end)
    end)

    describe("Presigned upload completion", function()
        it("accepts the upload when storage holds exactly the declared size", function()
            local id, key = pending_upload("complete-size-user", 1234)
            local open, calls = fake_storage({ [key] = { size = 1234 } })
            local published, publish = recorder()

            local upload, err = upload_lib.complete_presigned_url(
                "complete-size-user", id, nil, nil, { storage = open, limits = {}, publish = publish }
            )
            test.is_nil(err)
            test.eq(upload.status, "uploaded")
            test.eq(upload.size, 1234)
            test.eq(calls.head[1], key)
            test.eq(#calls.deleted, 0)
            test.eq(calls.released, calls.opened)
            test.eq(published[1], id)
            upload_repo.delete(id)
        end)

        it("keeps the upload pending until its bytes arrive", function()
            local id = pending_upload("complete-size-user", 1234)
            local open, calls = fake_storage({})
            local published, publish = recorder()

            local _, err = upload_lib.complete_presigned_url(
                "complete-size-user", id, nil, nil, { storage = open, limits = {}, publish = publish }
            )
            test.eq(upload_lib.error_code(err), upload_limits.NOT_RECEIVED)
            test.eq(status_of(id), "pending")
            test.eq(#calls.deleted, 0)
            test.eq(#published, 0)
            upload_repo.delete(id)
        end)

        it("discards bytes larger than the declared size", function()
            local id, key = pending_upload("complete-size-user", 1234)
            local open, calls = fake_storage({ [key] = { size = 1235 } })
            local published, publish = recorder()

            local _, err = upload_lib.complete_presigned_url(
                "complete-size-user", id, nil, nil, { storage = open, limits = {}, publish = publish }
            )
            test.eq(upload_lib.error_code(err), upload_limits.SIZE_MISMATCH)
            test.eq(err:details().declared, 1234)
            test.eq(err:details().received, 1235)
            test.eq(calls.deleted[1], key)
            test.eq(calls.released, calls.opened)
            local status, row = status_of(id)
            test.eq(status, "error")
            test.contains(tostring(row.error_details), "1235")
            test.eq(#published, 0)
            upload_repo.delete(id)
        end)

        it("discards bytes smaller than the declared size", function()
            local id, key = pending_upload("complete-size-user", 1234)
            local open, calls = fake_storage({ [key] = { size = 1233 } })
            local published, publish = recorder()

            local _, err = upload_lib.complete_presigned_url(
                "complete-size-user", id, nil, nil, { storage = open, limits = {}, publish = publish }
            )
            test.eq(upload_lib.error_code(err), upload_limits.SIZE_MISMATCH)
            test.eq(calls.deleted[1], key)
            test.eq(status_of(id), "error")
            test.eq(#published, 0)
            upload_repo.delete(id)
        end)

        it("discards bytes over a max lowered after the URL was issued", function()
            local id, key = pending_upload("complete-size-user", 2048)
            local open, calls = fake_storage({ [key] = { size = 2048 } })
            local published, publish = recorder()

            local _, err = upload_lib.complete_presigned_url(
                "complete-size-user", id, nil, nil, { storage = open, limits = { max_size = 1024 }, publish = publish }
            )
            test.eq(upload_lib.error_code(err), upload_limits.FILE_TOO_LARGE)
            test.eq(calls.deleted[1], key)
            test.eq(status_of(id), "error")
            test.eq(#published, 0)
            upload_repo.delete(id)
        end)

        it("leaves the upload pending when storage cannot answer", function()
            local id, key = pending_upload("complete-size-user", 1234)
            local outage = errors.new({ message = "storage unavailable", kind = errors.UNAVAILABLE, retryable = true })
            local open, calls = fake_storage({ [key] = { error = outage } })
            local published, publish = recorder()

            local _, err = upload_lib.complete_presigned_url(
                "complete-size-user", id, nil, nil, { storage = open, limits = {}, publish = publish }
            )
            test.eq(upload_lib.error_code(err), upload_limits.STORAGE_UNAVAILABLE)
            test.eq(err:retryable(), true)
            test.eq(status_of(id), "pending")
            test.eq(#calls.deleted, 0)
            test.eq(calls.released, calls.opened)
            test.eq(#published, 0)
            upload_repo.delete(id)
        end)

        it("does not ask the client to retry when storage refuses access", function()
            local id, key = pending_upload("complete-size-user", 1234)
            local refusal = errors.new({ message = "access denied", kind = errors.PERMISSION_DENIED, retryable = false })
            local open, calls = fake_storage({ [key] = { error = refusal } })
            local published, publish = recorder()

            local _, err = upload_lib.complete_presigned_url(
                "complete-size-user", id, nil, nil, { storage = open, limits = {}, publish = publish }
            )
            test.eq(upload_lib.error_code(err), upload_limits.STORAGE_UNAVAILABLE)
            test.eq(err:retryable(), false)
            test.eq(status_of(id), "pending")
            test.eq(#calls.deleted, 0)
            test.eq(#published, 0)
            upload_repo.delete(id)
        end)

        it("takes an empty object storage reports for a mismatch", function()
            local id, key = pending_upload("complete-size-user", 1234)
            local open, calls = fake_storage({ [key] = { size = 0, headers = { ["content-length"] = "0" } } })
            local published, publish = recorder()

            local _, err = upload_lib.complete_presigned_url(
                "complete-size-user", id, nil, nil, { storage = open, limits = {}, publish = publish }
            )
            test.eq(upload_lib.error_code(err), upload_limits.SIZE_MISMATCH)
            test.eq(err:details().received, 0)
            test.eq(calls.deleted[1], key)
            test.eq(status_of(id), "error")
            test.eq(#published, 0)
            upload_repo.delete(id)
        end)

        it("does not take a size storage did not report for a mismatch", function()
            for _, object in ipairs({ { size = 0 }, {} }) do
                local id, key = pending_upload("complete-size-user", 1234)
                local open, calls = fake_storage({ [key] = object })
                local published, publish = recorder()

                local _, err = upload_lib.complete_presigned_url(
                    "complete-size-user", id, nil, nil, { storage = open, limits = {}, publish = publish }
                )
                test.eq(upload_lib.error_code(err), upload_limits.NOT_RECEIVED)
                test.eq(status_of(id), "pending")
                test.eq(#calls.deleted, 0)
                test.eq(#published, 0)
                upload_repo.delete(id)
            end
        end)

        it("still compares the size while the configured max cannot be read", function()
            with_max_upload_size("50 parsecs", function()
                local id, key = pending_upload("complete-size-user", 1234)
                local open = fake_storage({ [key] = { size = 1234 } })
                local _, publish = recorder()
                local upload, err = upload_lib.complete_presigned_url(
                    "complete-size-user", id, nil, nil, { storage = open, publish = publish }
                )
                test.is_nil(err)
                test.eq(upload.status, "uploaded")
                upload_repo.delete(id)

                local other, other_key = pending_upload("complete-size-user", 1234)
                local other_open, other_calls = fake_storage({ [other_key] = { size = 999 } })
                local _, mismatch = upload_lib.complete_presigned_url(
                    "complete-size-user", other, nil, nil, { storage = other_open, publish = publish }
                )
                test.eq(upload_lib.error_code(mismatch), upload_limits.SIZE_MISMATCH)
                test.eq(other_calls.deleted[1], other_key)
                upload_repo.delete(other)
            end)
        end)

        it("does not look at storage for an upload already completed", function()
            local id = pending_upload("complete-size-user", 1234)
            assert(upload_repo.update_status(id, "uploaded"))
            local open, calls = fake_storage({})
            local _, publish = recorder()

            local upload, err = upload_lib.complete_presigned_url(
                "complete-size-user", id, nil, nil, { storage = open, limits = {}, publish = publish }
            )
            test.is_nil(err)
            test.eq(upload.status, "uploaded")
            test.eq(calls.opened, 0)
            upload_repo.delete(id)
        end)

        it("reports someone else's upload as before, without looking at storage", function()
            local id = pending_upload("complete-size-owner", 1234)
            local open, calls = fake_storage({})
            local _, publish = recorder()

            local _, err = upload_lib.complete_presigned_url(
                "complete-size-intruder", id, nil, nil, { storage = open, limits = {}, publish = publish }
            )
            test.eq(err, "Failed to update upload record: Access denied: upload belongs to another user")
            test.eq(calls.opened, 0)
            test.eq(status_of(id), "pending")
            upload_repo.delete(id)
        end)

        it("keeps an upload whose bytes were rejected out of the queue", function()
            local id, key = pending_upload("complete-size-user", 1234)
            local open = fake_storage({ [key] = { size = 1235 } })
            local published, publish = recorder()
            upload_lib.complete_presigned_url(
                "complete-size-user", id, nil, nil, { storage = open, limits = {}, publish = publish }
            )

            local _, row = status_of(id)
            test.eq(row.metadata.__size_rejected, "size_mismatch")

            local queued, queue_err = upload_lib.requeue(id, { publish = publish })
            test.is_nil(queued)
            test.contains(queue_err, "rejected")
            local forced, forced_err = upload_lib.requeue(id, { force = true, publish = publish })
            test.is_nil(forced)
            test.contains(forced_err, "rejected")
            test.eq(status_of(id), "error")
            test.eq(#published, 0)
            upload_repo.delete(id)
        end)
    end)

    describe("Multipart upload size", function()
        it("refuses a declared size over the configured max before touching storage", function()
            local open, calls = fake_storage({})
            local _, err = upload_lib.create_multipart_upload(
                "multipart-size-user", "huge.rtf", 2048, "application/rtf", {},
                { storage = open, limits = { max_size = 1024 } }
            )
            test.eq(upload_lib.error_code(err), upload_limits.FILE_TOO_LARGE)
            test.eq(calls.opened, 0)
        end)

        it("refuses a declared size multipart cannot assemble", function()
            local open, calls = fake_storage({})
            local _, err = upload_lib.create_multipart_upload(
                "multipart-size-user", "huge.rtf", MULTIPART_MAX + 1, "application/rtf", {},
                { storage = open, limits = {} }
            )
            test.eq(upload_lib.error_code(err), upload_limits.FILE_TOO_LARGE)
            test.eq(err:details().max_size, MULTIPART_MAX)
            test.eq(calls.opened, 0)
        end)

        it("refuses a size that is not a whole number of bytes", function()
            local _, err = upload_lib.create_multipart_upload(
                "multipart-size-user", "huge.rtf", 10.5, "application/rtf", {}, { limits = {} }
            )
            test.eq(err, "Invalid file size")
        end)

        it("discards an assembled object over the configured max", function()
            local id, key = multipart_upload("multipart-size-user", 1000)
            local open, calls = fake_storage({ [key] = { size = 4096 } })
            local published, publish = recorder()

            local _, err = upload_lib.complete_multipart_upload(
                "multipart-size-user", id, { { part_number = 1, etag = "e" } }, nil,
                { storage = open, limits = { max_size = 2048 }, publish = publish }
            )
            test.eq(upload_lib.error_code(err), upload_limits.FILE_TOO_LARGE)
            test.eq(calls.completed[1], key)
            test.eq(calls.deleted[1], key)
            test.eq(calls.released, calls.opened)
            test.eq(status_of(id), "error")
            test.eq(#published, 0)
            upload_repo.delete(id)
        end)

        it("records the assembled size when it is within the limit", function()
            local id, key = multipart_upload("multipart-size-user", 1000)
            local open, calls = fake_storage({ [key] = { size = 1500 } })
            local published, publish = recorder()

            local upload, err = upload_lib.complete_multipart_upload(
                "multipart-size-user", id, { { part_number = 1, etag = "e" } }, nil,
                { storage = open, limits = { max_size = 2048 }, publish = publish }
            )
            test.is_nil(err)
            test.eq(upload.size, 1500)
            local _, row = status_of(id)
            test.eq(row.size, 1500)
            test.eq(#calls.deleted, 0)
            test.eq(published[1], id)
            upload_repo.delete(id)
        end)

        it("looks at the assembled size again when the first look fails", function()
            local id, key = multipart_upload("multipart-size-user", 1000)
            local open, calls = fake_storage({ [key] = { size = 1500, fail_heads = 1 } })
            local _, publish = recorder()

            local upload, err = upload_lib.complete_multipart_upload(
                "multipart-size-user", id, { { part_number = 1, etag = "e" } }, nil,
                { storage = open, limits = { max_size = 2048 }, publish = publish }
            )
            test.is_nil(err)
            test.eq(upload.size, 1500)
            test.eq(#calls.head, 2)
            upload_repo.delete(id)
        end)

        it("fails closed when a max is set and the assembled size cannot be read", function()
            local id, key = multipart_upload("multipart-size-user", 1000)
            local open, calls = fake_storage({ [key] = { size = 1500, fail_heads = 2 } })
            local published, publish = recorder()

            local _, err = upload_lib.complete_multipart_upload(
                "multipart-size-user", id, { { part_number = 1, etag = "e" } }, nil,
                { storage = open, limits = { max_size = 2048 }, publish = publish }
            )
            test.eq(upload_lib.error_code(err), upload_limits.STORAGE_UNAVAILABLE)
            test.eq(err:retryable(), false)
            test.eq(calls.deleted[1], key)
            test.eq(status_of(id), "error")
            test.eq(#published, 0)
            upload_repo.delete(id)
        end)

        it("keeps the declared size when no max is set and the assembled size cannot be read", function()
            local id, key = multipart_upload("multipart-size-user", 1000)
            local open, calls = fake_storage({ [key] = { size = 1500, fail_heads = 2 } })
            local published, publish = recorder()

            local upload, err = upload_lib.complete_multipart_upload(
                "multipart-size-user", id, { { part_number = 1, etag = "e" } }, nil,
                { storage = open, limits = {}, publish = publish }
            )
            test.is_nil(err)
            test.eq(upload.size, 1000)
            test.eq(#calls.deleted, 0)
            test.eq(published[1], id)
            upload_repo.delete(id)
        end)
    end)

    describe("Direct upload size", function()
        it("refuses a file over the configured max before writing it", function()
            -- Data no storage can write: had the bytes been written before the
            -- check, this would fail as a write error, not as a size one.
            local unwritable = { not_bytes = true } :: any
            local _, err = upload_lib.upload_file(
                "direct-size-user", unwritable, "notes.rtf", 10, "application/rtf", nil, {},
                { limits = { max_size = 5 } }
            )
            test.eq(upload_lib.error_code(err), upload_limits.FILE_TOO_LARGE)
            test.eq(#assert(upload_repo.list_by_user("direct-size-user")), 0)
        end)

        it("stores a file within the configured max as before", function()
            local upload, err = upload_lib.upload_file(
                "direct-size-user", "0123456789", "notes.rtf", 10, "application/rtf", nil, {},
                { limits = { max_size = 10 } }
            )
            test.is_nil(err)
            test.eq(upload.size, 10)
            assert(upload_lib.delete_upload(upload.uuid))
        end)
    end)

    describe("Upload size over HTTP", function()
        it("answers a presign over one PUT with 413 and the limit", function()
            local status, body = post_json("http-size-user", "/uploads/presigned", {
                filename = "big.rtf", size = SINGLE_PUT_MAX + 1, content_type = "application/rtf",
            })
            test.eq(status, 413)
            test.eq(body.code, "file_too_large")
            test.eq(body.max_size, SINGLE_PUT_MAX)
        end)

        it("answers a presign over the configured max with 413", function()
            with_max_upload_size("1KiB", function()
                local status, body = post_json("http-size-user", "/uploads/presigned", {
                    filename = "report.rtf", size = 2048, content_type = "application/rtf",
                })
                test.eq(status, 413)
                test.eq(body.max_size, 1024)
            end)
        end)

        it("answers sizes beyond the integer range with 413", function()
            local status, body = post_json("http-size-user", "/uploads/presigned", {
                filename = "report.rtf", size = 1e300, content_type = "application/rtf",
            })
            test.eq(status, 413)
            test.eq(body.code, "file_too_large")

            local multipart_status = post_json("http-size-user", "/uploads/multipart", {
                filename = "report.rtf", size = 1e300, content_type = "application/rtf",
            })
            test.eq(multipart_status, 413)
        end)

        it("reads the setting through the module's policy where the caller's policies do not grant it", function()
            with_max_upload_size("1KiB", function()
                local status, body = post_json("http-scope-user", "/uploads/presigned", {
                    filename = "report.rtf", size = 2048, content_type = "application/rtf",
                }, nil, ALLOW_WITHOUT_ENV)
                test.eq(status, 413)
                test.eq(body.max_size, 1024)
            end)

            local id = presign_over_http("http-scope-user", "stored-1234.rtf", 1234)
            local status = post_json("http-scope-user", "/uploads/complete", { upload_id = id }, nil, ALLOW_WITHOUT_ENV)
            test.eq(status, 200)
            upload_repo.delete(id)
        end)

        it("applies no limit of its own where the caller's policies deny reading the setting", function()
            with_max_upload_size("1KiB", function()
                local status, body = post_json("http-scope-user", "/uploads/presigned", {
                    filename = "report.rtf", size = 2048, content_type = "application/rtf",
                }, { DENY_SIZE_LIMIT })
                test.eq(status, 200)
                upload_repo.delete(body.upload_id)
            end)
        end)

        it("answers a presign with 500 and no details while the max cannot be read", function()
            with_max_upload_size("50 parsecs", function()
                local status, body = post_json("http-config-user", "/uploads/presigned", {
                    filename = "report.rtf", size = 1234, content_type = "application/rtf",
                })
                test.eq(status, 500)
                test.eq(body.code, "upload_limits_invalid")
                test.is_nil(body.details)
            end)
        end)

        it("completes an upload whose stored bytes match the declared size", function()
            local id = presign_over_http("http-complete-user", "stored-1234.rtf", 1234)

            local status, body = post_json("http-complete-user", "/uploads/complete", { upload_id = id })
            test.eq(status, 200)
            test.eq(body.size, 1234)
            test.is_true(status_of(id) ~= "pending")
            upload_repo.delete(id)
        end)

        it("still completes a matching upload while the max cannot be read", function()
            local id = presign_over_http("http-complete-user", "stored-1234.rtf", 1234)
            with_max_upload_size("50 parsecs", function()
                local status = post_json("http-complete-user", "/uploads/complete", { upload_id = id })
                test.eq(status, 200)
            end)
            upload_repo.delete(id)
        end)

        it("answers complete with 409 while the bytes have not arrived", function()
            local id = presign_over_http("http-complete-user", "missing.rtf", 1234)

            local status, body = post_json("http-complete-user", "/uploads/complete", { upload_id = id })
            test.eq(status, 409)
            test.eq(body.code, "upload_not_received")
            test.eq(body.retryable, true)
            test.eq(status_of(id), "pending")
            upload_repo.delete(id)
        end)

        it("answers complete with 422 and deletes the bytes when storage holds a different size", function()
            local id = presign_over_http("http-complete-user", "stored-1235.rtf", 1234)
            local _, row = status_of(id)

            local status, body = post_json("http-complete-user", "/uploads/complete", { upload_id = id })
            test.eq(status, 422)
            test.eq(body.code, "size_mismatch")
            test.eq(status_of(id), "error")
            test.is_true(deleted_by_fake_s3(row.storage_path))
            upload_repo.delete(id)
        end)

        it("answers complete with 503, not to be retried, when storage refuses access", function()
            local id = presign_over_http("http-complete-user", "denied-1234.rtf", 1234)

            local status, body = post_json("http-complete-user", "/uploads/complete", { upload_id = id })
            test.eq(status, 503)
            test.eq(body.code, "storage_unavailable")
            test.eq(body.retryable, false)
            test.is_nil(body.details)
            test.eq(status_of(id), "pending")
            upload_repo.delete(id)
        end)

        it("answers complete with 422 when storage holds an empty object", function()
            local id = presign_over_http("http-complete-user", "stored-0.rtf", 1234)

            local status, body = post_json("http-complete-user", "/uploads/complete", { upload_id = id })
            test.eq(status, 422)
            test.eq(body.code, "size_mismatch")
            test.eq(status_of(id), "error")
            upload_repo.delete(id)
        end)

        it("answers a multipart complete over the max with 413 and deletes the object", function()
            local id, key = multipart_upload("http-multipart-user", 1000, "stored-4096.rtf")
            with_max_upload_size("1KiB", function()
                local status, body = post_json("http-multipart-user", "/uploads/multipart/complete", {
                    upload_id = id, parts = { { part_number = 1, etag = "e" } },
                })
                test.eq(status, 413)
                test.eq(body.code, "file_too_large")
            end)
            test.eq(status_of(id), "error")
            test.is_true(deleted_by_fake_s3(key))
            upload_repo.delete(id)
        end)

        it("answers a form upload over the max with 413", function()
            with_max_upload_size("10", function()
                local status, body = post_form("http-form-size-user", "sample.rtf", "test document")
                test.eq(status, 413)
                test.eq(body.code, "file_too_large")
                test.eq(body.max_size, 10)
            end)
            test.eq(#assert(upload_repo.list_by_user("http-form-size-user")), 0)
        end)

        it("answers a fractional size with 400", function()
            local status = post_json("http-size-user", "/uploads/presigned", {
                filename = "report.rtf", size = 1.5, content_type = "application/rtf",
            })
            test.eq(status, 400)

            local multipart_status = post_json("http-size-user", "/uploads/multipart", {
                filename = "report.rtf", size = 1.5, content_type = "application/rtf",
            })
            test.eq(multipart_status, 400)
            test.eq(#assert(upload_repo.list_by_user("http-size-user")), 0)
        end)
    end)
end

local run_cases = test.run_cases(define_tests)

local function run(options: any): any
    return run_cases(options)
end

return { run = run }
