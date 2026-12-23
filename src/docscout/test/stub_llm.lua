local M = {}

local last_query_prompt = nil

function M.structured_output(_schema, prompt_text, _options)
    last_query_prompt = prompt_text
    return {
        result = {
            queries = { "synthetic query" },
        },
        tokens = {
            prompt_tokens = 1,
            completion_tokens = 1,
            total_tokens = 2,
            thinking_tokens = 0,
        },
    }, nil
end

function M.generate(prompt_builder, _options)
    return {
        result = {
            query_prompt = last_query_prompt,
            system_messages = prompt_builder.system_messages,
            user_messages = prompt_builder.user_messages,
        },
        tokens = {
            prompt_tokens = 2,
            completion_tokens = 3,
            total_tokens = 5,
            thinking_tokens = 0,
        },
    }, nil
end

return M
