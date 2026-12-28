local funcs = require("funcs")
local uuid = require("uuid")
local llm = require("llm")
local store = require("store")
local test = require("test")

local ADAPTIVE_SEARCH = "userspace.kb9.query.adaptive:query_func"
local MODEL = "test-embedding"

-- A document with a summary and one chunk, both found by the test query.
local function add_document(ops, summary, chunk)
    local document_id, summary_id, chunk_id = uuid.v7(), uuid.v7(), uuid.v7()
    local nodes = {
        { id = document_id, node_type = "document", content = summary .. chunk },
        { id = summary_id, parent_id = document_id, node_type = "summary", content = summary },
        { id = chunk_id, parent_id = document_id, node_type = "chunk", content = chunk },
    }
    for _, node in ipairs(nodes) do
        table.insert(ops, { type = "CREATE_NODE", payload = node })
    end
    for _, node_id in ipairs({ summary_id, chunk_id }) do
        table.insert(ops, {
            type = "UPSERT_EMBEDDING",
            payload = { node_id = node_id, embedding = llm.vector(1), model_name = MODEL },
        })
    end
    return summary_id, chunk_id
end

local function search(component_id, options)
    options.analysis_model = "test-model"
    return funcs.new():with_context({ component_id = component_id }):call(ADAPTIVE_SEARCH, {
        query = "When does it renew?",
        input_vector = llm.vector(1),
        embedding_model = MODEL,
        limit = 10,
        options = options,
    })
end

local function ids(items)
    local set = {}
    for _, item in ipairs(items) do
        set[item.id] = true
    end
    return set
end

local function define_tests()
    describe("kb9 adaptive search", function()
        local component_id = uuid.v7()
        local summary, chunk, other_summary, other_chunk

        before_all(function()
            local ops = {}
            summary, chunk = add_document(ops, "On renewal.", "The agreement renews every twelve months.")
            other_summary, other_chunk = add_document(ops, "On payment.", "Invoices are due in thirty days.")

            local _, err = store.new_batch(component_id)
                :component():create({ embedding_model = MODEL })
                :ops(ops)
                :execute()
            if err then error(err) end
        end)

        it("searches only the documents the model finds relevant", function()
            local result, err = search(component_id, {})
            test.is_nil(err)
            test.is_true(result.success)
            test.eq(result.count, 2)

            local found = ids(result.items)
            test.is_true(found[summary])
            test.is_true(found[chunk])
            test.is_nil(found[other_summary])
            test.is_nil(found[other_chunk])
        end)

        it("orders the results by the scores of the model", function()
            local result, err = search(component_id, { enable_reranking = true })
            test.is_nil(err)
            test.is_true(result.success)
            test.eq(result.items[1].id, chunk)
            test.eq(result.items[2].id, summary)
        end)
    end)
end

return { run = test.run_cases(define_tests) }
