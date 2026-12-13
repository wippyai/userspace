local test = require("test")
local client = require("http_client")
local security = require("security")
local fs = require("fs")
local json = require("json")
local upload_lib = require("upload_lib")
local upload_tokens = require("upload_tokens")

local FILE_DATA = "test document"

local function post_form(user, scope, fields)
    local store = assert(security.token_store("app:upload_tokens_store"))
    local bearer = assert(store:create(security.new_actor(user), scope))
    store:close()

    local body = {}
    for _, field in ipairs(fields) do
        body[#body + 1] = '--upload-test\r\nContent-Disposition: form-data; name="' ..
            field[1] .. '"\r\n\r\n' .. field[2] .. '\r\n'
    end
    body[#body + 1] = '--upload-test\r\nContent-Disposition: form-data; name="file"; filename="sample.rtf"\r\n' ..
        'Content-Type: application/rtf\r\n\r\n' .. FILE_DATA .. '\r\n--upload-test--\r\n'
    return assert(client.post("http://127.0.0.1:19086/api/uploads", {
        headers = {
            Authorization = "Bearer " .. bearer,
            ["Content-Type"] = "multipart/form-data; boundary=upload-test",
        },
        body = table.concat(body),
    }))
end

local function callback_token()
    return assert(upload_tokens.pack({
        function_id = "app:record_upload_callback",
        actor_id = "upload-callback-actor",
        actor_scope = "app:upload_callback_test",
        announce_uploaded = true,
    }))
end

local function upload(user, fields, key_denied: boolean?)
    local policies = { assert(security.policy("app:upload_test_allow")) }
    if key_denied then
        policies[#policies + 1] = assert(security.policy("app:upload_test_deny_key"))
    end
    local response = post_form(user, security.new_scope(policies), fields)
    local rows = assert(upload_lib.list_by_user(user))
    test.eq(#rows, 1)
    local stored = rows[1]
    local volume = assert(fs.get(stored.storage_id))
    test.eq(volume:readfile(stored.storage_path), FILE_DATA)
    assert(upload_lib.delete_upload(stored.uuid))

    test.eq(response.status_code, 200)
    test.eq(assert(json.decode(response.body)).uuid, stored.uuid)
    return stored.metadata
end

local function define_tests()
    describe("Direct upload form", function()
        it("keeps metadata and invokes the signed callback for single fields", function()
            local metadata = upload("form-owner", {
                {"metadata", '{"1":"first","nested":["a","b"]}'},
                {"upload_token", callback_token()}, {"storage_type", "app:uploads"},
            })
            test.eq(metadata["1"], "first")
            test.eq(metadata.nested[2], "b")
            test.eq(metadata.callback_actor, "upload-callback-actor")
            test.eq(metadata.callback_status, "uploaded")
        end)

        it("uses the first repeated field and keeps server metadata separate", function()
            local metadata = upload("form-owner-repeated", {
                {"metadata", '{"label":"first","__pipeline_cursor":"reserved","__multipart_upload_id":"reserved"}'},
                {"metadata", '{"label":"second"}'}, {"upload_token", callback_token()}, {"upload_token", ""},
                {"storage_type", "app:uploads"}, {"storage_type", "app:unconfigured"},
            })
            test.eq(metadata.label, "first")
            test.is_nil(metadata.__pipeline_cursor)
            test.is_nil(metadata.__multipart_upload_id)
            test.eq(metadata.callback_status, "uploaded")
        end)

        it("accepts a file with all optional fields omitted", function()
            local metadata = upload("form-owner-default", {})
            test.eq(metadata.filename, "sample.rtf")
            test.is_nil(metadata.__upload_token)
        end)

        it("returns the stored file when its callback key cannot be read", function()
            local metadata = upload("form-owner-without-key", {
                {"metadata", '{"label":"saved"}'}, {"upload_token", callback_token()},
            }, true)
            test.eq(metadata.label, "saved")
            test.is_nil(metadata.callback_status)
        end)

        it("ignores a metadata array and processes the other form fields", function()
            local metadata = upload("form-owner-array", {
                {"metadata", '[null,"unused"]'}, {"upload_token", callback_token()},
            })
            test.eq(metadata.filename, "sample.rtf")
            test.is_nil(metadata[2])
            test.eq(metadata.callback_status, "uploaded")
        end)
    end)
end

local run_cases = test.run_cases(define_tests)
local function run(options: any): any
    return run_cases(options)
end

return { run = run }
