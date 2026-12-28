local uuid = require("uuid")

local function handle(request)
    return {
        success = true,
        ops = {
            {
                type = "CREATE_NODE",
                payload = {
                    id = uuid.v7(),
                    node_type = "document",
                    value = "made by the stub embedder",
                    content = request.content,
                },
            },
        },
    }
end

return { handle = handle }
