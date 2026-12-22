local M = {}

function M.search(_query, _options)
    return {
        {
            entry_id = "chunk-1",
            content = "Interest rate: Less than 1.99% introductory APR, then Prime + X%.",
            similarity = 0.9,
            meta = {
                filename = "agreement.pdf",
                page_num = 1,
                chunk_index = 0,
            },
        },
    }, nil
end

return M
