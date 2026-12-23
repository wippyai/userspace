local funcs = require("funcs")
local test = require("test")

local function define_tests()
    describe("docscout analyzer percent-safe prompt substitution", function()
        it("preserves percent signs and gsub capture sequences in query and field instructions", function()
            local query = "Does the loan offer Less than 1.99% or Prime + X% (format %s %1 %%)?"
            local field_config = {
                type = "string",
                description = "Rate tier: Less than 1.99% or Prime + X% (%s %1 %%)",
                enum_values = {
                    "Less than 1.99%",
                    "Prime + X%",
                    "Literal %s %1 %%",
                },
                validation_hints = "Return exact tier such as Less than 1.99% or Prime + X% (%0 %1 %%)",
                expected_output = "Less than 1.99%",
            }

            local response, err = funcs.call("userspace.docscout:analyzer", "doc-1", query, 10, {
                field_config = field_config,
            })

            test.is_nil(err, "analyzer must not fail on percent characters")
            test.not_nil(response)
            test.not_nil(response.result)

            local query_prompt = response.result.query_prompt
            test.not_nil(query_prompt)
            test.is_nil(query_prompt:find("{{MAIN_QUERY}}", 1, true), "placeholder replaced in query prompt")
            test.not_nil(query_prompt:find("Less than 1.99%", 1, true), "query preserves 1.99%")
            test.not_nil(query_prompt:find("Prime + X%", 1, true), "query preserves Prime + X%")
            test.not_nil(query_prompt:find("%s %1 %%", 1, true), "query preserves %s %1 %% literally")

            local system_prompt = response.result.system_messages[1]
            test.not_nil(system_prompt)
            test.is_nil(
                system_prompt:find("{{FIELD_EXTRACTION_INSTRUCTIONS}}", 1, true),
                "placeholder replaced in analysis system prompt"
            )
            test.not_nil(system_prompt:find("Less than 1.99%", 1, true), "system prompt preserves 1.99%")
            test.not_nil(system_prompt:find("Prime + X%", 1, true), "system prompt preserves Prime + X%")
            test.not_nil(system_prompt:find("%s %1 %%", 1, true), "system prompt preserves %s %1 %% literally")
            test.not_nil(system_prompt:find("%0 %1 %%", 1, true), "system prompt preserves %0 %1 %% literally")
        end)

        it("handles percent-only field description without crashing on plain query", function()
            local response, err = funcs.call("userspace.docscout:analyzer", "doc-2", "Find APR", 5, {
                field_config = {
                    type = "array",
                    description = "Extract all discounts up to 100% or Prime + X%",
                    enum_values = { "Less than 1.99%", "100% waived" },
                },
            })

            test.is_nil(err, "analyzer must not fail on field_config containing %")
            test.not_nil(response)
            local system_prompt = response.result.system_messages[1]
            test.not_nil(system_prompt:find("100% or Prime + X%", 1, true))
            test.not_nil(system_prompt:find("Less than 1.99%, 100% waived", 1, true))
        end)
    end)
end

return { run = test.run_cases(define_tests) }
