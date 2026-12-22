local crypto = require("crypto")
local funcs = require("funcs")
local sql = require("sql")
local test = require("test")
local uuid = require("uuid")
local oauth_repo = require("oauth_repo")

local MIGRATION = "userspace.oauth.migrations:02_encrypted_data_as_bytea"
local COLUMNS = { "oauth_data_encrypted", "access_token_encrypted" }
local KEY = "046e5a0594bb339ef5ddcd8c3a9b9b828ed066d53ee99138ec6da8795e38b55d"

-- AES-GCM ciphertext of {"a":1} under KEY. Its bytes are valid UTF-8 and include
-- a two-byte character and a backslash, so a PostgreSQL TEXT column accepts it.
local STORED = "c3a95c782e663d464a344f454d0209703b77d38c6a416f191146265816203a5228390a"

local function from_hex(hex: string): string
    return (hex:gsub("%x%x", function(pair) return string.char(tonumber(pair, 16) :: integer) end))
end

local function with_db(fn)
    local db, err = sql.get("app:db")
    if err then error(tostring(err)) end
    local result = fn(db)
    db:release()
    return result
end

local function execute(db, statement: string)
    local _, err = db:execute(statement)
    if err then error(statement .. ": " .. tostring(err)) end
end

local function migrate(direction: string)
    local result, err = funcs.call(MIGRATION, { database_id = "app:db", id = MIGRATION, direction = direction })
    test.is_nil(err)
    test.eq(result.failed, 0)
    test.eq(result.applied, 1)
end

local function is_postgres(): boolean
    local db, err = sql.get("app:db")
    if err then error(tostring(err)) end
    local db_type, type_err = db:type()
    db:release()
    if type_err then error(tostring(type_err)) end
    return db_type == sql.type.POSTGRES
end

local function column_types()
    return with_db(function(db)
        local types = {}
        for _, column in ipairs(COLUMNS) do
            local rows, err = db:query("SELECT data_type FROM information_schema.columns "
                .. "WHERE table_name = 'oauth_connections' AND column_name = '" .. column .. "'")
            if err then error(tostring(err)) end
            types[#types + 1] = rows[1].data_type
        end
        return table.concat(types, ",")
    end)
end

-- The schema of the release before the migration.
local function released_schema()
    migrate("down")
    if not is_postgres() then return end
    with_db(function(db)
        for _, column in ipairs(COLUMNS) do
            execute(db, "ALTER TABLE oauth_connections ALTER COLUMN " .. column
                .. " TYPE TEXT USING convert_from(" .. column .. ", 'UTF8')")
        end
    end)
end

local function insert_released_row(component_id: string)
    with_db(function(db)
        local _, err = sql.builder.insert("oauth_connections"):set_map({
            id = uuid.v4(),
            component_id = component_id,
            provider = "provider",
            connection_name = "stored earlier",
            oauth_data_encrypted = from_hex(STORED),
            access_token_encrypted = from_hex(STORED),
            created_at = "2026-01-01T00:00:00Z",
            updated_at = "2026-01-01T00:00:00Z",
        }):run_with(db):exec()
        if err then error(tostring(err)) end
    end)
end

local function define_tests()
    describe("Encrypted OAuth data storage", function()
        before_each(function()
            with_db(function(db) execute(db, "DELETE FROM oauth_connections") end)
        end)

        after_all(function()
            with_db(function(db) execute(db, "DELETE FROM oauth_connections") end)
        end)

        it("keeps a row the previous release stored readable", function()
            local component_id = uuid.v7()
            test.eq(crypto.decrypt.aes(from_hex(STORED), from_hex(KEY)), '{"a":1}')
            released_schema()
            insert_released_row(component_id)

            migrate("up")

            local token, token_err = oauth_repo.get_access_token(component_id)
            test.is_nil(token_err)
            test.eq(token.access_token, '{"a":1}')
            local connection, err = oauth_repo.get_connection(component_id)
            test.is_nil(err)
            test.eq(connection.connection_name, "stored earlier")
        end)

        it("stores and returns values of any byte content", function()
            if is_postgres() then
                test.eq(column_types(), "bytea,bytea")
            end
            for i = 1, 20 do
                local component_id = uuid.v7()
                local stored, store_err = oauth_repo.create_connection(component_id, {
                    provider = "provider",
                    connection_name = "connection",
                    tokens = { access_token = "token-" .. i, refresh_token = "refresh-" .. i },
                })
                test.is_nil(store_err)
                test.is_true(stored.success)
                local token, token_err = oauth_repo.get_access_token(component_id)
                test.is_nil(token_err)
                test.eq(token.access_token, "token-" .. i)
                local connection, err = oauth_repo.get_connection(component_id)
                test.is_nil(err)
                test.eq(connection.tokens.refresh_token, "refresh-" .. i)
            end
        end)

        it("keeps every row through down and up", function()
            local component_id = uuid.v7()
            local i = 1
            local stored, store_err = oauth_repo.create_connection(component_id, {
                provider = "provider",
                connection_name = "connection",
                tokens = { access_token = "token-" .. i, refresh_token = "refresh-" .. i },
            })
            test.is_nil(store_err)
            test.is_true(stored.success)
            local token, token_err = oauth_repo.get_access_token(component_id)
            test.is_nil(token_err)
            test.eq(token.access_token, "token-" .. i)
            local connection, err = oauth_repo.get_connection(component_id)
            test.is_nil(err)
            test.eq(connection.tokens.refresh_token, "refresh-" .. i)

            migrate("down")
            test.eq(oauth_repo.get_access_token(component_id).access_token, "token-1")
            test.eq(oauth_repo.get_connection(component_id).tokens.refresh_token, "refresh-1")
            migrate("up")
            test.eq(oauth_repo.get_access_token(component_id).access_token, "token-1")
            test.eq(oauth_repo.get_connection(component_id).tokens.refresh_token, "refresh-1")
        end)
    end)
end

return { run = test.run_cases(define_tests) }
