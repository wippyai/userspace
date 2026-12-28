local contract = require("contract")
local funcs = require("funcs")
local http_client = require("http_client")
local json = require("json")
local security = require("security")
local store = require("store")
local test = require("test")

local API = "http://127.0.0.1:19088/api/userspace/kb/kb9"
local BASIC_EMBEDDER = "userspace.kb9.embed.basic:basic_embedder"
local BASIC_SEARCH = "userspace.kb9.query.basic:basic_vector"
local ADAPTIVE_SEARCH = "userspace.kb9.query.adaptive:adaptive_search"
local STUB_EMBEDDER = "app:stub_embedder"
local BASE_ITSELF = "userspace.kb9.binding:kb9_component"

local function send(method, path, body)
    local response, err = http_client.request(method, API .. path, {
        headers = { ["Content-Type"] = "application/json" },
        body = body and json.encode(body) or nil,
    })
    if err then error(err) end
    return response.status_code, json.decode(assert(response.body))
end

local function create_kb()
    local status, body = send("POST", "/create", {
        name = "Settings",
        embedding_model = "test-embedding",
        config = {
            embed_contract = { binding_id = BASIC_EMBEDDER },
            query_contract = { binding_id = BASIC_SEARCH },
        },
    })
    test.eq(status, 200)
    return body.component_id
end

local function stored_config(component_id)
    local component, err = store.get_component(component_id)
    if err then error(err) end
    return json.decode(component.config)
end

-- The same actor the test gateway runs as, so it owns the bases created above.
local function as_owner()
    return funcs.new()
        :with_actor(security.new_actor("kb9-tester"))
        :with_scope(security.named_scope("wippy.security:process"))
end

local function define_tests()
    describe("kb9 settings", function()
        it("changes the search of an existing base over HTTP", function()
            local component_id = create_kb()

            local status, body = send("PUT", "/" .. component_id .. "/config", {
                query_contract = { binding_id = ADAPTIVE_SEARCH, options = { analysis_model = "test-model" } },
            })
            test.eq(status, 200)
            test.is_true(body.success)

            local config = stored_config(component_id)
            test.eq(config.query_contract.binding_id, ADAPTIVE_SEARCH)
            test.eq(config.query_contract.options.analysis_model, "test-model")
            test.eq(config.embed_contract.binding_id, BASIC_EMBEDDER)
            test.eq(config.embedding_model, "test-embedding")
        end)

        it("refuses options the implementation does not accept", function()
            local component_id = create_kb()

            local status, body = send("PUT", "/" .. component_id .. "/config", {
                query_contract = { binding_id = ADAPTIVE_SEARCH, options = {} },
            })
            test.eq(status, 400)
            test.contains(body.error, "analysis_model is required")
            test.eq(stored_config(component_id).query_contract.binding_id, BASIC_SEARCH)
        end)

        it("sends new documents to the new embedder", function()
            local component_id = create_kb()

            local status = send("PUT", "/" .. component_id .. "/config", {
                embed_contract = { binding_id = STUB_EMBEDDER },
            })
            test.eq(status, 200)
            status = send("POST", "/" .. component_id .. "/embed_content", {
                content = "The agreement renews every twelve months unless either party gives notice.",
            })
            test.eq(status, 200)

            local _, listing = send("GET", "/" .. component_id .. "/browse")
            test.eq(#listing.nodes, 1)
            test.eq(listing.nodes[1].value, "made by the stub embedder")
        end)

        it("refuses implementations of another contract", function()
            local component_id = create_kb()

            for _, change in ipairs({
                { query_contract = { binding_id = BASE_ITSELF } },
                { query_contract = { binding_id = BASIC_EMBEDDER } },
                { embed_contract = { binding_id = BASIC_SEARCH } },
            }) do
                local status, body = send("PUT", "/" .. component_id .. "/config", change)
                test.eq(status, 400)
                test.contains(body.error.message, "does not implement")
            end

            local result, err = as_owner():call("userspace.kb9.agents:update_kb9", {
                kb_id = component_id,
                query_implementation = BASIC_EMBEDDER,
            })
            test.is_nil(err)
            test.is_false(result.success)
            test.contains(result.error, "does not implement")

            local config = stored_config(component_id)
            test.eq(config.embed_contract.binding_id, BASIC_EMBEDDER)
            test.eq(config.query_contract.binding_id, BASIC_SEARCH)
        end)

        it("does not create a base with an implementation of another contract", function()
            for _, config in ipairs({
                { embed_contract = { binding_id = BASIC_EMBEDDER }, query_contract = { binding_id = BASE_ITSELF } },
                { embed_contract = { binding_id = BASIC_SEARCH }, query_contract = { binding_id = BASIC_SEARCH } },
            }) do
                local status, body = send("POST", "/create", {
                    name = "Wrong",
                    embedding_model = "test-embedding",
                    config = config,
                })
                test.eq(status, 400)
                test.contains(body.error.message, "does not implement")
            end
        end)

        it("lets the agent tool change the settings", function()
            local component_id = create_kb()

            local refused, refused_err = as_owner():call("userspace.kb9.agents:update_kb9", {
                kb_id = component_id,
                query_implementation = ADAPTIVE_SEARCH,
            })
            test.is_nil(refused_err)
            test.is_false(refused.success)
            test.contains(refused.error, "Missing: analysis_model")

            local result, err = as_owner():call("userspace.kb9.agents:update_kb9", {
                kb_id = component_id,
                query_implementation = ADAPTIVE_SEARCH,
                query_options = { analysis_model = "test-model" },
            })
            test.is_nil(err)
            test.is_true(result.success)
            test.eq(stored_config(component_id).query_contract.binding_id, ADAPTIVE_SEARCH)
        end)

        it("names the implementations in the component status", function()
            local component_id = create_kb()

            local definition, contract_err = contract.get("userspace.contract:component")
            test.is_nil(contract_err)
            local instance, open_err = definition:open("userspace.kb9.binding:kb9_component", { component_id = component_id })
            test.is_nil(open_err)

            local status, err = instance:get_status()
            test.is_nil(err)
            test.contains(status.description, BASIC_EMBEDDER)
            test.contains(status.description, BASIC_SEARCH)
        end)
    end)
end

return { run = test.run_cases(define_tests) }
