local json = require("dkjson")
local KoboApi = dofile("kobosync_koboapi.lua")

-- Builds a fake request function serving scripted responses in order,
-- recording every request it receives.
local function fake_http(responses)
    local calls = {}
    local i = 0
    local fn = function(req)
        table.insert(calls, req)
        i = i + 1
        local r = responses[math.min(i, #responses)]
        if type(r) == "function" then return r(req) end
        return r
    end
    return fn, calls
end

local function api_with(responses)
    local request, calls = fake_http(responses)
    local api = KoboApi.new{
        base_url = "https://example.com/kobo/token123/",
        request = request,
        json = json,
    }
    return api, calls
end

describe("KoboApi.sync", function()
    it("sends no synctoken header on first sync and stores the returned one", function()
        local api, calls = api_with({
            { code = 200, headers = { ["x-kobo-synctoken"] = "tok-1" }, body = "[]" },
        })
        local pages = {}
        local token = api:sync(nil, function(items) table.insert(pages, items) end)
        assert.are.equal("tok-1", token)
        assert.are.equal(1, #calls)
        assert.is_nil(calls[1].headers["x-kobo-synctoken"])
        assert.are.equal("https://example.com/kobo/token123/v1/library/sync", calls[1].url)
        assert.are.equal(1, #pages)
    end)

    it("attaches a stored synctoken", function()
        local api, calls = api_with({
            { code = 200, headers = { ["x-kobo-synctoken"] = "tok-2" }, body = "[]" },
        })
        api:sync("tok-1", function() end)
        assert.are.equal("tok-1", calls[1].headers["x-kobo-synctoken"])
    end)

    it("follows x-kobo-sync: continue across pages, updating the token", function()
        local api, calls = api_with({
            { code = 200, headers = { ["x-kobo-synctoken"] = "t1", ["x-kobo-sync"] = "continue" },
              body = '[{"NewEntitlement":{}}]' },
            { code = 200, headers = { ["x-kobo-synctoken"] = "t2", ["x-kobo-sync"] = "continue" },
              body = '[{"NewEntitlement":{}}]' },
            { code = 200, headers = { ["x-kobo-synctoken"] = "t3" }, body = "[]" },
        })
        local pages = {}
        local token = api:sync(nil, function(items) table.insert(pages, items) end)
        assert.are.equal("t3", token)
        assert.are.equal(3, #calls)
        assert.are.equal(3, #pages)
        assert.are.equal("t1", calls[2].headers["x-kobo-synctoken"])
        assert.are.equal("t2", calls[3].headers["x-kobo-synctoken"])
    end)

    it("ends a walk the server answers with the same token and page again", function()
        -- calibre-web with only selected shelves syncing: the same reading
        -- states and the same token, with "continue", for as long as asked.
        local stuck = '[{"ChangedReadingState":{"ReadingState":{"EntitlementId":"u1"}}}]'
        local api, calls = api_with({
            { code = 200, headers = { ["x-kobo-synctoken"] = "t1", ["x-kobo-sync"] = "continue" },
              body = '[{"NewEntitlement":{}}]' },
            { code = 200, headers = { ["x-kobo-synctoken"] = "t2", ["x-kobo-sync"] = "continue" },
              body = stuck },
            { code = 200, headers = { ["x-kobo-synctoken"] = "t2", ["x-kobo-sync"] = "continue" },
              body = stuck },
        })
        local pages = 0
        local token, err = api:sync(nil, function() pages = pages + 1 end)
        assert.is_nil(err)
        assert.are.equal("t2", token)
        assert.are.equal(3, #calls)
        -- The repeated page is not handed on: it was processed already.
        assert.are.equal(2, pages)
    end)

    it("keeps walking when only the page repeats or only the token does", function()
        local same = '[{"NewEntitlement":{}}]'
        local api, calls = api_with({
            { code = 200, headers = { ["x-kobo-synctoken"] = "t1", ["x-kobo-sync"] = "continue" },
              body = same },
            { code = 200, headers = { ["x-kobo-synctoken"] = "t2", ["x-kobo-sync"] = "continue" },
              body = same },
            { code = 200, headers = { ["x-kobo-synctoken"] = "t2", ["x-kobo-sync"] = "continue" },
              body = '[{"ChangedEntitlement":{}}]' },
            { code = 200, headers = { ["x-kobo-synctoken"] = "t3" }, body = "[]" },
        })
        local token = api:sync(nil, function() end)
        assert.are.equal("t3", token)
        assert.are.equal(4, #calls)
    end)

    it("reads response headers case-insensitively", function()
        local api = select(1, api_with({
            { code = 200, headers = { ["X-Kobo-SyncToken"] = "TOK" }, body = "[]" },
        }))
        local token = api:sync(nil, function() end)
        assert.are.equal("TOK", token)
    end)

    it("returns the error and last good token on HTTP error mid-pagination", function()
        local api = select(1, api_with({
            { code = 200, headers = { ["x-kobo-synctoken"] = "t1", ["x-kobo-sync"] = "continue" },
              body = "[]" },
            { code = 500, headers = {}, body = "boom" },
        }))
        local token, err, partial = api:sync(nil, function() end)
        assert.is_nil(token)
        assert.are.equal("HTTP 500", err)
        assert.are.equal("t1", partial)
    end)

    it("returns an error on network failure", function()
        local api = select(1, api_with({
            function() return nil, "connection refused" end,
        }))
        local token, err = api:sync(nil, function() end)
        assert.is_nil(token)
        assert.are.equal("connection refused", err)
    end)

    it("returns an error on malformed JSON", function()
        local api = select(1, api_with({
            { code = 200, headers = {}, body = "not json{" },
        }))
        local token, err = api:sync(nil, function() end)
        assert.is_nil(token)
        assert.are.equal("invalid JSON in sync response", err)
    end)
end)

describe("KoboApi reading state", function()
    it("gets state for a book", function()
        local api, calls = api_with({
            { code = 200, headers = {}, body = '[{"EntitlementId":"uuid-1"}]' },
        })
        local state = api:get_state("uuid-1")
        assert.are.equal("GET", calls[1].method)
        assert.are.equal("https://example.com/kobo/token123/v1/library/uuid-1/state", calls[1].url)
        assert.are.equal("uuid-1", state[1].EntitlementId)
    end)

    it("puts state wrapped in ReadingStates with JSON content type", function()
        local api, calls = api_with({
            { code = 200, headers = {}, body = '{"RequestResult":"Success"}' },
        })
        local result = api:put_state("uuid-1", { EntitlementId = "uuid-1", StatusInfo = { Status = "Reading" } })
        assert.are.equal("PUT", calls[1].method)
        assert.are.equal("application/json", calls[1].headers["Content-Type"])
        local sent = json.decode(calls[1].body)
        assert.are.equal("uuid-1", sent.ReadingStates[1].EntitlementId)
        assert.are.equal("Reading", sent.ReadingStates[1].StatusInfo.Status)
        assert.are.equal("Success", result.RequestResult)
    end)

    it("propagates HTTP errors", function()
        local api = select(1, api_with({ { code = 401, headers = {}, body = "" } }))
        local state, err = api:get_state("uuid-1")
        assert.is_nil(state)
        assert.are.equal("HTTP 401", err)
    end)
end)

describe("KoboApi.download", function()
    it("passes the sink through and succeeds on 200", function()
        local api, calls = api_with({ { code = 200, headers = {}, body = "" } })
        local sink = function() end
        local ok = api:download("https://example.com/kobo/token123/download/1/kepub", sink)
        assert.is_true(ok)
        assert.are.equal(sink, calls[1].sink)
    end)

    it("fails on HTTP error", function()
        local api = select(1, api_with({ { code = 404, headers = {}, body = "" } }))
        local ok, err = api:download("https://example.com/x", function() end)
        assert.is_nil(ok)
        assert.are.equal("HTTP 404", err)
    end)
end)

describe("KoboApi.sync cancellation", function()
    it("passes the page number to on_page", function()
        local api = api_with({
            { code = 200, headers = { ["x-kobo-synctoken"] = "t1", ["x-kobo-sync"] = "continue" }, body = "[]" },
            { code = 200, headers = { ["x-kobo-synctoken"] = "t2" }, body = "[]" },
        })
        local pages = {}
        api:sync(nil, function(_items, page) table.insert(pages, page) end)
        assert.are.same({ 1, 2 }, pages)
    end)

    it("stops walking when on_page returns false, keeping the token so far", function()
        local api, calls = api_with({
            { code = 200, headers = { ["x-kobo-synctoken"] = "t1", ["x-kobo-sync"] = "continue" }, body = "[]" },
            { code = 200, headers = { ["x-kobo-synctoken"] = "t2", ["x-kobo-sync"] = "continue" }, body = "[]" },
        })
        local seen = 0
        local token = api:sync(nil, function()
            seen = seen + 1
            return false
        end)
        assert.are.equal(1, seen)
        assert.are.equal(1, #calls)
        -- The token of the consumed page, so the next run resumes here.
        assert.are.equal("t1", token)
    end)

    it("keeps going when on_page returns nil, as callers that ignore it do", function()
        local api, calls = api_with({
            { code = 200, headers = { ["x-kobo-synctoken"] = "t1", ["x-kobo-sync"] = "continue" }, body = "[]" },
            { code = 200, headers = { ["x-kobo-synctoken"] = "t2" }, body = "[]" },
        })
        local token = api:sync(nil, function() end)
        assert.are.equal(2, #calls)
        assert.are.equal("t2", token)
    end)
end)

describe("KoboApi.get_initialization", function()
    it("asks the resource endpoint and decodes it", function()
        local api, calls = api_with({
            { code = 200, headers = {}, body = '{"Resources":{"image_url_template":"https://s/{ImageId}"}}' },
        })
        local init = api:get_initialization()
        assert.are.equal("https://example.com/kobo/token123/v1/initialization", calls[1].url)
        assert.are.equal("GET", calls[1].method)
        assert.are.equal("https://s/{ImageId}", init.Resources.image_url_template)
    end)
end)

describe("KoboApi.sync retries", function()
    -- Retries are driven by an injected sleep so the suite never waits.
    local function api_with_retries(responses)
        local request, calls = fake_http(responses)
        local slept = {}
        local api = KoboApi.new{
            base_url = "https://example.com/kobo/token123/",
            request = request,
            json = json,
            retry_delays = { 1, 2 },
            sleep = function(seconds) table.insert(slept, seconds) end,
        }
        return api, calls, slept
    end

    it("retries a transport failure and succeeds", function()
        local api, calls, slept = api_with_retries({
            function() return nil, "Connection timed out" end,
            { code = 200, headers = { ["x-kobo-synctoken"] = "t1" }, body = "[]" },
        })
        local token = api:sync(nil, function() end)
        assert.are.equal("t1", token)
        assert.are.equal(2, #calls)
        assert.are.same({ 1 }, slept)
    end)

    it("gives up after the last delay and reports the transport error", function()
        local api, calls, slept = api_with_retries({
            function() return nil, "Connection timed out" end,
        })
        local token, err = api:sync(nil, function() end)
        assert.is_nil(token)
        assert.are.equal("Connection timed out", err)
        assert.are.equal(3, #calls) -- first try plus two retries
        assert.are.same({ 1, 2 }, slept)
    end)

    it("retries a server error but not a client error", function()
        local api, calls = api_with_retries({ { code = 503, headers = {}, body = "" } })
        local _, err = api:sync(nil, function() end)
        assert.are.equal("HTTP 503", err)
        assert.are.equal(3, #calls)

        local api2, calls2 = api_with_retries({ { code = 401, headers = {}, body = "" } })
        local _, err2 = api2:sync(nil, function() end)
        assert.are.equal("HTTP 401", err2)
        assert.are.equal(1, #calls2)
    end)

    it("keeps the token of the pages that did get through", function()
        local api = api_with_retries({
            { code = 200, headers = { ["x-kobo-synctoken"] = "t1", ["x-kobo-sync"] = "continue" }, body = "[]" },
            function() return nil, "Connection timed out" end,
        })
        local token, err, partial = api:sync(nil, function() end)
        assert.is_nil(token)
        assert.are.equal("Connection timed out", err)
        assert.are.equal("t1", partial)
    end)

    it("does not sleep when nothing fails", function()
        local api, calls, slept = api_with_retries({
            { code = 200, headers = { ["x-kobo-synctoken"] = "t1" }, body = "[]" },
        })
        api:sync(nil, function() end)
        assert.are.equal(1, #calls)
        assert.are.equal(0, #slept)
    end)
end)

describe("KoboApi sync_request", function()
    it("uses sync_request for library pages and request for everything else", function()
        local sync_calls, plain_calls = 0, 0
        local api = KoboApi.new{
            base_url = "https://example.com/kobo/token123/",
            json = json,
            request = function()
                plain_calls = plain_calls + 1
                return { code = 200, headers = {}, body = "{}" }
            end,
            sync_request = function()
                sync_calls = sync_calls + 1
                return { code = 200, headers = { ["x-kobo-synctoken"] = "t1" }, body = "[]" }
            end,
        }
        api:sync(nil, function() end)
        api:get_state("uuid-1")
        assert.are.equal(1, sync_calls)
        assert.are.equal(1, plain_calls)
    end)

    it("falls back to request when no sync_request is injected", function()
        local calls = 0
        local api = KoboApi.new{
            base_url = "https://example.com/kobo/token123/",
            json = json,
            request = function()
                calls = calls + 1
                return { code = 200, headers = { ["x-kobo-synctoken"] = "t1" }, body = "[]" }
            end,
        }
        api:sync(nil, function() end)
        assert.are.equal(1, calls)
    end)

    it("never retries a cancelled page", function()
        local calls = 0
        local slept = {}
        local api = KoboApi.new{
            base_url = "https://example.com/kobo/token123/",
            json = json,
            request = function() return nil, "unused" end,
            sync_request = function()
                calls = calls + 1
                return nil, KoboApi.CANCELLED
            end,
            retry_delays = { 1, 2 },
            sleep = function(seconds) table.insert(slept, seconds) end,
        }
        local token, err = api:sync(nil, function() end)
        assert.is_nil(token)
        assert.are.equal(KoboApi.CANCELLED, err)
        assert.are.equal(1, calls)
        assert.are.equal(0, #slept)
    end)

    it("still retries an ordinary failure from sync_request", function()
        local calls = 0
        local api = KoboApi.new{
            base_url = "https://example.com/kobo/token123/",
            json = json,
            request = function() return nil, "unused" end,
            sync_request = function()
                calls = calls + 1
                if calls == 1 then return nil, "Connection timed out" end
                return { code = 200, headers = { ["x-kobo-synctoken"] = "t1" }, body = "[]" }
            end,
            retry_delays = { 1 },
            sleep = function() end,
        }
        assert.are.equal("t1", api:sync(nil, function() end))
        assert.are.equal(2, calls)
    end)
end)

describe("KoboApi.get_metadata", function()
    it("asks the metadata endpoint and unwraps calibre-web's list", function()
        local api, calls = api_with({
            { code = 200, headers = {}, body = '[{"Title":"T","EntitlementId":"u1"}]' },
        })
        local bm = api:get_metadata("u1")
        assert.are.equal("T", bm.Title)
        assert.are.equal("https://example.com/kobo/token123/v1/library/u1/metadata", calls[1].url)
    end)

    it("reports a book the server does not have as unavailable", function()
        local api = select(1, api_with({ { code = 307, headers = {}, body = "" } }))
        local bm, err, reason = api:get_metadata("gone")
        assert.is_nil(bm)
        assert.are.equal("HTTP 307", err)
        assert.are.equal("unavailable", reason)
    end)

    it("takes calibre-web's empty object for a book it does not have", function()
        local api = select(1, api_with({ { code = 200, headers = {}, body = "{}" } }))
        assert.are.equal("unavailable", (select(3, api:get_metadata("gone"))))
    end)

    it("does not write a book off over a server error or a refused login", function()
        local api = select(1, api_with({
            { code = 502, headers = {}, body = "" },
            { code = 200, headers = {}, body = "<html>" },
            { code = 401, headers = {}, body = "" },
            { code = 429, headers = {}, body = "" },
        }))
        assert.are.equal("skip", (select(3, api:get_metadata("u1"))))
        assert.are.equal("skip", (select(3, api:get_metadata("u1"))))
        assert.is_nil((select(3, api:get_metadata("u1"))))
        assert.is_nil((select(3, api:get_metadata("u1"))))
    end)

    it("leaves a transport failure retryable", function()
        local api = select(1, api_with({ function() return nil, "timeout" end }))
        local bm, err, reason = api:get_metadata("u1")
        assert.is_nil(bm)
        assert.are.equal("timeout", err)
        assert.is_nil(reason)
    end)
end)
