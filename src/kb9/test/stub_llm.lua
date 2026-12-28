local json = require("json")

local DIMENSIONS = 512

local stub = {}

-- A vector that points along one axis: equal texts are identical, others are orthogonal.
function stub.vector(axis)
    local vector = table.create(DIMENSIONS, 0)
    for i = 1, DIMENSIONS do
        vector[i] = i == axis and 1 or 0
    end
    return vector
end

function stub.embed(texts, _options)
    local result = {}
    for i = 1, #texts do
        result[i] = stub.vector(1)
    end
    return { result = result }
end

-- Answers the two questions the adaptive search asks. A document is relevant
-- when its summary mentions renewal; longer results rank higher.
function stub.structured_output(schema, prompt, _options)
    local items = json.decode(prompt:match("(%b[])"))
    if schema.properties.documents then
        local documents = {}
        for i, item in ipairs(items) do
            documents[i] = {
                document_id = item.document_id,
                relevant = item.summary:find("renewal", 1, true) ~= nil,
                search_query = "renewal terms",
                reasoning = "",
            }
        end
        return { result = { documents = documents } }
    end

    local rankings = {}
    for i, item in ipairs(items) do
        rankings[i] = { result_id = item.result_id, score = #item.content }
    end
    return { result = { rankings = rankings } }
end

return stub
