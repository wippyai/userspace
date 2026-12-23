local M = {}
M.__index = M

function M.new()
    return setmetatable({
        system_messages = {},
        user_messages = {},
        assistant_messages = {},
    }, M)
end

function M:add_system(text)
    table.insert(self.system_messages, text)
    return self
end

function M:add_user(text)
    table.insert(self.user_messages, text)
    return self
end

function M:add_assistant(text)
    table.insert(self.assistant_messages, text)
    return self
end

return M
