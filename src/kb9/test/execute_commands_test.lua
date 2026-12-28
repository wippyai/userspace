local funcs = require("funcs")
local sql = require("sql")
local uuid = require("uuid")
local store = require("store")
local test = require("test")

local EXECUTE_COMMANDS = "userspace.kb9.binding:execute_commands_func"

local function create_kb()
    local component_id = uuid.v7()
    local _, err = store(component_id):component():create({
        embedding_model = "not-called-here",
        embed_contract = { binding_id = "userspace.kb9.embed.basic:basic_embedder" },
        query_contract = { binding_id = "userspace.kb9.query.basic:basic_vector" },
    }):execute()
    if err then error(err) end
    return component_id
end

-- The kb9 contract passes component_id through the call context.
local function execute(component_id, commands)
    return funcs.new():with_context({ component_id = component_id }):call(EXECUTE_COMMANDS, { commands = commands })
end

local function find_node(id)
    local db, err = sql.get("app:db")
    if err then error(err) end
    local rows, query_err = db:query("SELECT value, content FROM kb_nodes WHERE id = ?", { id })
    db:release()
    if query_err then error(query_err) end
    return rows[1]
end

-- The process acknowledges a command even when the write behind it failed, so
-- the tests look into the table and do not stop at the reported success.
local function assert_executed(count, result, err)
    test.is_nil(err)
    test.is_nil(result.error)
    test.is_true(result.success)
    test.eq(result.ops_executed, count)
end

local function define_tests()
    describe("kb9 execute_commands", function()
        it("creates, updates and deletes nodes", function()
            local component_id = create_kb()
            local first, second, third = uuid.v7(), uuid.v7(), uuid.v7()

            assert_executed(3, execute(component_id, {
                { type = "CREATE_NODE", payload = { id = first, node_type = "document", value = "old name", content = "First" } },
                { type = "CREATE_NODE", payload = { id = second, node_type = "document", content = "Second" } },
                { type = "CREATE_NODE", payload = { id = third, node_type = "document", content = "Third" } },
            }))
            test.eq(find_node(first).value, "old name")
            test.not_nil(find_node(second))
            test.not_nil(find_node(third))

            assert_executed(1, execute(component_id, {
                { type = "UPDATE_NODE", payload = { id = first, value = "new name" } },
            }))
            test.eq(find_node(first).value, "new name")
            test.eq(find_node(first).content, "First")

            assert_executed(1, execute(component_id, {
                { type = "DELETE_NODE", payload = { id = first } },
            }))
            test.is_nil(find_node(first))
            test.not_nil(find_node(second))

            assert_executed(1, execute(component_id, {
                { type = "DELETE_NODES", payload = { ids = { second, third } } },
            }))
            test.is_nil(find_node(second))
            test.is_nil(find_node(third))
        end)

        it("refuses command types that have no handler", function()
            for _, command_type in ipairs({ "CREATE_EDGE", "UPDATE_EDGE", "DELETE_EDGE", "DELETE_EDGES", "NO_SUCH_COMMAND" }) do
                local result, err = execute(uuid.v7(), { { type = command_type, payload = {} } })
                test.is_nil(err, command_type .. " must be refused, not raise")
                test.is_false(result.success)
                test.eq(result.error.code, "UNKNOWN_COMMAND_TYPE")
            end
        end)
    end)
end

return { run = test.run_cases(define_tests) }
