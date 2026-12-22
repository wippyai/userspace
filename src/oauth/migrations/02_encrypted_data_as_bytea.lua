local COLUMNS = { "oauth_data_encrypted", "access_token_encrypted" }

local function column_type(db, column: string): string
    local rows, err = db:query([[
        SELECT data_type FROM information_schema.columns
        WHERE table_schema = current_schema() AND table_name = 'oauth_connections' AND column_name = $1
    ]], { column })
    if err then
        error("Failed to read the type of oauth_connections." .. column .. ": " .. tostring(err))
    end
    if #rows ~= 1 then
        error("Column oauth_connections." .. column .. " is missing")
    end
    return tostring(rows[1].data_type)
end

return require("migration").define(function()
    migration("Store encrypted OAuth data as binary data", function()
        database("postgres", function()
            up(function(db)
                for _, column in ipairs(COLUMNS) do
                    if column_type(db, column) ~= "bytea" then
                        -- convert_to keeps the stored bytes as they are, backslashes included.
                        local _, err = db:execute("ALTER TABLE oauth_connections ALTER COLUMN " .. column
                            .. " TYPE BYTEA USING convert_to(" .. column .. ", 'UTF8')")
                        if err then
                            error("Failed to convert oauth_connections." .. column .. ": " .. tostring(err))
                        end
                    end
                end
            end)

            -- BYTEA stays in place: only it can hold every stored value, and the
            -- previous release reads and writes it with the same statements.
            down(function(_db) end)
        end)

        database("sqlite", function()
            -- A SQLite TEXT column stores the bytes of any value.
            up(function(_db) end)
            down(function(_db) end)
        end)
    end)
end)
