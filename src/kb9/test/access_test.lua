local funcs = require("funcs")
local http_client = require("http_client")
local json = require("json")
local security = require("security")
local uuid = require("uuid")
local test = require("test")

local API = "http://127.0.0.1:19088/api/userspace/kb/kb9"
local BASIC_EMBEDDER = "userspace.kb9.embed.basic:basic_embedder"
local BASIC_SEARCH = "userspace.kb9.query.basic:basic_vector"

-- The actor the test gateway runs as; the bases here belong to someone else.
local CALLER = "kb9-tester"
local READ = 1

local READING = {
    { "GET", "/info" },
    { "GET", "/browse" },
    { "GET", "/stats" },
    { "GET", "/operations" },
    { "GET", "/operations/none" },
    { "POST", "/query", { query = "renewal" } },
}

local WRITING = {
    { "PUT", "/config", { query_contract = { binding_id = BASIC_SEARCH } } },
    { "POST", "/embed_content", { content = "The agreement renews." } },
    { "POST", "/upload", { upload_uuid = "none" } },
    { "DELETE", "/node/none" },
}

local function send(component_id, endpoint)
    local response, err = http_client.request(endpoint[1], API .. "/" .. component_id .. endpoint[2], {
        headers = { ["Content-Type"] = "application/json" },
        body = endpoint[3] and json.encode(endpoint[3]) or nil,
    })
    if err then error(err) end
    local body = json.decode(assert(response.body))
    return response.status_code, body, endpoint[1] .. " " .. endpoint[2]
end

local function call_as_owner(id, request)
    local result, err = funcs.new()
        :with_actor(security.new_actor("kb9-owner"))
        :with_scope(security.named_scope("wippy.security:process"))
        :call(id, request)
    if err then error(err) end
    test.is_true(result.success)
    return result
end

local function create_base_of_the_owner()
    return call_as_owner("userspace.kb9.binding:create_kb9_func", {
        name = "Someone else's",
        embedding_model = "test-embedding",
        config = {
            embed_contract = { binding_id = BASIC_EMBEDDER },
            query_contract = { binding_id = BASIC_SEARCH },
        },
    }).component_id
end

local function define_tests()
    describe("access to a kb9 base", function()
        it("answers 404 when the base does not exist or is not shared", function()
            for _, component_id in ipairs({ uuid.v7(), create_base_of_the_owner() }) do
                for _, endpoints in ipairs({ READING, WRITING }) do
                    for _, endpoint in ipairs(endpoints) do
                        local status, body, name = send(component_id, endpoint)
                        test.eq(status, 404, name)
                        test.eq(body.error, "Component not found or access denied", name)
                    end
                end
            end
        end)

        it("answers 403 to a change by someone who may only read", function()
            local component_id = create_base_of_the_owner()
            call_as_owner("userspace.component.binding:update_component_func", {
                component_id = component_id,
                commands = {
                    { type = "GRANT_ACCESS", payload = { user_id = CALLER, access_mask = READ } },
                },
            })
            test.eq(send(component_id, { "GET", "/browse" }), 200)

            for _, endpoint in ipairs(WRITING) do
                local status, body, name = send(component_id, endpoint)
                test.eq(status, 403, name)
                test.eq(body.error, "insufficient access to component", name)
            end
        end)
    end)
end

return { run = test.run_cases(define_tests) }
