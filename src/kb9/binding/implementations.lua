local contract = require("contract")

local EMBED_CONTRACT = "userspace.kb9:kb9_embed_contract"
local QUERY_CONTRACT = "userspace.kb9:kb9_query_contract"

-- The runtime opens any binding under any contract, so a base would accept a
-- wrong one and fail later. A base set as its own search would call itself
-- without end.
local function check(contract_id, binding_id, component_id)
    if type(binding_id) ~= "string" or binding_id == "" then
        return false, "binding_id is required"
    end

    local definition, contract_err = contract.get(contract_id)
    if contract_err then
        return false, tostring(contract_err)
    end

    local instance, open_err = definition:open(binding_id, { component_id = component_id })
    if open_err then
        return false, tostring(open_err)
    end

    if not contract.is(instance, contract_id) then
        return false, binding_id .. " does not implement " .. contract_id
    end

    return true
end

local implementations = {}

function implementations.check_embed(binding_id, component_id)
    return check(EMBED_CONTRACT, binding_id, component_id)
end

function implementations.check_query(binding_id, component_id)
    return check(QUERY_CONTRACT, binding_id, component_id)
end

return implementations
